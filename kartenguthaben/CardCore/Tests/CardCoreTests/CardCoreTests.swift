import XCTest
@testable import CardCore

final class BytesTests: XCTestCase {
    func testHexFormatting() {
        XCTAssertEqual(([0x5F, 0x84, 0x15] as Bytes).hex, "5F8415")
        XCTAssertEqual(([0x00, 0x0A, 0xFF] as Bytes).spacedHex, "00 0A FF")
        XCTAssertEqual(([] as Bytes).hex, "")
    }

    func testHexParsing() {
        XCTAssertEqual(Bytes(hex: "5f 84:15"), [0x5F, 0x84, 0x15])
        XCTAssertEqual(Bytes(hex: ""), [])
        XCTAssertNil(Bytes(hex: "5F8"))
        XCTAssertNil(Bytes(hex: "ZZ"))
    }

    func testIntegers() {
        XCTAssertEqual(unsignedInteger([0x12, 0x34] as Bytes, .bigEndian), 0x1234)
        XCTAssertEqual(unsignedInteger([0x12, 0x34] as Bytes, .littleEndian), 0x3412)
        XCTAssertEqual(signedInt32LE([0x34, 0x30, 0x00, 0x00] as Bytes), 12_340)
        XCTAssertEqual(signedInt32LE([0xFF, 0xFF, 0xFF, 0xFF] as Bytes), -1)
        XCTAssertEqual(threeBytesLE(0x010203), [0x03, 0x02, 0x01])
    }
}

final class DesfireFramingTests: XCTestCase {
    func testCommandsAreWrappedAsISOAPDUs() {
        XCTAssertEqual(DesfireCard.wrap(.getVersion, []), [0x90, 0x60, 0x00, 0x00, 0x00])
        XCTAssertEqual(DesfireCard.wrap(.selectApplication, ApplicationID(0x5F8415).wireBytes),
                       [0x90, 0x5A, 0x00, 0x00, 0x03, 0x5F, 0x84, 0x15, 0x00])
        XCTAssertEqual(DesfireCard.wrap(.getValue, [0x01]), [0x90, 0x6C, 0x00, 0x00, 0x01, 0x01, 0x00])
    }

    func testReadDataSendsOffsetAndLengthLeastSignificantByteFirst() async throws {
        let simulated = SimulatedCard()
        simulated.applications[ApplicationID(0x112233)] = .init(files: [
            5: SimulatedCard.dataFile(Bytes(0..<100)),
        ])
        let card = DesfireCard(transport: simulated)
        try await card.selectApplication(ApplicationID(0x112233))
        let slice = try await card.readData(5, offset: 0x10, length: 0x20)

        XCTAssertEqual(slice, Bytes(0x10..<0x30))
        XCTAssertEqual(simulated.commands.last,
                       [0x90, 0xBD, 0x00, 0x00, 0x07, 0x05, 0x10, 0x00, 0x00, 0x20, 0x00, 0x00, 0x00])
    }

    func testLongAnswersAreCollectedAcrossAdditionalFrames() async throws {
        let content = (0..<150).map { UInt8($0) }
        let simulated = SimulatedCard()
        simulated.applications[ApplicationID(0x112233)] = .init(files: [3: SimulatedCard.dataFile(content)])
        let card = DesfireCard(transport: simulated)
        try await card.selectApplication(ApplicationID(0x112233))

        let read = try await card.readData(3)

        XCTAssertEqual(read, content)
        // 150 bytes at 59 per frame: the read itself plus two continuation requests.
        XCTAssertEqual(simulated.instructionBytes, [0x5A, 0xBD, 0xAF, 0xAF])
        XCTAssertEqual(simulated.commands.last, [0x90, 0xAF, 0x00, 0x00, 0x00])
    }

    func testRefusalsAreThrownAsStatus() async throws {
        let card = DesfireCard(transport: SimulatedCard())
        do {
            try await card.selectApplication(ApplicationID(0xABCDEF))
            XCTFail("selecting a missing application must fail")
        } catch let error as DesfireError {
            XCTAssertEqual(error, .status(.applicationNotFound))
        }
    }

