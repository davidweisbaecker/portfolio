import Foundation

/// A DESFire application identifier (three bytes).
///
/// `rawValue` packs the bytes in the order they travel to the card, so `0x5F8415` means
/// `5F 84 15` on the wire. That is the notation the canteen-card community uses. NXP tools
/// read the same bytes least-significant-first and would call this application `15845F`.
public struct ApplicationID: RawRepresentable, Hashable, Codable, Sendable, CustomStringConvertible {
    public var rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue & 0xFFFFFF
    }

    public init(_ value: UInt32) {
        self.init(rawValue: value)
    }

    public init(wireBytes b0: UInt8, _ b1: UInt8, _ b2: UInt8) {
        self.init(rawValue: UInt32(b0) << 16 | UInt32(b1) << 8 | UInt32(b2))
    }

    public var wireBytes: Bytes {
        [UInt8(rawValue >> 16 & 0xFF), UInt8(rawValue >> 8 & 0xFF), UInt8(rawValue & 0xFF)]
    }

    /// Wire order, e.g. `5F8415`.
    public var description: String { wireBytes.hex }

    /// The same identifier as NXP tools print it, e.g. `15845F`.
    public var nxpNotation: String { Bytes(wireBytes.reversed()).hex }

    /// The card level itself (no application selected).
    public static let picc = ApplicationID(0x000000)
}

/// Answer to GetVersion: what chip this is.
public struct DesfireVersion: Codable, Sendable, Equatable {
    public struct Component: Codable, Sendable, Equatable {
        public var vendor: UInt8
        public var type: UInt8
        public var subtype: UInt8
        public var major: UInt8
        public var minor: UInt8
        public var storage: UInt8
        public var proto: UInt8

        init(_ b: ArraySlice<UInt8>) {
            let b = Array(b)
            vendor = b[0]; type = b[1]; subtype = b[2]; major = b[3]; minor = b[4]; storage = b[5]; proto = b[6]
        }
    }

    public var hardware: Component
    public var software: Component
    public var uid: Data
    public var batch: Data
    /// Production week and year exactly as the card reports them (BCD, e.g. 0x23 0x19 = week 23 of 2019).
    public var productionWeek: UInt8
    public var productionYear: UInt8

    public init?(_ data: Bytes) {
        guard data.count >= 28 else { return nil }
        hardware = Component(data[0..<7])
        software = Component(data[7..<14])
        uid = Data(data[14..<21])
        batch = Data(data[21..<26])
        productionWeek = data[26]
        productionYear = data[27]
    }

    /// Usable memory in bytes. The storage byte encodes 2^(n/2); an odd value means "between
    /// this and the next power of two", which is reported as the lower bound.
    public var storageBytes: Int {
        1 << Int(hardware.storage >> 1)
    }

    /// Human-readable chip generation.
    public var chipName: String {
        let generation: String
        switch (hardware.type, hardware.major) {
        case (0x08, _): generation = "MIFARE DESFire Light"
        case (_, 0x00): generation = "MIFARE DESFire (MF3ICD40)"
        case (_, 0x01): generation = "MIFARE DESFire EV1"
        case (_, 0x12), (_, 0x22): generation = "MIFARE DESFire EV2"
        case (_, 0x30...0x3F): generation = "MIFARE DESFire EV3"
        default: generation = "MIFARE DESFire (Version \([hardware.major].hex).\([hardware.minor].hex))"
        }
        let size = storageBytes >= 1024 ? "\(storageBytes / 1024) KB" : "\(storageBytes) Byte"
        let vendor = hardware.vendor == 0x04 ? "" : ", Hersteller 0x\([hardware.vendor].hex)"
        return "\(generation), \(size)\(vendor)"
    }
}

/// How the card protects the content of a file on the air.
public enum CommunicationMode: String, Codable, Sendable {
    case plain
    case maced
    case enciphered

    init(fileOption: UInt8) {
        switch fileOption & 0x03 {
        case 0x01: self = .maced
        case 0x03: self = .enciphered
        default: self = .plain
        }
    }

    public var description: String {
        switch self {
        case .plain: return "unverschlüsselt"
        case .maced: return "mit Prüfcode (MAC)"
        case .enciphered: return "verschlüsselt"
        }
    }
}

