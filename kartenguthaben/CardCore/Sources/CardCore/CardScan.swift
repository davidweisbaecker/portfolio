import Foundation

/// What could be read from one file.
public enum FileContent: Codable, Sendable, Equatable {
    case value(Int32)
    case data(Data)
    case records(Data)
    /// The card answered with an error status (usually: a key is required).
    case refused(DesfireStatus)
    case failed(String)

    /// Raw bytes of a data or record file.
    public var bytes: Bytes? {
        switch self {
        case .data(let data), .records(let data): return Bytes(data)
        default: return nil
        }
    }

    public var isReadable: Bool {
        switch self {
        case .value, .data, .records: return true
        case .refused, .failed: return false
        }
    }
}

public struct FileScan: Codable, Sendable, Equatable, Identifiable {
    public var number: UInt8
    public var settings: FileSettings?
    /// Why `settings` is missing, if the card refused to reveal them.
    public var settingsStatus: DesfireStatus?
    public var content: FileContent

    public var id: UInt8 { number }

    public init(number: UInt8, settings: FileSettings? = nil, settingsStatus: DesfireStatus? = nil,
                content: FileContent) {
        self.number = number
        self.settings = settings
        self.settingsStatus = settingsStatus
        self.content = content
    }
}

public struct ApplicationScan: Codable, Sendable, Equatable, Identifiable {
    public var aid: ApplicationID
    public var keySettings: Data?
    /// The application hides its file list; `files` was found by trying every file number.
    public var fileListRefused: Bool
    public var files: [FileScan]
    /// Set when the application could not even be selected.
    public var problem: String?

    public var id: UInt32 { aid.rawValue }

    public init(aid: ApplicationID, keySettings: Data? = nil, fileListRefused: Bool = false,
                files: [FileScan] = [], problem: String? = nil) {
        self.aid = aid
        self.keySettings = keySettings
        self.fileListRefused = fileListRefused
        self.files = files
        self.problem = problem
    }
}

/// Everything a card reveals without a key.
public struct CardScan: Codable, Sendable, Equatable {
    public var version: DesfireVersion?
    /// The card hides its application list; `applications` only holds the well-known ones that answered.
    public var applicationListRefused: Bool
    public var applications: [ApplicationScan]

    public init(version: DesfireVersion? = nil, applicationListRefused: Bool = false,
                applications: [ApplicationScan] = []) {
        self.version = version
        self.applicationListRefused = applicationListRefused
        self.applications = applications
    }

    public var readableFileCount: Int {
        applications.reduce(0) { $0 + $1.files.filter(\.content.isReadable).count }
    }

    public var fileCount: Int {
        applications.reduce(0) { $0 + $1.files.count }
    }
}

/// Walks over a card and reads every application and file that is public.
public struct CardScanner {
    /// Tried one by one when the card does not list its applications.
    public var fallbackApplications: [ApplicationID]
    /// DESFire applications hold at most 32 files, numbered 0-31.
    public var highestFileNumber: UInt8
    /// Called with (finished applications, total applications).
    public var onProgress: (@Sendable (Int, Int) -> Void)?

    public init(fallbackApplications: [ApplicationID] = PurseProfile.builtIn.map(\.aid),
                highestFileNumber: UInt8 = 31,
                onProgress: (@Sendable (Int, Int) -> Void)? = nil) {
        self.fallbackApplications = fallbackApplications
        self.highestFileNumber = highestFileNumber
        self.onProgress = onProgress
    }

    /// Throws if the link fails or the card is not a DESFire. Refusals by the card are
    /// recorded in the result instead.
    public func scan(_ card: DesfireCard) async throws -> CardScan {
        var scan = CardScan()

        switch try await attempt({ try await card.getVersion() }) {
        case .success(let version): scan.version = version
        case .failure(let error):
            if case .notDesfire = error { throw error }
        }

        let aids: [ApplicationID]
        switch try await attempt({ try await card.getApplicationIDs() }) {
        case .success(let list):
            aids = list
        case .failure(let error):
            if case .notDesfire = error { throw error }
            scan.applicationListRefused = true
            aids = fallbackApplications
        }

        onProgress?(0, aids.count)
        for (index, aid) in aids.enumerated() {
            if let application = try await scanApplication(aid, card, listed: !scan.applicationListRefused) {
                scan.applications.append(application)
            }
            onProgress?(index + 1, aids.count)
        }
        return scan
    }