    func testForeignCardIsRecognised() async throws {
        let simulated = SimulatedCard()
        simulated.foreignStatusWord = (0x6E, 0x00)
        do {
            _ = try await DesfireCard(transport: simulated).getVersion()
            XCTFail("a non-DESFire answer must fail")
        } catch let error as DesfireError {
            XCTAssertEqual(error, .notDesfire(sw1: 0x6E, sw2: 0x00))
        }
    }

    func testEndlessContinuationIsStopped() async throws {
        struct Babbler: CardTransport {
            func transceive(_ apdu: Bytes) async throws -> APDUResponse {
                APDUResponse(data: [0x00], sw1: 0x91, sw2: 0xAF)
            }
        }
        do {
            _ = try await DesfireCard(transport: Babbler()).getFileIDs()
            XCTFail("must give up")
        } catch let error as DesfireError {
            XCTAssertEqual(error, .tooManyFrames)
        }
    }

    /// The app must be unable to change a card. This pins the command set to read-only
    /// commands, so adding a writing command breaks the build of this test deliberately.
    func testOnlyReadCommandsExist() {
        let allowed: Set<UInt8> = [0x60, 0x6A, 0x5A, 0x45, 0x6F, 0xF5, 0xBD, 0x6C, 0xBB, 0xAF]
        XCTAssertEqual(Set(DesfireCommand.allCases.map(\.rawValue)), allowed)

        let writing: Set<UInt8> = [
            0x0C, 0xDC, 0x1C, 0xC7, 0xA7,       // credit, debit, limited credit, commit, abort
            0x3D, 0x3B, 0xEB,                   // write data, write record, clear records
            0xCA, 0xDA, 0xCD, 0xCB, 0xCC, 0xC1, 0xC0, 0xDF, // create/delete applications and files
            0xC4, 0x54, 0x5F, 0x5C, 0xFC,       // change key/settings, set configuration, format
            0x0A, 0x1A, 0xAA, 0x71, 0x77,       // authenticate (never needed for public data)
        ]
        XCTAssertTrue(allowed.isDisjoint(with: writing))
    }
}

final class ModelParsingTests: XCTestCase {
    func testVersion() async throws {
        let version = try await DesfireCard(transport: SimulatedCard()).getVersion()
        XCTAssertEqual(version.chipName, "MIFARE DESFire EV1, 4 KB")
        XCTAssertEqual(Bytes(version.uid).hex, "04112233445566")
        XCTAssertEqual(version.storageBytes, 4096)
        XCTAssertEqual(version.productionWeek, 0x23)
    }

    func testChipGenerations() {
        func name(type: UInt8 = 0x01, major: UInt8, storage: UInt8) -> String? {
            var raw = SimulatedCard.ev1Version
            raw[1] = type; raw[3] = major; raw[5] = storage
            return DesfireVersion(raw)?.chipName
        }
        XCTAssertEqual(name(major: 0x00, storage: 0x18), "MIFARE DESFire (MF3ICD40), 4 KB")
        XCTAssertEqual(name(major: 0x12, storage: 0x16), "MIFARE DESFire EV2, 2 KB")
        XCTAssertEqual(name(major: 0x33, storage: 0x1A), "MIFARE DESFire EV3, 8 KB")
        XCTAssertEqual(name(type: 0x08, major: 0x30, storage: 0x13), "MIFARE DESFire Light, 512 Byte")
        XCTAssertNil(DesfireVersion(Bytes(repeating: 0, count: 27)))
    }

    func testApplicationIDNotations() {
        let aid = ApplicationID(wireBytes: 0x5F, 0x84, 0x15)
        XCTAssertEqual(aid, ApplicationID(0x5F8415))
        XCTAssertEqual(aid.description, "5F8415")
        XCTAssertEqual(aid.nxpNotation, "15845F")
        XCTAssertEqual(aid.wireBytes, [0x5F, 0x84, 0x15])
    }