/// Which key each kind of access needs. A key number 0-13 names a key, 0xE means "free for
/// everyone", 0xF means "never".
public struct AccessRights: Codable, Sendable, Equatable {
    public var read: UInt8
    public var write: UInt8
    public var readWrite: UInt8
    public var change: UInt8

    /// The two bytes as transmitted: `[readWrite|change] [read|write]`.
    init(_ first: UInt8, _ second: UInt8) {
        readWrite = first >> 4
        change = first & 0x0F
        read = second >> 4
        write = second & 0x0F
    }

    public static let free: UInt8 = 0xE
    public static let never: UInt8 = 0xF

    /// Reading needs no key.
    public var freeRead: Bool {
        read == Self.free || readWrite == Self.free
    }

    public static func describe(_ nibble: UInt8) -> String {
        switch nibble {
        case free: return "frei"
        case never: return "gesperrt"
        default: return "Schlüssel \(nibble)"
        }
    }

    public var description: String {
        "Lesen: \(Self.describe(read)), Schreiben: \(Self.describe(write)), "
            + "Lesen+Schreiben: \(Self.describe(readWrite)), Ändern: \(Self.describe(change))"
    }
}

/// Answer to GetFileSettings.
public struct FileSettings: Codable, Sendable, Equatable {
    public enum Kind: Codable, Sendable, Equatable {
        case standardData(size: Int)
        case backupData(size: Int)
        /// `limitedCreditValue` is what purse systems use as "amount of the last transaction".
        /// `freeGetValue` lets anyone read the value even if the access rights name a key.
        case value(lowerLimit: Int32, upperLimit: Int32, limitedCreditValue: Int32,
                   limitedCreditEnabled: Bool, freeGetValue: Bool)
        case linearRecord(recordSize: Int, maxRecords: Int, currentRecords: Int)
        case cyclicRecord(recordSize: Int, maxRecords: Int, currentRecords: Int)
        case transactionMAC
        case unknown(type: UInt8)
    }

    public var kind: Kind
    public var communication: CommunicationMode
    public var access: AccessRights
    public var raw: Data

    public init?(_ data: Bytes) {
        guard data.count >= 4 else { return nil }
        communication = CommunicationMode(fileOption: data[1])
        access = AccessRights(data[2], data[3])
        raw = Data(data)

        func int24(_ offset: Int) -> Int {
            Int(unsignedInteger(data[offset..<offset + 3], .littleEndian))
        }

        switch data[0] {
        case 0x00, 0x01:
            guard data.count >= 7 else { return nil }
            kind = data[0] == 0x00 ? .standardData(size: int24(4)) : .backupData(size: int24(4))
        case 0x02:
            guard data.count >= 17 else { return nil }
            kind = .value(
                lowerLimit: signedInt32LE(data[4..<8]),
                upperLimit: signedInt32LE(data[8..<12]),
                limitedCreditValue: signedInt32LE(data[12..<16]),
                limitedCreditEnabled: data[16] & 0x01 != 0,
                freeGetValue: data[16] & 0x02 != 0
            )
        case 0x03, 0x04:
            guard data.count >= 13 else { return nil }
            let (size, max, current) = (int24(4), int24(7), int24(10))
            kind = data[0] == 0x03
                ? .linearRecord(recordSize: size, maxRecords: max, currentRecords: current)
                : .cyclicRecord(recordSize: size, maxRecords: max, currentRecords: current)
        case 0x05:
            kind = .transactionMAC
        default:
            kind = .unknown(type: data[0])
        }
    }

    public var typeName: String {
        switch kind {
        case .standardData: return "Datendatei"
        case .backupData: return "Datendatei (Backup)"
        case .value: return "Wertdatei"
        case .linearRecord: return "Datensatzdatei (linear)"
        case .cyclicRecord: return "Datensatzdatei (zyklisch)"
        case .transactionMAC: return "Transaktions-MAC"
        case .unknown(let type): return "unbekannter Typ 0x\([type].hex)"
        }
    }

    public var isValueFile: Bool {
        if case .value = kind { return true }
        return false
    }
}
