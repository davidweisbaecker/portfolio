import Foundation

/// The DESFire commands this app is able to send.
///
/// Every case only reads from the card. Commands that change a card (Credit, Debit,
/// CommitTransaction, WriteData, key changes, formatting ...) are deliberately not part
/// of this type, so no code path can emit them.
public enum DesfireCommand: UInt8, CaseIterable, Sendable {
    case getVersion = 0x60
    case getApplicationIDs = 0x6A
    case selectApplication = 0x5A
    case getKeySettings = 0x45
    case getFileIDs = 0x6F
    case getFileSettings = 0xF5
    case readData = 0xBD
    case getValue = 0x6C
    case readRecords = 0xBB
    case additionalFrame = 0xAF
}

/// Status byte a DESFire card returns in SW2 (SW1 is always 0x91).
public struct DesfireStatus: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public var rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    public static let ok = DesfireStatus(rawValue: 0x00)
    public static let noChanges = DesfireStatus(rawValue: 0x0C)
    public static let illegalCommand = DesfireStatus(rawValue: 0x1C)
    public static let integrityError = DesfireStatus(rawValue: 0x1E)
    public static let noSuchKey = DesfireStatus(rawValue: 0x40)
    public static let lengthError = DesfireStatus(rawValue: 0x7E)
    public static let permissionDenied = DesfireStatus(rawValue: 0x9D)
    public static let parameterError = DesfireStatus(rawValue: 0x9E)
    public static let applicationNotFound = DesfireStatus(rawValue: 0xA0)
    public static let authenticationError = DesfireStatus(rawValue: 0xAE)
    public static let additionalFrame = DesfireStatus(rawValue: 0xAF)
    public static let boundaryError = DesfireStatus(rawValue: 0xBE)
    public static let commandAborted = DesfireStatus(rawValue: 0xCA)
    public static let fileNotFound = DesfireStatus(rawValue: 0xF0)

    /// The card wants a key for this: the data exists but is not public.
    public var meansProtected: Bool {
        self == .authenticationError || self == .permissionDenied
    }

    public var description: String {
        let code = "0x" + [rawValue].hex
        switch self {
        case .ok: return "OK"
        case .noChanges: return "keine Änderung (\(code))"
        case .illegalCommand: return "Befehl nicht unterstützt (\(code))"
        case .integrityError: return "Prüfsummenfehler (\(code))"
        case .noSuchKey: return "Schlüssel existiert nicht (\(code))"
        case .lengthError: return "falsche Befehlslänge (\(code))"
        case .permissionDenied: return "nicht erlaubt (\(code))"
        case .parameterError: return "ungültiger Parameter (\(code))"
        case .applicationNotFound: return "Anwendung nicht vorhanden (\(code))"
        case .authenticationError: return "Schlüssel erforderlich (\(code))"
        case .additionalFrame: return "weitere Daten folgen (\(code))"
        case .boundaryError: return "außerhalb der Dateigrenzen (\(code))"
        case .commandAborted: return "Befehl abgebrochen (\(code))"
        case .fileNotFound: return "Datei nicht vorhanden (\(code))"
        default: return "Status \(code)"
        }
    }
}

public enum DesfireError: Error, Equatable, Sendable, CustomStringConvertible {
    /// The card understood the command and refused it.
    case status(DesfireStatus)
    /// The answer did not carry the DESFire status marker 0x91, so this is not a DESFire card
    /// (or it does not accept ISO-wrapped native commands).
    case notDesfire(sw1: UInt8, sw2: UInt8)
    /// The answer was accepted by the card but is shorter than the format requires.
    case malformedResponse(command: DesfireCommand, length: Int)
    /// The card kept announcing more data beyond any plausible file size.
    case tooManyFrames

    public var description: String {
        switch self {
        case .status(let status):
            return status.description
        case .notDesfire(let sw1, let sw2):
            return "keine DESFire-Antwort (SW \([sw1, sw2].hex))"
        case .malformedResponse(let command, let length):
            return "unerwartete Antwortlänge \(length) auf Befehl 0x\([command.rawValue].hex)"
        case .tooManyFrames:
            return "Antwort der Karte endet nicht"
        }
    }

    public var status: DesfireStatus? {
        if case .status(let status) = self { return status }
        return nil
    }
}