    func testValueFileSettings() throws {
        let raw = SimulatedCard.valueSettings(lower: 0, upper: 150_000, limitedCredit: 3_500, options: 0x03)
        let settings = try XCTUnwrap(FileSettings(raw))
        XCTAssertEqual(settings.kind, .value(lowerLimit: 0, upperLimit: 150_000, limitedCreditValue: 3_500,
                                             limitedCreditEnabled: true, freeGetValue: true))
        XCTAssertEqual(settings.communication, .plain)
        XCTAssertTrue(settings.isValueFile)
        // 0x10 0xE1: read+write key 1, change key 0, read free, write key 1.
        XCTAssertEqual(settings.access.readWrite, 1)
        XCTAssertEqual(settings.access.change, 0)
        XCTAssertEqual(settings.access.read, 0xE)
        XCTAssertEqual(settings.access.write, 1)
        XCTAssertTrue(settings.access.freeRead)
    }

    func testOtherFileSettings() throws {
        let data = try XCTUnwrap(FileSettings([0x00, 0x03, 0x00, 0x10, 0x20, 0x00, 0x00]))
        XCTAssertEqual(data.kind, .standardData(size: 32))
        XCTAssertEqual(data.communication, .enciphered)
        XCTAssertFalse(data.access.freeRead)

        let backup = try XCTUnwrap(FileSettings([0x01, 0x01, 0xEE, 0xEE, 0x00, 0x01, 0x00]))
        XCTAssertEqual(backup.kind, .backupData(size: 256))
        XCTAssertEqual(backup.communication, .maced)

        let records = try XCTUnwrap(FileSettings(SimulatedCard.recordSettings(recordSize: 16, max: 10, current: 3)))
        XCTAssertEqual(records.kind, .cyclicRecord(recordSize: 16, maxRecords: 10, currentRecords: 3))

        XCTAssertEqual(FileSettings([0x7F, 0x00, 0x00, 0x00])?.kind, .unknown(type: 0x7F))
        XCTAssertNil(FileSettings([0x02, 0x00, 0x00, 0x00, 0x01]), "truncated value settings")
        XCTAssertNil(FileSettings([0x00]))
    }

    func testIntegerEncodings() {
        XCTAssertEqual(IntegerEncoding.uint16BE.decode([0x04, 0xD2] as Bytes), 1234)
        XCTAssertEqual(IntegerEncoding.uint16LE.decode([0xD2, 0x04] as Bytes), 1234)
        XCTAssertEqual(IntegerEncoding.uint24BE.decode([0x00, 0x04, 0xD2] as Bytes), 1234)
        XCTAssertEqual(IntegerEncoding.uint32LE.decode([0xD2, 0x04, 0x00, 0x00] as Bytes), 1234)
        XCTAssertEqual(IntegerEncoding.bcd16.decode([0x12, 0x34] as Bytes), 1234)
        XCTAssertEqual(IntegerEncoding.bcd24.decode([0x00, 0x12, 0x34] as Bytes), 1234)
        XCTAssertNil(IntegerEncoding.bcd16.decode([0x1A, 0x34] as Bytes), "A is not a decimal digit")
        XCTAssertNil(IntegerEncoding.uint16BE.decode([0x01] as Bytes), "wrong width")
    }
}

final class MoneyTests: XCTestCase {
    func testFormatting() {
        XCTAssertEqual(Money(units: 12_340, unitsPerEuro: 1000).formatted, "12,34 €")
        XCTAssertEqual(Money(cents: 5).formatted, "0,05 €")
        XCTAssertEqual(Money(cents: 0).formatted, "0,00 €")
        XCTAssertEqual(Money(cents: 123_456).formatted, "1234,56 €")
        XCTAssertEqual(Money(units: -505, unitsPerEuro: 1000).formatted, "−0,51 €")
    }

    func testRoundingToCents() {
        XCTAssertEqual(Money(units: 12_345, unitsPerEuro: 1000).cents, 1235)
        XCTAssertEqual(Money(units: 12_344, unitsPerEuro: 1000).cents, 1234)
        XCTAssertEqual(Money(units: -12_345, unitsPerEuro: 1000).cents, -1235)
        XCTAssertEqual(Money(units: 123_400, unitsPerEuro: 10_000).cents, 1234)
    }

