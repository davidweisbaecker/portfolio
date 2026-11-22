import Foundation

/// How a number is laid out inside a data file.
public enum IntegerEncoding: String, Codable, Sendable, CaseIterable {
    case uint16BE, uint16LE, uint24BE, uint24LE, uint32BE, uint32LE
    /// Binary-coded decimal, most significant digit first.
    case bcd16, bcd24, bcd32

    public var width: Int {
        switch self {
        case .uint16BE, .uint16LE, .bcd16: return 2
        case .uint24BE, .uint24LE, .bcd24: return 3
        case .uint32BE, .uint32LE, .bcd32: return 4
        }
    }

    public var label: String {
        switch self {
        case .uint16BE: return "16 Bit, Big Endian"
        case .uint16LE: return "16 Bit, Little Endian"
        case .uint24BE: return "24 Bit, Big Endian"
        case .uint24LE: return "24 Bit, Little Endian"
        case .uint32BE: return "32 Bit, Big Endian"
        case .uint32LE: return "32 Bit, Little Endian"
        case .bcd16: return "BCD, 4 Ziffern"
        case .bcd24: return "BCD, 6 Ziffern"
        case .bcd32: return "BCD, 8 Ziffern"
        }
    }

    /// Encodings of one family read the same bytes as the same number when the extra bytes are zero.
    var family: String {
        switch self {
        case .uint16BE, .uint24BE, .uint32BE: return "be"
        case .uint16LE, .uint24LE, .uint32LE: return "le"
        case .bcd16, .bcd24, .bcd32: return "bcd"
        }
    }

    /// The most significant byte comes first, so a wider field extends to lower offsets.
    var growsLeft: Bool { family != "le" }

    /// Decodes exactly `width` bytes. Returns nil for the wrong length or invalid BCD digits.
    public func decode<C: Collection>(_ bytes: C) -> Int? where C.Element == UInt8 {
        guard bytes.count == width else { return nil }
        switch self {
        case .uint16BE, .uint24BE, .uint32BE:
            return Int(unsignedInteger(bytes, .bigEndian))
        case .uint16LE, .uint24LE, .uint32LE:
            return Int(unsignedInteger(bytes, .littleEndian))
        case .bcd16, .bcd24, .bcd32:
            var value = 0
            for byte in bytes {
                let (high, low) = (Int(byte >> 4), Int(byte & 0x0F))
                guard high <= 9, low <= 9 else { return nil }
                value = value * 100 + high * 10 + low
            }
            return value
        }
    }
}

/// Where on a card the balance lives and how to turn it into money.
public struct PurseProfile: Codable, Sendable, Hashable, Identifiable {
    public enum Location: Codable, Sendable, Hashable {
        /// A DESFire value file, read with GetValue.
        case valueFile
        /// A number inside a standard or backup data file.
        case dataField(offset: Int, encoding: IntegerEncoding)
        /// A number inside a record file.
        case recordField(offset: Int, encoding: IntegerEncoding)

        /// Short stable text for identifiers.
        public var key: String {
            switch self {
            case .valueFile: return "value"
            case .dataField(let offset, let encoding): return "data@\(offset):\(encoding.rawValue)"
            case .recordField(let offset, let encoding): return "record@\(offset):\(encoding.rawValue)"
            }
        }
    }

    public var id: String
    public var name: String
    public var aid: ApplicationID
    public var file: UInt8
    public var location: Location
    public var unitsPerEuro: Int
    /// Value files only: report the file's limited-credit value as "last transaction".
    public var lastTransactionFromLimitedCredit: Bool

    public init(id: String, name: String, aid: ApplicationID, file: UInt8, location: Location,
                unitsPerEuro: Int, lastTransactionFromLimitedCredit: Bool = false) {
        self.id = id
        self.name = name
        self.aid = aid
        self.file = file
        self.location = location
        self.unitsPerEuro = unitsPerEuro
        self.lastTransactionFromLimitedCredit = lastTransactionFromLimitedCredit
    }

    /// InterCard purse, used by most German Studierendenwerke: value file 1 in application
    /// 5F8415, counted in 1/1000 EUR.
    public static let interCard = PurseProfile(
        id: "intercard", name: "InterCard", aid: ApplicationID(0x5F8415), file: 1,
        location: .valueFile, unitsPerEuro: 1000, lastTransactionFromLimitedCredit: true
    )