    private func scanApplication(_ aid: ApplicationID, _ card: DesfireCard, listed: Bool) async throws
        -> ApplicationScan? {
        var application = ApplicationScan(aid: aid)

        if case .failure(let error) = try await attempt({ try await card.selectApplication(aid) }) {
            // A guessed application that is simply absent is not worth reporting.
            if !listed, error.status == .applicationNotFound { return nil }
            application.problem = error.description
            return application
        }

        if case .success(let settings) = try await attempt({ try await card.getKeySettings() }) {
            application.keySettings = Data(settings)
        }

        let candidates: [UInt8]
        switch try await attempt({ try await card.getFileIDs() }) {
        case .success(let ids):
            candidates = ids.sorted()
        case .failure:
            application.fileListRefused = true
            candidates = Array(0...highestFileNumber)
        }

        for number in candidates {
            if let file = try await scanFile(number, card, listed: !application.fileListRefused) {
                application.files.append(file)
            }
        }
        return application
    }

    /// Returns nil for a guessed file number that does not exist.
    private func scanFile(_ number: UInt8, _ card: DesfireCard, listed: Bool) async throws -> FileScan? {
        switch try await attempt({ try await card.getFileSettings(number) }) {
        case .success(let settings):
            let content: FileContent
            switch settings.kind {
            case .value:
                content = try await read { .value(try await card.getValue(number)) }
            case .linearRecord(_, _, let current), .cyclicRecord(_, _, let current):
                // ReadRecords on an empty record file is answered with a boundary error.
                content = current == 0
                    ? .records(Data())
                    : try await read { .records(Data(try await card.readRecords(number))) }
            case .standardData, .backupData, .transactionMAC, .unknown:
                content = try await read { .data(Data(try await card.readData(number))) }
            }
            return FileScan(number: number, settings: settings, content: content)

        case .failure(let error):
            if !listed, error.status == .fileNotFound { return nil }

            // The settings are private, the content may still be public (Magna Carta cards
            // behave like this). Without the file type, try each read command in turn.
            let readers: [() async throws -> FileContent] = [
                { .value(try await card.getValue(number)) },
                { .data(Data(try await card.readData(number))) },
                { .records(Data(try await card.readRecords(number))) },
            ]
            var refusals = [FileContent]()
            for reader in readers {
                let content = try await read(reader)
                if content.isReadable {
                    return FileScan(number: number, settingsStatus: error.status, content: content)
                }
                refusals.append(content)
            }
            if !listed, refusals.allSatisfy({ $0 == .refused(.fileNotFound) }) { return nil }
            // Report the answer that says most: "needs a key" beats "wrong command for this file type".
            let content = refusals.first { $0 == .refused(.authenticationError) } ?? refusals[1]
            return FileScan(number: number, settingsStatus: error.status, content: content)
        }
    }

    /// Runs card commands; a refusal by the card becomes a value, a broken link still throws.
    private func attempt<T>(_ body: () async throws -> T) async throws -> Result<T, DesfireError> {
        do {
            return .success(try await body())
        } catch let error as DesfireError {
            return .failure(error)
        }
    }

    private func read(_ body: () async throws -> FileContent) async throws -> FileContent {
        switch try await attempt(body) {
        case .success(let content): return content
        case .failure(let error):
            if let status = error.status { return .refused(status) }
            return .failed(error.description)
        }
    }
}

// MARK: - Comparing two scans

/// A file whose content differs between two scans of the same card.
public struct FileChange: Sendable, Equatable, Identifiable {
    public var aid: ApplicationID
    public var file: UInt8
    public var before: FileContent
    public var after: FileContent
    /// Byte positions that differ (data and record files only).
    public var changedOffsets: [Int]

    public var id: String { "\(aid)-\(file)" }
}

public extension CardScan {
    /// Files that exist in both scans and whose content changed. Paying in the canteen
    /// between two scans makes the purse show up here.
    func changes(since older: CardScan) -> [FileChange] {
        var changes = [FileChange]()
        for application in applications {
            guard let oldApplication = older.applications.first(where: { $0.aid == application.aid }) else { continue }
            for file in application.files {
                guard let oldFile = oldApplication.files.first(where: { $0.number == file.number }),
                      oldFile.content != file.content else { continue }
                var offsets = [Int]()
                if let new = file.content.bytes, let old = oldFile.content.bytes {
                    let shared = min(new.count, old.count)
                    offsets = (0..<shared).filter { new[$0] != old[$0] }
                    offsets += shared..<max(new.count, old.count)
                }
                changes.append(FileChange(aid: application.aid, file: file.number,
                                          before: oldFile.content, after: file.content,
                                          changedOffsets: offsets))
            }
        }
        return changes
    }
}

