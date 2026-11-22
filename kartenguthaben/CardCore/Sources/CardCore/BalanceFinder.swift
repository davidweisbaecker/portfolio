import Foundation

/// A place on the card that currently holds the number the user says is their balance.
public struct BalanceCandidate: Codable, Sendable, Hashable, Identifiable {
    public var aid: ApplicationID
    public var file: UInt8
    public var location: PurseProfile.Location
    public var unitsPerEuro: Int

    public var id: String {
        "\(aid)-\(file)-\(location.key)-\(unitsPerEuro)"
    }

    /// Turns the candidate into a profile the quick read can use from now on.
    public func profile(named name: String) -> PurseProfile {
        PurseProfile(id: "custom-\(id)", name: name, aid: aid, file: file, location: location,
                     unitsPerEuro: unitsPerEuro,
                     lastTransactionFromLimitedCredit: location == .valueFile)
    }

    /// How trustworthy a match is: a value file is purpose-built for money, and a wide
    /// field is far less likely to match by coincidence than a 16-bit one.
    var rank: Int {
        switch location {
        case .valueFile: return 0
        case .dataField(_, let encoding), .recordField(_, let encoding): return 5 - encoding.width
        }
    }

    public var unitDescription: String {
        switch unitsPerEuro {
        case 100: return "in Cent"
        case 1000: return "in Zehntel-Cent"
        case 10000: return "in Hundertstel-Cent"
        default: return "in 1/\(unitsPerEuro) €"
        }
    }
}

/// Finds the purse on a card of unknown layout from what the user knows: their balance.
///
/// One scan plus the balance shown at the till usually leaves a handful of candidates;
/// a second scan after paying leaves the real one, because only it follows the new balance.
public enum BalanceFinder {
    /// Units a purse might count in: cents, 1/1000 EUR and 1/10000 EUR.
    static let units = [100, 1000, 10000]

    /// All places in `scan` that hold `cents`. A balance of zero cannot be searched for
    /// (empty cards are full of zeros), so it yields nothing.
    public static func candidates(in scan: CardScan, cents: Int) -> [BalanceCandidate] {
        guard cents > 0 else { return [] }
        var found = [BalanceCandidate]()

        for application in scan.applications {
            for file in application.files {
                for unitsPerEuro in units {
                    let target = cents * (unitsPerEuro / 100)
                    let locations: [PurseProfile.Location]

                    switch file.content {
                    case .value(let value):
                        locations = Int(value) == target ? [.valueFile] : []
                    case .data(let data):
                        locations = fields(in: Bytes(data), holding: target)
                            .map { .dataField(offset: $0.offset, encoding: $0.encoding) }
                    case .records(let data):
                        locations = fields(in: Bytes(data), holding: target)
                            .map { .recordField(offset: $0.offset, encoding: $0.encoding) }
                    case .refused, .failed:
                        locations = []
                    }

                    found += locations.map {
                        BalanceCandidate(aid: application.aid, file: file.number, location: $0, unitsPerEuro: unitsPerEuro)
                    }
                }
            }
        }
        // Stable sort: best rank first, card order within a rank.
        return found.enumerated()
            .sorted { ($0.element.rank, $0.offset) < ($1.element.rank, $1.offset) }
            .map(\.element)
    }

    /// The amount a candidate shows in a scan, or nil if that place is not readable there.
    public static func amount(of candidate: BalanceCandidate, in scan: CardScan) -> Money? {
        guard let file = scan.applications.first(where: { $0.aid == candidate.aid })?
            .files.first(where: { $0.number == candidate.file }) else { return nil }

        let raw: Int?
        switch (candidate.location, file.content) {
        case (.valueFile, .value(let value)):
            raw = Int(value)
        case (.dataField(let offset, let encoding), .data(let data)),
             (.recordField(let offset, let encoding), .records(let data)):
            let bytes = Bytes(data)
            raw = bytes.count >= offset + encoding.width
                ? encoding.decode(bytes[offset..<offset + encoding.width])
                : nil
        default:
            raw = nil
        }
        return raw.map { Money(units: $0, unitsPerEuro: candidate.unitsPerEuro) }
    }

    /// Keeps the candidates that show exactly `cents` in a later scan.
    public static func confirm(_ candidates: [BalanceCandidate], in scan: CardScan, cents: Int) -> [BalanceCandidate] {
        candidates.filter { amount(of: $0, in: scan)?.units == cents * ($0.unitsPerEuro / 100) }
    }

    /// Every position where some encoding of `target` appears.
    ///
    /// A number with leading zero bytes matches at several widths at once (`00 00 04 D2` is
    /// 1234 as 16, 24 and 32 bit). Those are one field, so only the widest reading is kept:
    /// it keeps working when the balance outgrows the narrow one.
    private static func fields(in bytes: Bytes, holding target: Int) -> [(offset: Int, encoding: IntegerEncoding)] {
        var widest = [String: (offset: Int, encoding: IntegerEncoding)]()
        for encoding in IntegerEncoding.allCases where bytes.count >= encoding.width {
            for offset in 0...(bytes.count - encoding.width)
            where encoding.decode(bytes[offset..<offset + encoding.width]) == target {
                // Big-endian and BCD numbers grow to the left, little-endian ones to the right.
                let anchor = encoding.growsLeft ? offset + encoding.width : offset
                let key = "\(encoding.family)@\(anchor)"
                if let existing = widest[key], existing.encoding.width >= encoding.width { continue }
                widest[key] = (offset, encoding)
            }
        }
        return widest.values.sorted { ($0.offset, $0.encoding.rawValue) < ($1.offset, $1.encoding.rawValue) }
    }
}