    func testParsingTypedAmounts() {
        XCTAssertEqual(Money.parseCents("12,34"), 1234)
        XCTAssertEqual(Money.parseCents("12.3"), 1230)
        XCTAssertEqual(Money.parseCents("12"), 1200)
        XCTAssertEqual(Money.parseCents(" 0,05 € "), 5)
        XCTAssertEqual(Money.parseCents("7,5€"), 750)
        XCTAssertEqual(Money.parseCents("3 EUR"), 300)
        XCTAssertNil(Money.parseCents(""))
        XCTAssertNil(Money.parseCents("abc"))
        XCTAssertNil(Money.parseCents("1,234"))
        XCTAssertNil(Money.parseCents("-3"))
        XCTAssertNil(Money.parseCents("12,"))
        XCTAssertNil(Money.parseCents("1.2.3"))
    }
}

final class PurseReaderTests: XCTestCase {
    func testInterCardBalanceAndLastTransaction() async throws {
        let simulated = SimulatedCard.interCard(balance: 12_340, lastTransaction: 3_500)
        let result = try await PurseReader.readFirst(of: PurseProfile.builtIn, from: DesfireCard(transport: simulated))

        let reading = try XCTUnwrap(result.reading)
        XCTAssertEqual(reading.profile.id, "intercard")
        XCTAssertEqual(reading.balance.formatted, "12,34 €")
        XCTAssertEqual(reading.lastTransaction?.formatted, "3,50 €")
        // Select, read the value, read the settings for the last transaction. Nothing else.
        XCTAssertEqual(simulated.instructionBytes, [0x5A, 0x6C, 0xF5])
        XCTAssertEqual(simulated.commands[0], [0x90, 0x5A, 0x00, 0x00, 0x03, 0x5F, 0x84, 0x15, 0x00])
    }

    func testMagnaCartaBalance() async throws {
        let simulated = SimulatedCard.magnaCarta(cents: 1_234)
        let result = try await PurseReader.readFirst(of: PurseProfile.builtIn, from: DesfireCard(transport: simulated))

        XCTAssertEqual(result.reading?.profile.id, "magnacarta")
        XCTAssertEqual(result.reading?.balance.formatted, "12,34 €")
        XCTAssertNil(result.reading?.lastTransaction)
        XCTAssertEqual(result.attempts.first?.outcome, .notPresent, "InterCard is tried first and is absent")
    }

    func testUnknownCardYieldsNoReading() async throws {
        let simulated = SimulatedCard()
        simulated.applications[ApplicationID(0x123456)] = .init(files: [1: SimulatedCard.valueFile(500)])
        let result = try await PurseReader.readFirst(of: PurseProfile.builtIn, from: DesfireCard(transport: simulated))

        XCTAssertNil(result.reading)
        XCTAssertEqual(result.attempts.map(\.outcome), [.notPresent, .notPresent])
    }

    func testProtectedPurseIsReportedAsProtected() async throws {
        let simulated = SimulatedCard.interCard()
        simulated.applications[ApplicationID(0x5F8415)]?.files[1]?.contentPublic = false
        let outcome = try await PurseReader.read(.interCard, from: DesfireCard(transport: simulated))

        XCTAssertEqual(outcome, .protected(.authenticationError))
    }

    func testMissingPurseFileCountsAsNotPresent() async throws {
        let simulated = SimulatedCard.interCard()
        simulated.applications[ApplicationID(0x5F8415)]?.files[1] = nil
        let outcome = try await PurseReader.read(.interCard, from: DesfireCard(transport: simulated))

        XCTAssertEqual(outcome, .notPresent)
    }

    func testBalanceSurvivesLosingTheCardWhileReadingTheLastTransaction() async throws {
        let simulated = SimulatedCard.interCard(balance: 4_200)
        simulated.linkLostAfter = 2 // select and GetValue succeed, GetFileSettings does not
        let outcome = try await PurseReader.read(.interCard, from: DesfireCard(transport: simulated))

        guard case .read(let reading) = outcome else { return XCTFail("expected a reading, got \(outcome)") }
        XCTAssertEqual(reading.balance.formatted, "4,20 €")
        XCTAssertNil(reading.lastTransaction)
    }

    func testLosingTheCardBeforeTheBalanceIsAnError() async throws {
        let simulated = SimulatedCard.interCard()
        simulated.linkLostAfter = 1
        do {
            _ = try await PurseReader.read(.interCard, from: DesfireCard(transport: simulated))
            XCTFail("must throw")
        } catch is SimulatedCard.LinkLost {}
    }