/// Read-only client for the MIFARE DESFire native command set, sent as ISO 7816-4 wrapped
/// APDUs (`90 <cmd> 00 00 [Lc <data>] 00`).
public struct DesfireCard {
    public let transport: any CardTransport

    /// Upper bound for 0xAF continuation frames. The largest DESFire (EV3 16K, extended to
    /// 32K on some variants) needs well under 700 frames of 59 bytes; anything beyond that is a
    /// misbehaving card and would otherwise loop until the NFC session times out.
    static let maxFrames = 1024

    public init(transport: any CardTransport) {
        self.transport = transport
    }

    /// Sends one command, follows `0xAF` continuation frames and returns the joined payload.
    @discardableResult
    public func send(_ command: DesfireCommand, _ parameters: Bytes = []) async throws -> Bytes {
        var response = try await transport.transceive(Self.wrap(command, parameters))
        var payload = Bytes()
        var frames = 0
        while true {
            guard response.sw1 == 0x91 else {
                throw DesfireError.notDesfire(sw1: response.sw1, sw2: response.sw2)
            }
            payload += response.data
            let status = DesfireStatus(rawValue: response.sw2)
            if status == .ok { return payload }
            guard status == .additionalFrame else { throw DesfireError.status(status) }
            frames += 1
            guard frames < Self.maxFrames else { throw DesfireError.tooManyFrames }
            response = try await transport.transceive(Self.wrap(.additionalFrame, []))
        }
    }

    static func wrap(_ command: DesfireCommand, _ parameters: Bytes) -> Bytes {
        precondition(parameters.count <= 255, "short APDUs carry at most 255 data bytes")
        var apdu: Bytes = [0x90, command.rawValue, 0x00, 0x00]
        if !parameters.isEmpty {
            apdu.append(UInt8(parameters.count))
            apdu += parameters
        }
        apdu.append(0x00)
        return apdu
    }

    // MARK: Card level

    public func getVersion() async throws -> DesfireVersion {
        let data = try await send(.getVersion)
        guard let version = DesfireVersion(data) else {
            throw DesfireError.malformedResponse(command: .getVersion, length: data.count)
        }
        return version
    }

    public func getApplicationIDs() async throws -> [ApplicationID] {
        let data = try await send(.getApplicationIDs)
        guard data.count % 3 == 0 else {
            throw DesfireError.malformedResponse(command: .getApplicationIDs, length: data.count)
        }
        return stride(from: 0, to: data.count, by: 3).map {
            ApplicationID(wireBytes: data[$0], data[$0 + 1], data[$0 + 2])
        }
    }

    public func selectApplication(_ aid: ApplicationID) async throws {
        try await send(.selectApplication, aid.wireBytes)
    }

    // MARK: Application level

    /// Two bytes: key settings and (number of keys | key type). Purely informational.
    public func getKeySettings() async throws -> Bytes {
        try await send(.getKeySettings)
    }

    public func getFileIDs() async throws -> [UInt8] {
        try await send(.getFileIDs)
    }

    public func getFileSettings(_ file: UInt8) async throws -> FileSettings {
        let data = try await send(.getFileSettings, [file])
        guard let settings = FileSettings(data) else {
            throw DesfireError.malformedResponse(command: .getFileSettings, length: data.count)
        }
        return settings
    }

    /// The current value of a value file (signed, least significant byte first on the wire).
    public func getValue(_ file: UInt8) async throws -> Int32 {
        let data = try await send(.getValue, [file])
        guard data.count >= 4 else {
            throw DesfireError.malformedResponse(command: .getValue, length: data.count)
        }
        return signedInt32LE(data)
    }

    /// Reads a standard or backup data file. `length` 0 means "to the end of the file".
    public func readData(_ file: UInt8, offset: Int = 0, length: Int = 0) async throws -> Bytes {
        try await send(.readData, [file] + threeBytesLE(offset) + threeBytesLE(length))
    }

    /// Reads a record file. `count` 0 means "all records".
    public func readRecords(_ file: UInt8, offset: Int = 0, count: Int = 0) async throws -> Bytes {
        try await send(.readRecords, [file] + threeBytesLE(offset) + threeBytesLE(count))
    }
}
