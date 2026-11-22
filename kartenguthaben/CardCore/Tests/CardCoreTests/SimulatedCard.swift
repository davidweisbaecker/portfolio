import Foundation
@testable import CardCore

/// A small MIFARE DESFire stand-in that speaks ISO-wrapped native commands.
///
/// It checks the APDU framing as strictly as a real card, splits long answers into
/// 0xAF frames, enforces "public or needs a key" per item, and records every command
/// so tests can assert that nothing but read commands was ever sent.
final class SimulatedCard: CardTransport {
    enum Content {
        case value(Int32)
        case data(Bytes)
        case records(Bytes)
    }

    struct File {
        /// The answer to GetFileSettings.
        var settings: Bytes
        var content: Content
        var contentPublic = true
        var settingsPublic = true
    }

    struct Application {
        var files: [UInt8: File] = [:]
        var fileListPublic = true
        var keySettings: Bytes = [0x0F, 0x01]
    }

    var applications: [ApplicationID: Application] = [:]
    var applicationListPublic = true
    var version: Bytes = SimulatedCard.ev1Version
    /// Payload bytes per frame; real cards send up to 59.
    var frameSize = 59
    /// Set to make the next exchanges fail as if the card left the field.
    var linkLostAfter: Int?
    /// A card that is not a DESFire answers every command with this status word.
    var foreignStatusWord: (UInt8, UInt8)?

    private(set) var commands: [Bytes] = []
    private var selected = ApplicationID.picc
    private var pendingFrames: [Bytes] = []

    struct LinkLost: Error {}

    /// GetVersion of a 4K DESFire EV1 (hardware 1.0, storage byte 0x18), UID 04 11 22 33 44 55 66.
    static let ev1Version: Bytes =
        [0x04, 0x01, 0x01, 0x01, 0x00, 0x18, 0x05]
        + [0x04, 0x01, 0x01, 0x01, 0x04, 0x18, 0x05]
        + [0x04, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66]
        + [0xBA, 0x45, 0x12, 0x34, 0x50]
        + [0x23, 0x19]

    var instructionBytes: [UInt8] { commands.map { $0[1] } }

    func transceive(_ apdu: Bytes) async throws -> APDUResponse {
        if let remaining = linkLostAfter {
            guard remaining > 0 else { throw LinkLost() }
            linkLostAfter = remaining - 1
        }
        commands.append(apdu)
        if let (sw1, sw2) = foreignStatusWord {
            return APDUResponse(sw1: sw1, sw2: sw2)
        }

        // 90 INS 00 00 00            (no data)
        // 90 INS 00 00 Lc <data> 00  (with data)
        guard apdu.count >= 5, apdu[0] == 0x90, apdu[2] == 0, apdu[3] == 0, apdu.last == 0 else {
            return APDUResponse(sw1: 0x67, sw2: 0x00)
        }
        let parameters: Bytes
        if apdu.count == 5 {
            parameters = []
        } else {
            guard Int(apdu[4]) == apdu.count - 6, apdu[4] > 0 else { return status(.lengthError) }
            parameters = Bytes(apdu[5..<apdu.count - 1])
        }
        return handle(apdu[1], parameters)
    }

    private func status(_ status: DesfireStatus) -> APDUResponse {
        APDUResponse(sw1: 0x91, sw2: status.rawValue)
    }

    private func reply(_ data: Bytes) -> APDUResponse {
        let frames = stride(from: 0, to: data.count, by: frameSize).map {
            Bytes(data[$0..<min($0 + frameSize, data.count)])
        }
        return send(frames.isEmpty ? [[]] : frames)
    }

    /// Answers with the first frame and keeps the rest for 0xAF requests.
    private func send(_ frames: [Bytes]) -> APDUResponse {
        pendingFrames = Array(frames.dropFirst())
        return APDUResponse(data: frames[0], sw1: 0x91, sw2: pendingFrames.isEmpty ? 0x00 : 0xAF)
    }