    func testForeignCardAbortsInsteadOfTryingEveryProfile() async throws {
        let simulated = SimulatedCard()
        simulated.foreignStatusWord = (0x6A, 0x82)
        do {
            _ = try await PurseReader.readFirst(of: PurseProfile.builtIn, from: DesfireCard(transport: simulated))
            XCTFail("must throw")
        } catch let error as DesfireError {
            XCTAssertEqual(error, .notDesfire(sw1: 0x6A, sw2: 0x82))
        }
        XCTAssertEqual(simulated.commands.count, 1)
    }

    func testCustomDataFieldProfile() async throws {
        let simulated = SimulatedCard()
        // 12,34 EUR as 1/1000 EUR, 32 bit little endian at offset 4.
        simulated.applications[ApplicationID(0xA1B2C3)] = .init(files: [
            7: SimulatedCard.dataFile([0xFF, 0xFF, 0xFF, 0xFF, 0x34, 0x30, 0x00, 0x00, 0xAA]),
        ])
        let profile = PurseProfile(id: "x", name: "Test", aid: ApplicationID(0xA1B2C3), file: 7,
                                   location: .dataField(offset: 4, encoding: .uint32LE), unitsPerEuro: 1000)
        let outcome = try await PurseReader.read(profile, from: DesfireCard(transport: simulated))

        guard case .read(let reading) = outcome else { return XCTFail("expected a reading, got \(outcome)") }
        XCTAssertEqual(reading.balance.formatted, "12,34 €")

        var tooFar = profile
        tooFar.location = .dataField(offset: 7, encoding: .uint32LE)
        let short = try await PurseReader.read(tooFar, from: DesfireCard(transport: simulated))
        guard case .unexpected = short else { return XCTFail("expected .unexpected, got \(short)") }
    }
}

final class CardScannerTests: XCTestCase {
    func testScanOfAnOpenCard() async throws {
        let simulated = SimulatedCard.interCard(balance: 12_340, lastTransaction: 3_500)
        let scan = try await CardScanner().scan(DesfireCard(transport: simulated))

        XCTAssertEqual(scan.version?.chipName, "MIFARE DESFire EV1, 4 KB")
        XCTAssertFalse(scan.applicationListRefused)
        XCTAssertEqual(scan.applications.map(\.aid.description), ["010203", "5F8415"])
        let purse = try XCTUnwrap(scan.applications.first { $0.aid == ApplicationID(0x5F8415) })
        XCTAssertEqual(purse.files.map(\.number), [1, 2])
        XCTAssertEqual(purse.files[0].content, .value(12_340))
        XCTAssertEqual(purse.files[1].content, .data(Data(repeating: 0, count: 16)))
        XCTAssertEqual(scan.fileCount, 3)
        XCTAssertEqual(scan.readableFileCount, 3)
    }

    func testScanFindsHiddenFilesByTryingEveryNumber() async throws {
        let simulated = SimulatedCard.magnaCarta(cents: 1_234)
        let scan = try await CardScanner().scan(DesfireCard(transport: simulated))

        XCTAssertTrue(scan.applicationListRefused)
        XCTAssertEqual(scan.applications.map(\.aid.description), ["F080F3"], "absent fallback applications are dropped")
        let application = scan.applications[0]
        XCTAssertTrue(application.fileListRefused)
        XCTAssertEqual(application.files.map(\.number), [2])
        XCTAssertNil(application.files[0].settings)
        XCTAssertEqual(application.files[0].settingsStatus, .authenticationError)
        XCTAssertEqual(application.files[0].content.bytes?[6...7], [0x04, 0xD2])
    }

    func testProtectedFilesAreListedAsRefused() async throws {
        let simulated = SimulatedCard.interCard()
        simulated.applications[ApplicationID(0x5F8415)]?.files[1]?.contentPublic = false
        let scan = try await CardScanner().scan(DesfireCard(transport: simulated))

        let purse = try XCTUnwrap(scan.applications.first { $0.aid == ApplicationID(0x5F8415) })
        XCTAssertEqual(purse.files[0].content, .refused(.authenticationError))
        XCTAssertNotNil(purse.files[0].settings, "settings stay readable")
        XCTAssertEqual(scan.readableFileCount, 2)
    }