    /// Magna Carta purse: 16-bit big-endian cents at offset 6 of data file 2 in application F080F3.
    public static let magnaCarta = PurseProfile(
        id: "magnacarta", name: "Magna Carta", aid: ApplicationID(0xF080F3), file: 2,
        location: .dataField(offset: 6, encoding: .uint16BE), unitsPerEuro: 100
    )

    public static let builtIn: [PurseProfile] = [.interCard, .magnaCarta]

    public var locationDescription: String {
        switch location {
        case .valueFile:
            return "Anwendung \(aid), Wertdatei \(file)"
        case .dataField(let offset, let encoding):
            return "Anwendung \(aid), Datei \(file), Position \(offset) (\(encoding.label))"
        case .recordField(let offset, let encoding):
            return "Anwendung \(aid), Datensatzdatei \(file), Position \(offset) (\(encoding.label))"
        }
    }
}

public struct PurseReading: Codable, Sendable, Equatable {
    public var profile: PurseProfile
    public var balance: Money
    public var lastTransaction: Money?

    public init(profile: PurseProfile, balance: Money, lastTransaction: Money? = nil) {
        self.profile = profile
        self.balance = balance
        self.lastTransaction = lastTransaction
    }
}

/// What happened when one profile was tried against a card.
public enum PurseOutcome: Sendable, Equatable {
    case read(PurseReading)
    /// The card has no such application or file: it is a different kind of card.
    case notPresent
    /// The purse is there, but the card only hands it out to someone holding a key.
    case protected(DesfireStatus)
    /// The purse is there, but did not look as the profile expects.
    case unexpected(String)
}

public struct PurseAttempt: Sendable, Equatable {
    public var profile: PurseProfile
    public var outcome: PurseOutcome
}

public enum PurseReader {
    /// Tries one profile. Throws only if the link fails or the card is not a DESFire at all.
    public static func read(_ profile: PurseProfile, from card: DesfireCard) async throws -> PurseOutcome {
        do {
            try await card.selectApplication(profile.aid)
            switch profile.location {
            case .valueFile:
                let value = try await card.getValue(profile.file)
                var reading = PurseReading(
                    profile: profile,
                    balance: Money(units: Int(value), unitsPerEuro: profile.unitsPerEuro)
                )
                if profile.lastTransactionFromLimitedCredit {
                    reading.lastTransaction = await lastTransaction(profile, card)
                }
                return .read(reading)

            case .dataField(let offset, let encoding), .recordField(let offset, let encoding):
                // The whole file is requested (length 0) because that is the access pattern
                // known to work on these cards; purse files are a few dozen bytes.
                let content: Bytes
                if case .recordField = profile.location {
                    content = try await card.readRecords(profile.file)
                } else {
                    content = try await card.readData(profile.file)
                }
                guard offset >= 0, content.count >= offset + encoding.width else {
                    return .unexpected("Datei ist kürzer als erwartet (\(content.count) Byte)")
                }
                guard let raw = encoding.decode(content[offset..<offset + encoding.width]) else {
                    return .unexpected("Inhalt passt nicht zum erwarteten Zahlenformat")
                }
                return .read(PurseReading(
                    profile: profile,
                    balance: Money(units: raw, unitsPerEuro: profile.unitsPerEuro)
                ))
            }
        } catch let error as DesfireError {
            switch error {
            case .notDesfire:
                throw error
            case .status(let status) where status == .applicationNotFound || status == .fileNotFound:
                return .notPresent
            case .status(let status) where status.meansProtected:
                return .protected(status)
            default:
                return .unexpected(error.description)
            }
        }
    }

    /// Tries the profiles in order and stops at the first one that yields a balance.
    public static func readFirst(of profiles: [PurseProfile], from card: DesfireCard) async throws
        -> (reading: PurseReading?, attempts: [PurseAttempt]) {
        var attempts = [PurseAttempt]()
        for profile in profiles {
            let outcome = try await read(profile, from: card)
            attempts.append(PurseAttempt(profile: profile, outcome: outcome))
            if case .read(let reading) = outcome {
                return (reading, attempts)
            }
        }
        return (nil, attempts)
    }

    /// The balance is already in hand at this point, so nothing here may fail the reading:
    /// a refusal, an odd file type or even a lost link just means "no last transaction".
    private static func lastTransaction(_ profile: PurseProfile, _ card: DesfireCard) async -> Money? {
        guard let settings = try? await card.getFileSettings(profile.file),
              case .value(_, _, let limitedCredit, _, _) = settings.kind,
              limitedCredit != 0 else { return nil }
        return Money(units: Int(limitedCredit), unitsPerEuro: profile.unitsPerEuro)
    }
}