    private func handle(_ instruction: UInt8, _ parameters: Bytes) -> APDUResponse {
        if instruction == 0xAF {
            guard parameters.isEmpty, !pendingFrames.isEmpty else { return status(.commandAborted) }
            return send(pendingFrames)
        }
        pendingFrames = []

        switch instruction {
        case 0x60:
            guard parameters.isEmpty else { return status(.lengthError) }
            // Real cards deliver the version in three frames: 7 + 7 + 14 bytes.
            return send([Bytes(version[0..<7]), Bytes(version[7..<14]), Bytes(version[14...])])

        case 0x6A:
            guard parameters.isEmpty else { return status(.lengthError) }
            guard selected == .picc else { return status(.permissionDenied) }
            guard applicationListPublic else { return status(.authenticationError) }
            return reply(applications.keys.sorted { $0.rawValue < $1.rawValue }.flatMap(\.wireBytes))

        case 0x5A:
            guard parameters.count == 3 else { return status(.lengthError) }
            let aid = ApplicationID(wireBytes: parameters[0], parameters[1], parameters[2])
            guard aid == .picc || applications[aid] != nil else { return status(.applicationNotFound) }
            selected = aid
            return status(.ok)

        case 0x45:
            guard parameters.isEmpty else { return status(.lengthError) }
            guard let application = applications[selected] else { return reply([0x0F, 0x01]) }
            return application.fileListPublic ? reply(application.keySettings) : status(.authenticationError)

        case 0x6F:
            guard parameters.isEmpty else { return status(.lengthError) }
            guard let application = applications[selected] else { return status(.permissionDenied) }
            guard application.fileListPublic else { return status(.authenticationError) }
            return reply(application.files.keys.sorted())

        case 0xF5:
            guard parameters.count == 1 else { return status(.lengthError) }
            guard let file = applications[selected]?.files[parameters[0]] else { return status(.fileNotFound) }
            return file.settingsPublic ? reply(file.settings) : status(.authenticationError)

        case 0x6C:
            guard parameters.count == 1 else { return status(.lengthError) }
            guard let file = applications[selected]?.files[parameters[0]] else { return status(.fileNotFound) }
            guard case .value(let value) = file.content else { return status(.permissionDenied) }
            guard file.contentPublic else { return status(.authenticationError) }
            let raw = UInt32(bitPattern: value)
            return reply([UInt8(raw & 0xFF), UInt8(raw >> 8 & 0xFF), UInt8(raw >> 16 & 0xFF), UInt8(raw >> 24)])

        case 0xBD, 0xBB:
            guard parameters.count == 7 else { return status(.lengthError) }
            guard let file = applications[selected]?.files[parameters[0]] else { return status(.fileNotFound) }
            let bytes: Bytes
            switch (instruction, file.content) {
            case (0xBD, .data(let data)), (0xBB, .records(let data)): bytes = data
            default: return status(.permissionDenied)
            }
            guard file.contentPublic else { return status(.authenticationError) }
            let offset = Int(parameters[1]) | Int(parameters[2]) << 8 | Int(parameters[3]) << 16
            let length = Int(parameters[4]) | Int(parameters[5]) << 8 | Int(parameters[6]) << 16
            if instruction == 0xBB, bytes.isEmpty { return status(.boundaryError) }
            guard offset <= bytes.count, offset + length <= bytes.count else { return status(.boundaryError) }
            return reply(Bytes(length == 0 ? bytes[offset...] : bytes[offset..<offset + length]))

        default:
            return status(.illegalCommand)
        }
    }
}

// MARK: - Building realistic cards

extension SimulatedCard {
    static func int32LE(_ value: Int32) -> Bytes {
        let raw = UInt32(bitPattern: value)
        return [UInt8(raw & 0xFF), UInt8(raw >> 8 & 0xFF), UInt8(raw >> 16 & 0xFF), UInt8(raw >> 24)]
    }

    static func int24LE(_ value: Int) -> Bytes {
        [UInt8(value & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value >> 16 & 0xFF)]
    }

    /// GetFileSettings answer of a value file. `access` as transmitted: [RW|change] [read|write].
    static func valueSettings(lower: Int32 = 0, upper: Int32 = 150_000, limitedCredit: Int32,
                              options: UInt8 = 0x01, access: Bytes = [0x10, 0xE1]) -> Bytes {
        [0x02, 0x00] + access + int32LE(lower) + int32LE(upper) + int32LE(limitedCredit) + [options]
    }

    static func dataSettings(size: Int, backup: Bool = false, access: Bytes = [0x10, 0xE1]) -> Bytes {
        [backup ? 0x01 : 0x00, 0x00] + access + int24LE(size)
    }

    static func recordSettings(recordSize: Int, max: Int, current: Int, cyclic: Bool = true) -> Bytes {
        [cyclic ? 0x04 : 0x03, 0x00, 0x10, 0xE1] + int24LE(recordSize) + int24LE(max) + int24LE(current)
    }

    static func valueFile(_ value: Int32, limitedCredit: Int32 = 0) -> File {
        File(settings: valueSettings(limitedCredit: limitedCredit), content: .value(value))
    }

    static func dataFile(_ bytes: Bytes) -> File {
        File(settings: dataSettings(size: bytes.count), content: .data(bytes))
    }

    /// An InterCard student card: purse in 5F8415 file 1 (1/1000 EUR), plus an ID application.
    static func interCard(balance: Int32 = 12_340, lastTransaction: Int32 = 3_500) -> SimulatedCard {
        let card = SimulatedCard()
        card.applications[ApplicationID(0x5F8415)] = Application(files: [
            1: valueFile(balance, limitedCredit: lastTransaction),
            2: dataFile(Bytes(repeating: 0x00, count: 16)),
        ])
        card.applications[ApplicationID(0x010203)] = Application(files: [
            0: dataFile(Bytes("MATRIKEL 1234567".utf8)),
        ])
        return card
    }

    /// A Magna Carta card: no public listings at all, balance in cents at bytes 6-7 of file 2.
    static func magnaCarta(cents: UInt16 = 1_234) -> SimulatedCard {
        let card = SimulatedCard()
        var purse = Bytes(repeating: 0x00, count: 16)
        purse[6] = UInt8(cents >> 8)
        purse[7] = UInt8(cents & 0xFF)
        var file = dataFile(purse)
        file.settingsPublic = false
        card.applications[ApplicationID(0xF080F3)] = Application(files: [2: file], fileListPublic: false)
        card.applicationListPublic = false
        return card
    }
}