    func testRecordFiles() async throws {
        let simulated = SimulatedCard()
        let records = Bytes(repeating: 0xAB, count: 48)
        simulated.applications[ApplicationID(0x445566)] = .init(files: [
            1: .init(settings: SimulatedCard.recordSettings(recordSize: 16, max: 10, current: 3), content: .records(records)),
            2: .init(settings: SimulatedCard.recordSettings(recordSize: 16, max: 10, current: 0), content: .records([])),
        ])
        let scan = try await CardScanner().scan(DesfireCard(transport: simulated))

        XCTAssertEqual(scan.applications[0].files[0].content, .records(Data(records)))
        XCTAssertEqual(scan.applications[0].files[1].content, .records(Data()))
        XCTAssertEqual(simulated.instructionBytes.filter { $0 == 0xBB }.count, 1, "empty record files are not read")
    }

    func testScanNeverSendsAnythingButReadCommands() async throws {
        let allowed = Set(DesfireCommand.allCases.map(\.rawValue))
        for simulated in [SimulatedCard.interCard(), SimulatedCard.magnaCarta(), SimulatedCard()] {
            _ = try await CardScanner().scan(DesfireCard(transport: simulated))
            _ = try await PurseReader.readFirst(of: PurseProfile.builtIn, from: DesfireCard(transport: simulated))
            XCTAssertFalse(simulated.commands.isEmpty)
            XCTAssertTrue(Set(simulated.instructionBytes).isSubset(of: allowed))
            XCTAssertFalse(simulated.instructionBytes.contains(0x1C), "0x1C would be LimitedCredit")
        }
    }

    func testForeignCardIsAnError() async throws {
        let simulated = SimulatedCard()
        simulated.foreignStatusWord = (0x6D, 0x00)
        do {
            _ = try await CardScanner().scan(DesfireCard(transport: simulated))
            XCTFail("must throw")
        } catch let error as DesfireError {
            XCTAssertEqual(error, .notDesfire(sw1: 0x6D, sw2: 0x00))
        }
    }

    func testLosingTheCardAbortsTheScan() async throws {
        let simulated = SimulatedCard.interCard()
        simulated.linkLostAfter = 6
        do {
            _ = try await CardScanner().scan(DesfireCard(transport: simulated))
            XCTFail("must throw")
        } catch is SimulatedCard.LinkLost {}
    }

    func testProgressIsReported() async throws {
        final class Recorder: @unchecked Sendable { var steps = [String]() }
        let recorder = Recorder()
        let scanner = CardScanner(onProgress: { done, total in recorder.steps.append("\(done)/\(total)") })
        _ = try await scanner.scan(DesfireCard(transport: SimulatedCard.interCard()))

        XCTAssertEqual(recorder.steps, ["0/2", "1/2", "2/2"])
    }

    func testReportAndCodableRoundTrip() async throws {
        let scan = try await CardScanner().scan(DesfireCard(transport: SimulatedCard.interCard()))

        let report = scan.report()
        XCTAssertTrue(report.contains("Chip: MIFARE DESFire EV1, 4 KB"))
        XCTAssertTrue(report.contains("Anwendung 5F8415 (NXP-Schreibweise 15845F)"))
        XCTAssertTrue(report.contains("Wert: 12340"))
        XCTAssertTrue(report.contains("4D 41 54 52 49 4B 45 4C"), "hex dump of the ID file")
        XCTAssertTrue(report.contains("MATRIKEL 1234567"), "ASCII column of the hex dump")
        XCTAssertFalse(report.contains("04112233445566"), "the UID is private by default")
        XCTAssertTrue(scan.report(includeUID: true).contains("04112233445566"))

        let decoded = try JSONDecoder().decode(CardScan.self, from: JSONEncoder().encode(scan))
        XCTAssertEqual(decoded, scan)
    }