// MARK: - Text report

public extension CardScan {
    /// Plain-text dump for sharing or comparing by hand.
    /// The chip's serial number is left out unless `includeUID` is set.
    func report(includeUID: Bool = false) -> String {
        var lines = ["Karten-Analyse"]
        if let version {
            lines.append("Chip: \(version.chipName)")
            if includeUID { lines.append("Seriennummer (UID): \(Bytes(version.uid).hex)") }
        } else {
            lines.append("Chip: Version nicht lesbar")
        }
        if applicationListRefused {
            lines.append("Die Karte gibt ihre Anwendungsliste nicht preis; es wurden nur bekannte Anwendungen geprüft.")
        }
        lines.append("Anwendungen: \(applications.count), Dateien: \(fileCount), davon lesbar: \(readableFileCount)")

        for application in applications {
            lines.append("")
            lines.append("Anwendung \(application.aid) (NXP-Schreibweise \(application.aid.nxpNotation))")
            if let problem = application.problem {
                lines.append("  nicht auswählbar: \(problem)")
            }
            if let keySettings = application.keySettings {
                lines.append("  Schlüsseleinstellungen: \(Bytes(keySettings).spacedHex)")
            }
            if application.fileListRefused {
                lines.append("  Dateiliste nicht öffentlich, Dateinummern 0-31 wurden einzeln geprüft")
            }
            if application.files.isEmpty, application.problem == nil {
                lines.append("  keine Dateien gefunden")
            }
            for file in application.files {
                lines += file.reportLines()
            }
        }
        return lines.joined(separator: "\n")
    }
}

extension FileScan {
    func reportLines() -> [String] {
        var lines = [String]()
        let number = [self.number].hex
        if let settings {
            lines.append("  Datei \(number): \(settings.typeName), \(settings.communication.description)")
            lines.append("    Zugriff: \(settings.access.description)")
            switch settings.kind {
            case .standardData(let size), .backupData(let size):
                lines.append("    Größe: \(size) Byte")
            case .value(let lower, let upper, let limited, let limitedEnabled, let freeGet):
                lines.append("    Grenzen: \(lower) bis \(upper), Limited Credit: \(limited)"
                    + (limitedEnabled ? " (aktiv)" : "") + (freeGet ? ", Wert frei lesbar" : ""))
            case .linearRecord(let size, let max, let current), .cyclicRecord(let size, let max, let current):
                lines.append("    Datensätze: \(current) von \(max), je \(size) Byte")
            case .transactionMAC, .unknown:
                break
            }
        } else if let settingsStatus {
            lines.append("  Datei \(number): Einstellungen nicht lesbar – \(settingsStatus.description)")
        } else {
            lines.append("  Datei \(number): Einstellungen nicht lesbar")
        }

        switch content {
        case .value(let value):
            lines.append("    Wert: \(value)")
        case .data(let data), .records(let data):
            if data.isEmpty {
                lines.append("    (leer)")
            } else {
                lines += hexDump(Bytes(data)).map { "    " + $0 }
            }
        case .refused(let status):
            lines.append("    Inhalt nicht lesbar – \(status.description)")
        case .failed(let message):
            lines.append("    Inhalt nicht lesbar – \(message)")
        }
        return lines
    }
}

/// Classic hex dump: offset, sixteen bytes, printable ASCII.
public func hexDump(_ bytes: Bytes, bytesPerLine: Int = 16) -> [String] {
    stride(from: 0, to: bytes.count, by: bytesPerLine).map { start in
        let chunk = bytes[start..<min(start + bytesPerLine, bytes.count)]
        let offset = [UInt8(start >> 8 & 0xFF), UInt8(start & 0xFF)].hex
        let padding = String(repeating: "   ", count: bytesPerLine - chunk.count)
        let ascii = String(decoding: chunk.map { (0x20...0x7E).contains($0) ? $0 : UInt8(ascii: ".") }, as: UTF8.self)
        return "\(offset)  \(chunk.spacedHex)\(padding)  \(ascii)"
    }
}