    func testChangesBetweenTwoScans() async throws {
        let before = try await CardScanner().scan(DesfireCard(transport: SimulatedCard.interCard(balance: 12_340)))
        let after = try await CardScanner().scan(DesfireCard(transport: SimulatedCard.interCard(balance: 8_840)))

        let changes = after.changes(since: before)
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(changes[0].aid, ApplicationID(0x5F8415))
        XCTAssertEqual(changes[0].file, 1)
        XCTAssertEqual(changes[0].before, .value(12_340))
        XCTAssertEqual(changes[0].after, .value(8_840))
        XCTAssertTrue(after.changes(since: after).isEmpty)
    }

    func testChangedOffsetsInDataFiles() async throws {
        let before = try await CardScanner().scan(DesfireCard(transport: SimulatedCard.magnaCarta(cents: 1_234)))
        let after = try await CardScanner().scan(DesfireCard(transport: SimulatedCard.magnaCarta(cents: 884)))

        let changes = after.changes(since: before)
        XCTAssertEqual(changes.map(\.changedOffsets), [[6, 7]])
    }
}

final class BalanceFinderTests: XCTestCase {
    func testFindsTheValueFile() async throws {
        let scan = try await CardScanner().scan(DesfireCard(transport: SimulatedCard.interCard(balance: 12_340)))
        let candidates = BalanceFinder.candidates(in: scan, cents: 1_234)

        let best = try XCTUnwrap(candidates.first)
        XCTAssertEqual(best.aid, ApplicationID(0x5F8415))
        XCTAssertEqual(best.file, 1)
        XCTAssertEqual(best.location, .valueFile)
        XCTAssertEqual(best.unitsPerEuro, 1000)
        XCTAssertEqual(BalanceFinder.amount(of: best, in: scan)?.formatted, "12,34 €")
    }

    func testFindsANumberInsideADataFileAndKeepsTheWidestReading() async throws {
        let scan = try await CardScanner().scan(DesfireCard(transport: SimulatedCard.magnaCarta(cents: 1_234)))
        let candidates = BalanceFinder.candidates(in: scan, cents: 1_234)

        // Bytes 4-7 are 00 00 04 D2: one field, reported once at its widest.
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates[0].location, .dataField(offset: 4, encoding: .uint32BE))
        XCTAssertEqual(candidates[0].unitsPerEuro, 100)
    }

    func testASecondScanSeparatesTheRealPurseFromCoincidences() async throws {
        func card(purse: Int32) -> SimulatedCard {
            let simulated = SimulatedCard.interCard(balance: purse)
            // A constant that happens to equal the first balance in cents (1234 = 04 D2).
            simulated.applications[ApplicationID(0x010203)]?.files[1] = SimulatedCard.dataFile([0x04, 0xD2, 0x99])
            return simulated
        }
        let first = try await CardScanner().scan(DesfireCard(transport: card(purse: 12_340)))
        let second = try await CardScanner().scan(DesfireCard(transport: card(purse: 8_840)))

        let candidates = BalanceFinder.candidates(in: first, cents: 1_234)
        XCTAssertEqual(candidates.count, 2)
        XCTAssertEqual(candidates[0].location, .valueFile, "value files rank first")

        let confirmed = BalanceFinder.confirm(candidates, in: second, cents: 884)
        XCTAssertEqual(confirmed.map(\.location), [.valueFile])
    }

    func testZeroCannotBeSearched() async throws {
        let scan = try await CardScanner().scan(DesfireCard(transport: SimulatedCard.interCard(balance: 0)))
        XCTAssertTrue(BalanceFinder.candidates(in: scan, cents: 0).isEmpty)
    }

    func testCandidateBecomesAWorkingProfile() async throws {
        let simulated = SimulatedCard.magnaCarta(cents: 1_234)
        let scan = try await CardScanner().scan(DesfireCard(transport: simulated))
        let candidate = try XCTUnwrap(BalanceFinder.candidates(in: scan, cents: 1_234).first)
        let profile = candidate.profile(named: "Meine Karte")

        let later = SimulatedCard.magnaCarta(cents: 884)
        let outcome = try await PurseReader.read(profile, from: DesfireCard(transport: later))
        guard case .read(let reading) = outcome else { return XCTFail("expected a reading, got \(outcome)") }
        XCTAssertEqual(reading.balance.formatted, "8,84 €")

        let stored = try JSONDecoder().decode(PurseProfile.self, from: JSONEncoder().encode(profile))
        XCTAssertEqual(stored, profile)
    }
}
