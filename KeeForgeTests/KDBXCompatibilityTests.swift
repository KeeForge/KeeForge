import AuthenticationServices
import CryptoKit
import OneTimeCodes
import XCTest
import KDBXKit
import KDBXXML
@testable import KeeForge

/// The authoritative KDBX edit-semantics matrix.
///
/// Every scenario in `KDBXCompatibilitySupport.artifactDescriptors` is executed
/// by exactly one method here, and the method emits that scenario's written
/// bytes as XCTAttachments for `ci_scripts/run_kdbx_compatibility_gate.sh`.
/// Artifact emission piggybacks on the run that already happened; nothing is
/// re-executed to produce a file. Adding a scenario means adding it to
/// `artifactDescriptors`, running it here through an `ArtifactCollector`, and
/// listing its external expectations (or explicitly listing it as having
/// none) — `test_externalExpectationTables_...` fails otherwise.
final class KDBXCompatibilityTests: XCTestCase {
    private enum KeeOTPMutation: String, CaseIterable {
        case preserve
        case period
        case secret
    }

    /// Smoke fixtures whose scenario is run (and emitted) by a dedicated
    /// deeper test below, so the generic smoke sweep skips them and no
    /// scenario executes twice per suite run. (`kitchen-sink` needs no entry
    /// here — it is not in `smokeFixtures` at all.)
    private static let smokeFixtureIDsWithDedicatedTests: Set<String> = [
        KDBXCompatibilitySupport.Fixture.unknownInnerHeader.id,
    ]

    private var bundle: Bundle {
        Bundle(for: Self.self)
    }

    func test_createdPercentRootNameSurvivesWriteAndReopen() async throws {
        let name = "new%20db 100%"
        let prepared = try await DatabaseCreationService.prepare(request: DatabasePreparationRequest(
            displayName: name,
            password: "creation compatibility password",
            keyFileData: nil,
            keyFileBookmarkData: nil,
            keyFileFilename: nil
        ))
        let parsed = try KDBXParser.parseWithMetaAndHeader(
            data: prepared.encryptedBytes,
            compositeKey: prepared.compositeKey,
            sessionKey: prepared.sessionKey
        )
        let written = try KDBXWriter.write(
            rootGroup: parsed.rootGroup,
            meta: parsed.meta,
            compositeKey: prepared.compositeKey,
            header: parsed.header,
            sessionKey: prepared.sessionKey
        )
        let reopened = try KDBXParser.parseWithMeta(
            data: written,
            compositeKey: prepared.compositeKey,
            sessionKey: prepared.sessionKey
        )
        XCTAssertEqual(prepared.filename, "\(name).kdbx")
        XCTAssertEqual(parsed.rootGroup.groups.first?.name, name)
        XCTAssertEqual(reopened.rootGroup.groups.first?.name, name)
    }

    func test_rejectedCloudCreationRetainsReopenableEncryptedDatabase() async throws {
        guard AppGroupContainer.isRedirectedForTesting else { throw XCTSkip("Requires isolated test App Group") }
        let root = AppGroupContainer.url.appendingPathComponent("compat-creation-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let prepared = try await DatabaseCreationService.prepare(request: DatabasePreparationRequest(
            displayName: "Rejected cloud creation", password: "creation compatibility password",
            keyFileData: nil, keyFileBookmarkData: nil, keyFileFilename: nil))
        let reference = DatabaseReference(id: UUID(), nickname: nil, filename: prepared.filename, bookmarkData: nil,
            keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false, lastOpenedAt: nil,
            addedAt: .now, colorTag: nil, legacyKeychainFilename: nil)
        var environment = CloudFileCreationCoordinator.Environment.live
        environment.queue.appGroupContainerURL = { root }
        environment.queue.createDirectory = { try createDurableDirectory(at: $0, anchor: root) }
        environment.queue.postDarwinNotification = {}
        environment.createFile = { _, _, _, _ in
            throw CloudUploadFailure(underlying: .conflict(remoteRev: nil), outcome: .rejected)
        }
        let operation = UUID()
        do {
            _ = try await CloudFileCreationCoordinator.create(operationID: operation, provider: "ftp", accountID: "test",
                target: "/vault.kdbx", bytes: prepared.encryptedBytes, referenceTemplate: reference, environment: environment)
            XCTFail("Expected conflict")
        } catch let error as CloudProviderError {
            guard case .conflict = error else { return XCTFail("Expected conflict") }
        }
        let recovered = try CloudFileCreationCoordinator.export(operationID: operation, environment: environment)
        XCTAssertEqual(recovered, prepared.encryptedBytes)
        let parsed = try KDBXParser.parseWithMeta(data: recovered, compositeKey: prepared.compositeKey, sessionKey: prepared.sessionKey)
        XCTAssertEqual(parsed.rootGroup.groups.first?.name, "Rejected cloud creation")
    }

    #if os(macOS)
    @MainActor
    func test_nativeCreationWritesReopenableEncryptedDatabase() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = DatabaseCreationViewModel()
        model.databaseName = "Native compatibility"
        model.password = "native creation password"
        model.confirmPassword = model.password
        let result = await model.createLocal { name in directory.appendingPathComponent(name) }
        let created = try XCTUnwrap(result)
        defer { DatabaseListStore.remove(id: created.reference.id) }
        let data = try Data(contentsOf: directory.appendingPathComponent("Native compatibility.kdbx"))
        let reopened = try KDBXParser.parseWithMeta(data: data, compositeKey: created.compositeKey, sessionKey: created.sessionKey)
        XCTAssertEqual(reopened.rootGroup.groups.first?.name, "Native compatibility")
        XCTAssertEqual(Data(SHA512.hash(data: data)), created.openTimeSHA512)
    }
    #endif

    func test_invalidNotesAreRejectedByDraftAndWriterForAESAndTwofish() throws {
        for fixture in [KDBXCompatibilitySupport.Fixture.syntheticRich, .syntheticTwofish] {
            let loaded = try KDBXCompatibilitySupport.load(fixture, bundle: bundle)
            let draft = DatabaseDraft(rootGroup: loaded.rootGroup, meta: loaded.meta, sessionKey: loaded.sessionKey)
            let invalid = EntryDraftPayload(title: "Invalid Notes", notes: "Example heading\u{0}\r\nExample body")
            XCTAssertThrowsError(try draft.apply(.createEntry(parentGroupID: loaded.rootGroup.id, draft: invalid))) { error in
                XCTAssertEqual(error as? KDBXDocument.TextError, .invalidXMLCharacter("\u{0}"))
            }
            XCTAssertTrue(draft.pendingEdits.isEmpty)
            let root = loaded.rootGroup.deepCopy()
            let entry = KPEntry(title: invalid.title, notes: invalid.notes)
            root.entries.append(entry)
            XCTAssertThrowsError(try KDBXWriter.write(
                rootGroup: root, meta: loaded.meta, compositeKey: loaded.compositeKey,
                header: loaded.header, sessionKey: loaded.sessionKey
            )) { error in
                XCTAssertEqual(error as? DocumentWriteFailure, DocumentWriteFailure(
                    error: .invalidXMLCharacter("\u{0}", at: .init(owner: .entry(entry.id), part: .field(key: "Notes"))),
                    ownerName: "Invalid Notes"
                ))
            }
        }
    }

    func test_lowercaseProtectedOpaqueValueWithNULSurvivesKDBXWriteAndReload() throws {
        let loaded = try KDBXCompatibilitySupport.load(.syntheticRich, bundle: bundle)
        var meta = loaded.meta
        meta.unknownXML.append(
            xml: "<Vendor><Value Protected=\"true\">A\u{0}B</Value></Vendor>",
            insertionIndex: 0
        )

        let written = try KDBXWriter.write(
            rootGroup: loaded.rootGroup,
            meta: meta,
            compositeKey: loaded.compositeKey,
            header: loaded.header,
            sessionKey: loaded.sessionKey
        )
        let reparsed = try KDBXParser.parseWithMeta(
            data: written,
            compositeKey: loaded.compositeKey,
            sessionKey: loaded.sessionKey
        )
        XCTAssertTrue(reparsed.meta.unknownXML.nodes.contains {
            $0.xml.contains("<Vendor><Value Protected=\"true\">A\u{0}B</Value></Vendor>")
        })
    }

    func test_allSupportedEditScenarios_writeReparseAndOnlyChangeExpectedSemantics() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)

        // Only the AES rich pass produces artifacts. The Twofish pass re-proves
        // the same edit semantics on a second cipher in-process; its external
        // opener coverage comes from `fixture-smoke-synthetic-twofish`, which
        // avoids doubling every KeePassXC check for no extra signal.
        let rich = try KDBXCompatibilitySupport.load(.syntheticRich, bundle: bundle)
        XCTAssertEqual(
            rich.header.formatVersion,
            .kdbx4(minor: 0),
            "Fixture precondition: KeeForge authors 4.0 until content requires 4.1"
        )
        let updateTarget = try XCTUnwrap(rich.rootGroup.allEntries.first { $0.title == "Compat Update Target" })
        XCTAssertTrue(updateTarget.expires, "Fixture precondition: edits must preserve active expiry")
        XCTAssertEqual(updateTarget.expiryTime, Date(timeIntervalSince1970: 1_893_553_445))
        let untouched = try XCTUnwrap(rich.rootGroup.allEntries.first { $0.title == "Compat Untouched Entry" })
        XCTAssertFalse(untouched.expires, "Fixture precondition: a stored date need not enable expiry")
        XCTAssertEqual(untouched.expiryTime, Date(timeIntervalSince1970: 1_577_934_245))
        var writtenVersions: [String: KDBXContainer.FileVersion] = [:]
        for scenario in KDBXCompatibilitySupport.fullEditScenarios() {
            let result = try collector.run(scenario, on: rich)
            assertHeaderPreserved(result, loaded: rich, scenario: scenario)
            writtenVersions[scenario.id] = result.afterHeader.formatVersion
        }

        // Group tags, custom-icon names, and the Recycle Bin restore reference
        // require 4.1, as in KeePassXC. The external gate also opens these
        // upgraded files with KeePassXC.
        let upgradingScenarioIDs: Set = ["update-group", "rename-custom-icon", "soft-delete-entry", "soft-delete-group"]
        for scenarioID in upgradingScenarioIDs {
            XCTAssertEqual(writtenVersions[scenarioID], .kdbx4(minor: 1), scenarioID)
        }
        for (scenarioID, version) in writtenVersions where !upgradingScenarioIDs.contains(scenarioID) {
            XCTAssertEqual(
                version,
                .kdbx4(minor: 0),
                "\(scenarioID) must not renegotiate the source's header version"
            )
        }

        let twofish = try KDBXCompatibilitySupport.load(.syntheticTwofish, bundle: bundle)
        for scenario in KDBXCompatibilitySupport.fullEditScenarios() {
            let result = try scenario.apply(to: twofish)
            assertHeaderPreserved(result, loaded: twofish, scenario: scenario)
        }

        try collector.emit()
    }

    func test_restoreSavedSubtreePreservesHistoryAttachmentsAndOpaqueMetadata() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)
        let loaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        let group = try XCTUnwrap(loaded.rootGroup.groups.flatMap(\.groups).first { $0.name == "Round Trip" })
        let draft = DatabaseDraft(rootGroup: loaded.rootGroup, meta: loaded.meta, sessionKey: loaded.sessionKey,
                                  binaryPoolFields: loaded.header.innerHeaderBinaryFields)
        let deleted = try draft.apply(.deleteGroup(groupID: group.id, sendToRecycleBin: true))
        let data = try deleted.write(compositeKey: loaded.compositeKey, header: loaded.header, kdfPolicy: .mainApp)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: loaded.compositeKey,
                                                        sessionKey: loaded.sessionKey, kdfPolicy: .mainApp)
        let reopened = KDBXCompatibilitySupport.LoadedFixture(
            fixture: loaded.fixture, rootGroup: parsed.rootGroup, meta: parsed.meta, header: parsed.header,
            compositeKey: loaded.compositeKey, sourceData: data, sessionKey: loaded.sessionKey,
            keyFileData: loaded.keyFileData, bundle: bundle
        )
        let result = try collector.run(KDBXCompatibilitySupport.restoreRichGroupScenario(), on: reopened)
        assertHeaderPreserved(result, loaded: reopened, scenario: KDBXCompatibilitySupport.restoreRichGroupScenario())
        try assertRoundTripFixtureShape(in: result.after)
        try collector.emit()
    }

    func test_softDeleteCreatesRecycleBinWithoutChangingOtherSemantics() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)
        let loaded = try KDBXCompatibilitySupport.load(.syntheticNoRecycleBin, bundle: bundle)

        try collector.run(KDBXCompatibilitySupport.recycleBinCreationScenario(), on: loaded)

        try collector.emit()
    }

    func test_representativeCompatibilityFixtures_writeReparseAndPreserveFixtureShapes() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)

        for fixture in KDBXCompatibilitySupport.smokeFixtures
        where !Self.smokeFixtureIDsWithDedicatedTests.contains(fixture.id) {
            let loaded = try KDBXCompatibilitySupport.load(fixture, bundle: bundle)
            let scenario = KDBXCompatibilitySupport.fixtureSmokeScenario(fixtureID: fixture.id)
            let result = try collector.run(scenario, on: loaded)

            assertSmokeShape(result, fixture: fixture)
        }

        try collector.emit()
    }

    func test_metaWithoutRecycleBinUUID_doesNotDuplicateOpaqueMetaChildrenAcrossSaves() throws {
        // Regression: serializeMeta emitted the index-0 opaque fragments
        // unconditionally, then re-emitted them at the next emission site
        // whenever RecycleBinUUID was absent (knownChildCount never advanced
        // past 0). Every save doubled the pre-RecycleBinUUID Meta children.
        let loaded = try KDBXCompatibilitySupport.load(.syntheticRich, bundle: bundle, sessionKey: entrySessionKey)

        var unknownXML = OpaqueXMLNodes()
        // Opaque Meta children recorded before the first modeled element all
        // sit at insertionIndex 0 (see KDBXParser.recordOpaqueXML, "Meta").
        unknownXML.append(xml: "<Generator>KeeForge-Sweep</Generator>", insertionIndex: 0)
        unknownXML.append(xml: "<DatabaseName>Sweep Meta Fixture</DatabaseName>", insertionIndex: 0)
        unknownXML.append(
            xml: "<CustomData><Item><Key>SweepMetaKey</Key><Value>SweepMetaValue</Value></Item></CustomData>",
            insertionIndex: 0
        )

        // Omit RecycleBinUUID but keep a modeled element (MaintenanceHistoryDays)
        // so the mid-list emission site is exercised, not only trailingOpaqueXML.
        let meta = KPMeta(
            maintenanceHistoryDays: KPMeta.defaultMaintenanceHistoryDays,
            unknownXML: unknownXML
        )

        func writeAndReparseMeta(_ meta: KPMeta) throws -> KPMeta {
            let data = try KDBXWriter.write(
                rootGroup: loaded.rootGroup,
                meta: meta,
                compositeKey: loaded.compositeKey,
                header: loaded.header,
                sessionKey: entrySessionKey
            )
            return try KDBXParser.parseWithMeta(
                data: data,
                compositeKey: loaded.compositeKey,
                sessionKey: entrySessionKey
            ).meta
        }

        func assertNoDuplication(_ reparsed: KPMeta, _ label: String) {
            XCTAssertNil(reparsed.recycleBin, label)
            XCTAssertEqual(reparsed.maintenanceHistoryDays, KPMeta.defaultMaintenanceHistoryDays, label)
            for marker in ["<Generator>", "<DatabaseName>", "<CustomData>", "SweepMetaValue"] {
                let count = reparsed.unknownXML.nodes.filter { $0.xml.contains(marker) }.count
                XCTAssertEqual(count, 1, "\(label): opaque Meta child \(marker) duplicated")
            }
            // Every fragment survives at its original position; none dropped.
            XCTAssertEqual(reparsed.unknownXML.nodes.count, 3, label)
            XCTAssertTrue(reparsed.unknownXML.nodes.allSatisfy { $0.insertionIndex == 0 }, label)
        }

        let firstSave = try writeAndReparseMeta(meta)
        assertNoDuplication(firstSave, "first save")

        // A second save of the already-reparsed Meta must remain stable — the
        // pre-fix bug compounded the duplication on every save.
        let secondSave = try writeAndReparseMeta(firstSave)
        assertNoDuplication(secondSave, "second save")

        XCTAssertEqual(firstSave.unknownXML.nodes, secondSave.unknownXML.nodes)
    }

    /// `unknown-inner-header.kdbx` carries three inner-header fields KDBX4
    /// does not define, one of them spliced between the two binary-pool
    /// entries. A KeeForge save must carry all three through byte-exact,
    /// normalized to before the pool, while the pool itself and the entry's
    /// attachments stay intact.
    func test_unknownInnerHeaderFixture_capturesAndPreservesUnknownInnerHeaderFields() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)
        let loaded = try KDBXCompatibilitySupport.load(.unknownInnerHeader, bundle: bundle)

        XCTAssertEqual(
            loaded.header.unknownInnerHeaderFields,
            [
                KDBXContainer.UnknownHeaderField(id: 0x21, data: Data("mid-pool-unknown-field".utf8)),
                KDBXContainer.UnknownHeaderField(
                    id: 0x7F,
                    data: Data("kdbx-format-hardening-fixture:unknown-field-0x7f-marker".utf8)
                ),
                KDBXContainer.UnknownHeaderField(id: 0x10, data: Data()),
            ],
            "Fixture precondition: the parser must retain all three unknown fields in on-disk order"
        )
        XCTAssertEqual(loaded.header.innerHeaderBinaryFields.count, 2)

        let scenario = KDBXCompatibilitySupport.fixtureSmokeScenario(fixtureID: loaded.fixture.id)
        let result = try collector.run(scenario, on: loaded)

        assertSmokeShape(result, fixture: loaded.fixture)
        XCTAssertEqual(result.afterHeader.unknownInnerHeaderFields, loaded.header.unknownInnerHeaderFields)
        XCTAssertEqual(result.afterHeader.innerHeaderBinaryFields, loaded.header.innerHeaderBinaryFields)

        let entryID = try XCTUnwrap(result.before.entryID(titled: "Inner Header Entry"))
        let before = try XCTUnwrap(result.before.entries[entryID])
        let after = try XCTUnwrap(result.after.entries[entryID])
        XCTAssertEqual(before.attachments.map(\.name).sorted(), ["alpha-attachment.txt", "beta-attachment.txt"])
        XCTAssertEqual(after.attachments, before.attachments)
        XCTAssertEqual(after.attachmentHashes, before.attachmentHashes)
        XCTAssertEqual(after.password, "UnknownHeaderSecret1")

        try collector.emit()
    }

    func test_legacyKDBX31CompatibilityFixture_isReadOnlyAndWriterRejects() throws {
        try KDBXCompatibilitySupport.assertLegacyFixtureIsReadOnly(bundle: bundle)
    }

    /// The master-key-change scenarios: change the password, add an existing
    /// or a newly created key file, and remove a key file. `Scenario.apply` already pins that the old
    /// composite key fails the header HMAC and that the tree survives
    /// unchanged; this method adds the header hygiene — cipher, KDF identity,
    /// and cost parameters preserved, master seed and KDF salt rotated.
    @MainActor
    func test_rekeyScenarios_reEncryptUnderNewKeyAndPreserveHeaderIdentity() async throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)

        let passwordOnly = try KDBXCompatibilitySupport.load(.aesBaseline, bundle: bundle)
        let passwordOnlyResult = try await collector.runLocalRekey(
            KDBXCompatibilitySupport.rekeyPasswordOnlyScenario(),
            on: passwordOnly
        )
        try assertRekeyHeaderHygiene(passwordOnlyResult, loaded: passwordOnly)
        XCTAssertNil(passwordOnlyResult.rekey?.keyFileData)

        let addKeyfile = try KDBXCompatibilitySupport.load(.aesBaseline, bundle: bundle)
        let addKeyfileResult = try collector.run(
            KDBXCompatibilitySupport.rekeyAddKeyfileScenario(),
            on: addKeyfile
        )
        try assertRekeyHeaderHygiene(addKeyfileResult, loaded: addKeyfile)
        XCTAssertNotNil(
            addKeyfileResult.rekey?.keyFileData,
            "The add-keyfile scenario must record key-file bytes for the external gate"
        )

        let addGeneratedKeyfile = try KDBXCompatibilitySupport.load(.aesBaseline, bundle: bundle)
        let addGeneratedKeyfileResult = try collector.run(
            KDBXCompatibilitySupport.rekeyAddGeneratedKeyfileScenario(),
            on: addGeneratedKeyfile
        )
        try assertRekeyHeaderHygiene(addGeneratedKeyfileResult, loaded: addGeneratedKeyfile)
        XCTAssertNotNil(
            addGeneratedKeyfileResult.rekey?.keyFileData,
            "The add-generated-keyfile scenario must record key-file bytes for the external gate"
        )

        let removeKeyfile = try KDBXCompatibilitySupport.load(.passwordKeyfile, bundle: bundle)
        let removeKeyfileResult = try collector.run(
            KDBXCompatibilitySupport.rekeyRemoveKeyfileScenario(),
            on: removeKeyfile
        )
        try assertRekeyHeaderHygiene(removeKeyfileResult, loaded: removeKeyfile)
        XCTAssertNil(
            removeKeyfileResult.rekey?.keyFileData,
            "The remove-keyfile scenario's manifest entry must carry no key file"
        )

        let keyfileOnly = try KDBXCompatibilitySupport.load(.passwordKeyfile, bundle: bundle)
        let keyfileOnlyResult = try collector.run(
            KDBXCompatibilitySupport.rekeyKeyfileOnlyScenario(),
            on: keyfileOnly
        )
        try assertRekeyHeaderHygiene(keyfileOnlyResult, loaded: keyfileOnly)
        XCTAssertNil(keyfileOnlyResult.rekey?.password, "The key-file-only manifest entry must carry no password")
        XCTAssertEqual(keyfileOnlyResult.rekey?.keyFileData, keyfileOnly.keyFileData)

        try collector.emit()
    }

    /// The encryption-settings scenarios: every field changed on a
    /// KeeForge-authored AES database, a cipher change that keeps a
    /// foreign-authored KDF, and a move to AES-KDF. Changed header fields carry
    /// the new values, untouched ones carry over, and the credentials stay the
    /// same.
    func test_encryptionSettingsScenarios_rewriteHeaderUnderTheSameKey() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)

        let aesBaseline = try KDBXCompatibilitySupport.load(.aesBaseline, bundle: bundle)
        let chacha = try collector.run(
            KDBXCompatibilitySupport.encryptionSettingsChaCha20Scenario(),
            on: aesBaseline
        )
        XCTAssertNil(chacha.rekey)
        XCTAssertEqual(chacha.afterHeader.cipherID, KDBXOuterCipher.chaCha20.uuid)
        XCTAssertEqual(chacha.afterHeader.compressionFlags, aesBaseline.header.compressionFlags == 1 ? 0 : 1)
        XCTAssertEqual(chacha.afterHeader.kdfParameters.bytes("$UUID"), KDBXKeyDerivation.Algorithm.argon2id.uuid)
        XCTAssertEqual(
            chacha.afterHeader.kdfParameters.uint64("I"),
            DatabaseCreationKDFPreset.balanced.iterations
        )
        XCTAssertEqual(
            chacha.afterHeader.kdfParameters.uint64("M"),
            DatabaseCreationKDFPreset.balanced.memoryBytes
        )
        XCTAssertEqual(chacha.afterHeader.formatVersion, aesBaseline.header.formatVersion)
        XCTAssertEqual(chacha.afterHeader.encryptionIV.count, 12, "ChaCha20 takes a 96-bit nonce")

        let twofish = try KDBXCompatibilitySupport.load(.foreignTwofish, bundle: bundle)
        let aes = try collector.run(
            KDBXCompatibilitySupport.encryptionSettingsAES256Scenario(),
            on: twofish
        )
        XCTAssertNil(aes.rekey)
        XCTAssertEqual(aes.afterHeader.cipherID, KDBXOuterCipher.aes256CBC.uuid)
        XCTAssertEqual(aes.afterHeader.encryptionIV.count, 16)
        XCTAssertEqual(aes.afterHeader.compressionFlags, twofish.header.compressionFlags == 1 ? 0 : 1)
        for key in ["$UUID", "I", "M", "P", "V"] {
            XCTAssertEqual(
                String(describing: aes.afterHeader.kdfParameters[key]),
                String(describing: twofish.header.kdfParameters[key]),
                "KDF parameter \(key) must carry over"
            )
        }
        XCTAssertNotEqual(
            aes.afterHeader.kdfParameters.bytes("S"),
            twofish.header.kdfParameters.bytes("S"),
            "The KDF salt still rotates"
        )

        XCTAssertNotEqual(aesBaseline.header.kdfParameters.bytes("$UUID"), KDBXKeyDerivation.Algorithm.aesKDF.uuid, "Fixture precondition")
        let aesKDF = try collector.run(
            KDBXCompatibilitySupport.encryptionSettingsAESKDFScenario(),
            on: aesBaseline
        )
        XCTAssertNil(aesKDF.rekey)
        XCTAssertEqual(aesKDF.afterHeader.kdfParameters.bytes("$UUID"), KDBXKeyDerivation.Algorithm.aesKDF.uuid)
        XCTAssertEqual(aesKDF.afterHeader.kdfParameters.uint64("R"), DatabaseCreationDefaults.aesKDFRounds)
        XCTAssertEqual((aesKDF.afterHeader.kdfParameters.bytes("S"))?.count, 32)
        XCTAssertEqual(aesKDF.afterHeader.cipherID, aesBaseline.header.cipherID, "AES-KDF leaves the cipher alone")
        XCTAssertEqual(aesKDF.afterHeader.compressionFlags, aesBaseline.header.compressionFlags)
        XCTAssertEqual(aesKDF.afterHeader.formatVersion, aesBaseline.header.formatVersion)

        try collector.emit()
    }

    /// Rekey reuses the source header, so identity and cost settings carry
    /// over while every per-write random value must rotate.
    private func assertRekeyHeaderHygiene(
        _ result: KDBXCompatibilitySupport.ScenarioResult,
        loaded: KDBXCompatibilitySupport.LoadedFixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let label = "\(loaded.fixture.id)/rekey"
        let rekey = try XCTUnwrap(result.rekey, label, file: file, line: line)
        XCTAssertNotEqual(rekey.compositeKey, loaded.compositeKey, label, file: file, line: line)

        XCTAssertEqual(result.afterHeader.cipherID, loaded.header.cipherID, label, file: file, line: line)
        XCTAssertEqual(result.afterHeader.formatVersion, loaded.header.formatVersion, label, file: file, line: line)
        XCTAssertEqual(
            result.afterHeader.kdfParameters.bytes("$UUID"),
            loaded.header.kdfParameters.bytes("$UUID"),
            label,
            file: file,
            line: line
        )
        // Cost parameters for both KDF families; absent keys compare nil == nil.
        XCTAssertEqual(
            result.afterHeader.kdfParameters.uint64("I"),
            loaded.header.kdfParameters.uint64("I"),
            label, file: file, line: line
        )
        XCTAssertEqual(
            result.afterHeader.kdfParameters.uint64("M"),
            loaded.header.kdfParameters.uint64("M"),
            label, file: file, line: line
        )
        XCTAssertEqual(
            result.afterHeader.kdfParameters.uint32("P"),
            loaded.header.kdfParameters.uint32("P"),
            label, file: file, line: line
        )
        XCTAssertEqual(
            result.afterHeader.kdfParameters.uint64("R"),
            loaded.header.kdfParameters.uint64("R"),
            label, file: file, line: line
        )

        let sourceSalt = try XCTUnwrap(loaded.header.kdfParameters.bytes("S"), label, file: file, line: line)
        let writtenSalt = try XCTUnwrap(result.afterHeader.kdfParameters.bytes("S"), label, file: file, line: line)
        XCTAssertNotEqual(writtenSalt, sourceSalt, "\(label): KDF salt must rotate", file: file, line: line)
        XCTAssertEqual(writtenSalt.count, sourceSalt.count, label, file: file, line: line)
        XCTAssertNotEqual(
            result.afterHeader.masterSeed,
            loaded.header.masterSeed,
            "\(label): master seed must rotate",
            file: file,
            line: line
        )
    }

    /// The kitchen-sink fixture's dedicated pass. It is deliberately absent
    /// from `smokeFixtures` so its smoke scenario runs exactly once — here,
    /// where the attachment, group-tag, opaque-XML and outer-header invariants
    /// can be asserted on the same reparsed snapshots — followed by the five
    /// edit scenarios that belong to it.
    ///
    /// `keepassxc-cli` has no verb that prints group tags, an unknown
    /// outer-header field, or opaque XML, so the external gate can only prove
    /// the rewritten database opens with its structure, attachments and
    /// protected values intact; those three preservation proofs are in-process,
    /// on the snapshots asserted here and in the scenarios' own checks.
    func test_kitchenSinkFixture_preservesAttachmentsTagsOpaqueXMLAndOuterHeaderAcrossScenarios() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)

        // fixtureSmoke: creating an unrelated entry should not disturb any
        // existing entry's attachments, their resolved pool bytes, any group's
        // tags, has-element flag, or structured <Notes>, any opaque fragment,
        // or the header field KeeForge does not model.
        let smokeLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        XCTAssertEqual(
            smokeLoaded.header.formatVersion,
            .kdbx4(minor: 1),
            "Fixture precondition: group tags are a KDBX 4.1 feature and the fixture must really be 4.1"
        )
        // KDBX 4.1's `PublicCustomData` (id 0x0C) is plugin data KeeForge
        // never interprets; it has to survive a save byte-for-byte.
        let publicCustomData = try XCTUnwrap(
            smokeLoaded.header.unknownOuterHeaderFields.first { $0.id == 12 }
        )
        XCTAssertNotNil(publicCustomData.data.range(of: Data("KeeForgeFixture".utf8)))
        XCTAssertNotNil(publicCustomData.data.range(of: Data("KDBX 4.1 public custom data".utf8)))

        let smokeResult = try collector.run(
            KDBXCompatibilitySupport.fixtureSmokeScenario(fixtureID: KDBXCompatibilitySupport.Fixture.kitchenSink.id),
            on: smokeLoaded
        )
        assertSmokeShape(smokeResult, fixture: smokeLoaded.fixture)
        XCTAssertEqual(
            smokeResult.afterHeader.formatVersion,
            .kdbx4(minor: 1),
            "A rewrite must keep the source's 4.1 version, not renegotiate it"
        )
        XCTAssertEqual(
            smokeResult.afterHeader.unknownOuterHeaderFields,
            smokeLoaded.header.unknownOuterHeaderFields
        )
        try assertGroupTagFixtureShape(in: smokeResult.before)
        try assertGroupTagFixtureShape(in: smokeResult.after)
        try assertRoundTripFixtureShape(in: smokeResult.before)
        try assertRoundTripFixtureShape(in: smokeResult.after)

        let multiEntryID = try XCTUnwrap(smokeResult.before.entryID(titled: "Multi Attachment Entry"))
        let multiBefore = try XCTUnwrap(smokeResult.before.entries[multiEntryID])
        let multiAfter = try XCTUnwrap(smokeResult.after.entries[multiEntryID])
        XCTAssertEqual(multiBefore.attachments, multiAfter.attachments)
        XCTAssertEqual(Set(multiBefore.attachments.map(\.name)), ["note-ü.txt", "pixel.png"])
        XCTAssertEqual(
            Set(multiBefore.attachmentHashes.compactMap { $0 }),
            [KDBXCompatibilitySupport.AttachmentFixtureHashes.noteUnicodeTxt, KDBXCompatibilitySupport.AttachmentFixtureHashes.pixelPNG]
        )
        XCTAssertEqual(multiBefore.attachmentHashes, multiAfter.attachmentHashes)

        let dedupAEntryID = try XCTUnwrap(smokeResult.before.entryID(titled: "Dedup Entry A"))
        let dedupBEntryID = try XCTUnwrap(smokeResult.before.entryID(titled: "Dedup Entry B"))
        let dedupABefore = try XCTUnwrap(smokeResult.before.entries[dedupAEntryID])
        let dedupBBefore = try XCTUnwrap(smokeResult.before.entries[dedupBEntryID])
        // Both dedup entries reference bytes with the same hash, whether or
        // not the underlying pool physically deduplicates the storage.
        XCTAssertEqual(dedupABefore.attachmentHashes, [KDBXCompatibilitySupport.AttachmentFixtureHashes.sharedBin])
        XCTAssertEqual(dedupBBefore.attachmentHashes, [KDBXCompatibilitySupport.AttachmentFixtureHashes.sharedBin])

        let noAttachmentEntryID = try XCTUnwrap(smokeResult.before.entryID(titled: "No Attachment Entry"))
        XCTAssertEqual(smokeResult.before.entries[noAttachmentEntryID]?.attachments, [])

        // updateEntry: editing non-attachment fields preserves attachments.
        let updateLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        try collector.run(KDBXCompatibilitySupport.attachmentsFixtureUpdateEntryScenario(), on: updateLoaded)

        // softDelete: recycling one dedup entry doesn't disturb its sibling.
        let softDeleteLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        try collector.run(KDBXCompatibilitySupport.attachmentsFixtureSoftDeleteScenario(), on: softDeleteLoaded)

        // addRemove: the entry editor's attachment payload, one kept, one
        // removed, one new file, written through the app's own save path.
        let addRemoveLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        try collector.run(KDBXCompatibilitySupport.attachmentsFixtureAddRemoveScenario(), on: addRemoveLoaded)

        // group-tags updateEntry: editing an entry nested under both tagged
        // groups runs the copyGroup/replacingChildGroup funnel over exactly
        // the groups that carry tags; the scenario's own assertions re-check
        // every group's tags on the reparsed tree.
        let tagUpdateLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        let tagUpdateResult = try collector.run(
            KDBXCompatibilitySupport.groupTagsFixtureUpdateEntryScenario(),
            on: tagUpdateLoaded
        )
        try assertGroupTagFixtureShape(in: tagUpdateResult.after)

        // group-tags updateGroup: authoring a KeeForge group tag on the one
        // group that never carried `<Tags>` must leave the other three states
        // intact. `assertGroupTagFixtureShape` deliberately isn't reused here —
        // it pins `Plain Group` as untagged, which is exactly what this edit
        // changes; the scenario asserts every group's post-edit state itself.
        let tagUpdateGroupLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        let tagUpdateGroupResult = try collector.run(
            KDBXCompatibilitySupport.groupTagsFixtureUpdateGroupScenario(),
            on: tagUpdateGroupLoaded
        )
        XCTAssertEqual(
            tagUpdateGroupResult.afterHeader.formatVersion,
            .kdbx4(minor: 1),
            "A 4.1 source stays 4.1; the version floor never downgrades"
        )

        // change-entry-expiry: the expiration elements a foreign writer put in
        // `<Times>` are rewritten where they stand.
        let expiryLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        try collector.run(KDBXCompatibilitySupport.changeEntryExpiryScenario(), on: expiryLoaded)

        // restore-foreign-recycled-entry: a foreign restore reference and a
        // foreign named icon.
        let restoreLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        try collector.run(KDBXCompatibilitySupport.restoreForeignRecycledEntryScenario(), on: restoreLoaded)

        // merge-icon-renamed-after-deletion: a foreign icon rename beats an
        // older local tombstone.
        let mergeLoaded = try KDBXCompatibilitySupport.load(.kitchenSink, bundle: bundle)
        try collector.run(KDBXCompatibilitySupport.mergeIconRenamedAfterDeletionScenario(), on: mergeLoaded)

        try collector.emit()
    }

    /// KeePassXC's own Recycle Bin restore references, from `keepassxc-cli rm`
    /// and `rmdir`, lead KeeForge back to the original group.
    func test_keepassxcRecycledItems_restoreToTheGroupKeePassXCRecorded() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)
        let loaded = try KDBXCompatibilitySupport.load(.keepassxcRecycled, bundle: bundle)
        XCTAssertEqual(loaded.header.formatVersion, .kdbx4(minor: 1), "Fixture precondition: KeePassXC wrote 4.1")
        let scenario = KDBXCompatibilitySupport.restoreKeePassXCRecycledItemsScenario()
        let result = try collector.run(scenario, on: loaded)
        assertHeaderPreserved(result, loaded: loaded, scenario: scenario)
        try collector.emit()
    }

    /// The `Round Trip` entry's opaque XML and its history-carried attachment.
    ///
    /// `<Binary>` refs are parsed structurally into `KPEntry.attachments`
    /// rather than falling into `unknownXML`, so the attachment is checked by
    /// name and by the pool bytes its ref resolves to — never by a literal
    /// index, which is an artifact of the fixture's pool ordering.
    private func assertRoundTripFixtureShape(
        in snapshot: CompatibilitySnapshot,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let entryID = try XCTUnwrap(
            snapshot.entryID(titled: "Controlled Unknowns"),
            file: file,
            line: line
        )
        let entry = try XCTUnwrap(snapshot.entries[entryID], file: file, line: line)

        XCTAssertEqual(entry.attachments.map(\.name), ["round-trip.txt"], file: file, line: line)
        XCTAssertEqual(
            entry.attachmentHashes,
            [KDBXCompatibilitySupport.AttachmentFixtureHashes.roundTripTxt],
            file: file,
            line: line
        )
        XCTAssertEqual(entry.history.count, 1, file: file, line: line)
        let version = try XCTUnwrap(entry.history.first, file: file, line: line)
        XCTAssertEqual(version.attachments.map(\.name), ["round-trip.txt"], file: file, line: line)
        XCTAssertEqual(version.attachments.map(\.ref), entry.attachments.map(\.ref), file: file, line: line)

        let entryUnknownXML = entry.unknownXML.nodes.map(\.xml).joined()
        XCTAssertFalse(entryUnknownXML.contains("round-trip.txt"), file: file, line: line)
        XCTAssertTrue(entryUnknownXML.contains("RoundTripEntryValue-Expected"), file: file, line: line)
        XCTAssertTrue(entryUnknownXML.contains("RoundTrip Login"), file: file, line: line)
        XCTAssertTrue(
            snapshot.meta.unknownXML.nodes.map(\.xml).joined().contains("RoundTripMetaValue-Expected"),
            file: file,
            line: line
        )
    }

    private func assertGroupTagFixtureShape(
        in snapshot: CompatibilitySnapshot,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let projects = try XCTUnwrap(
            snapshot.groups[XCTUnwrap(snapshot.groupID(named: "Projects"), file: file, line: line)],
            file: file,
            line: line
        )
        XCTAssertEqual(projects.tags, ["team", "shared"], file: file, line: line)
        XCTAssertTrue(projects.hasTagsElement, file: file, line: line)
        XCTAssertTrue(projects.hasNotesElement, file: file, line: line)
        XCTAssertEqual(
            projects.notes,
            "Group notes ride along as unknown XML next to the structured Tags element.",
            "Projects' <Notes> parses into the structured field next to the structured <Tags>",
            file: file,
            line: line
        )
        XCTAssertFalse(
            projects.unknownXML.nodes.contains { $0.xml.hasPrefix("<Notes>") },
            "Group <Notes> is structured now, so no opaque copy may remain",
            file: file,
            line: line
        )

        let clientWork = try XCTUnwrap(
            snapshot.groups[XCTUnwrap(snapshot.groupID(named: "Client Work"), file: file, line: line)],
            file: file,
            line: line
        )
        XCTAssertEqual(clientWork.tags, ["billable"], file: file, line: line)
        XCTAssertTrue(clientWork.hasTagsElement, file: file, line: line)

        let emptyTags = try XCTUnwrap(
            snapshot.groups[XCTUnwrap(snapshot.groupID(named: "Empty Tags Group"), file: file, line: line)],
            file: file,
            line: line
        )
        XCTAssertTrue(emptyTags.tags.isEmpty, file: file, line: line)
        XCTAssertTrue(emptyTags.hasTagsElement, file: file, line: line)

        let plain = try XCTUnwrap(
            snapshot.groups[XCTUnwrap(snapshot.groupID(named: "Plain Group"), file: file, line: line)],
            file: file,
            line: line
        )
        XCTAssertTrue(plain.tags.isEmpty, file: file, line: line)
        XCTAssertFalse(
            plain.hasTagsElement,
            "A group without the element in the source must never gain one",
            file: file,
            line: line
        )
    }

    /// The KeeOTP artifact keeps every raw KeeOTP source spelling/encoding in
    /// the written database (the in-process matrix below proves their
    /// semantics), but its external probe is a plain entry title: KeePassXC
    /// 2.7.12 skips entries whose raw KeeOTP field uses its unsupported
    /// key/query format, so probing a KeeOTP entry would fail for a reason
    /// that says nothing about KeeForge's output.
    func test_keeOTPArtifact_preservesEverySourceVariantAndUsesStandardExternalProbe() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)
        let loaded = try KDBXCompatibilitySupport.loadKeeOTPArtifactFixture(bundle: bundle)
        let scenario = KDBXCompatibilitySupport.keeOTPArtifactScenario()

        XCTAssertEqual(scenario.expectedSearchTerms, ["Compat Update Target"])
        XCTAssertEqual(
            loaded.rootGroup.entries.filter { $0.title.hasPrefix("KeeOTP ") }.count,
            KDBXCompatibilitySupport.keeOTPCases.count
        )

        try collector.run(scenario, on: loaded)

        try collector.emit()
    }

    /// The merge engine's output is written like any other save, so it has to
    /// survive the same round trip: a merged tree reaches `KDBXWriter` through
    /// a pristine draft rather than as an `EntryEdit`, and the artifact this
    /// emits is opened by real KeePassXC in the external gate.
    /// Remote recycling must retain its original-parent references after reopening.
    func test_mergeScenario_writesAMergedTreeThatReparsesAndOpensExternally() throws {
        let collector = try KDBXCompatibilitySupport.ArtifactCollector(testCase: self)
        let loaded = try KDBXCompatibilitySupport.load(.syntheticRich, bundle: bundle)
        let scenario = KDBXCompatibilitySupport.mergeRemoteDivergenceScenario()

        let result = try collector.run(scenario, on: loaded)

        assertHeaderPreserved(result, loaded: loaded, scenario: scenario)
        XCTAssertEqual(loaded.header.formatVersion, .kdbx4(minor: 0), "Fixture precondition")
        XCTAssertEqual(
            result.afterHeader.formatVersion,
            .kdbx4(minor: 1),
            "the remotely recycled items carry 4.1 restore references"
        )

        try collector.emit()
    }

    /// `Entry.attachmentHashes` only covers binaries some `<Binary>` element
    /// references, so it cannot see the pool itself being disturbed. Pin the
    /// whole-pool digest's sensitivity: every scenario compares it across the
    /// save, and a digest that ignored any of these would be decoration.
    func test_binaryPoolDigest_detectsOrphanedReorderedAndReflaggedPoolEntries() throws {
        let sessionKey = SymmetricKey(size: .bits256)
        let rootGroup = KPGroup(name: "Root")

        func digest(_ rawFields: [Data]?) throws -> String? {
            try CompatibilitySnapshot(
                rootGroup: rootGroup,
                meta: KPMeta(),
                sessionKey: sessionKey,
                binaryPool: rawFields.map { BinaryPool(rawFields: $0) }
            ).binaryPoolDigest
        }

        // Raw pool fields keep their leading 1-byte memory-protection flag.
        let alpha = Data([0x00]) + Data("alpha".utf8)
        let beta = Data([0x00]) + Data("beta".utf8)
        let alphaProtected = Data([0x01]) + Data("alpha".utf8)

        let baseline = try XCTUnwrap(try digest([alpha, beta]))
        XCTAssertEqual(baseline, try digest([alpha, beta]), "digest must be deterministic")
        XCTAssertNotEqual(baseline, try digest([beta, alpha]), "reordering the pool must change the digest")
        XCTAssertNotEqual(baseline, try digest([alpha]), "dropping an unreferenced pool entry must change the digest")
        XCTAssertNotEqual(baseline, try digest([alpha, beta, alpha]), "an extra orphan pool entry must change the digest")
        XCTAssertNotEqual(baseline, try digest([alphaProtected, beta]), "a flipped protection flag must change the digest")
        XCTAssertNotEqual(baseline, try digest([]), "an emptied pool must change the digest")
        XCTAssertNil(try digest(nil), "no pool means no digest, never a digest that compares equal to an empty pool")
    }

    // MARK: - Artifact set integrity

    func test_artifactDescriptors_coverEverySmokeFixtureAndEveryFullEditScenario() throws {
        let descriptors = KDBXCompatibilitySupport.artifactDescriptors
        let ids = descriptors.map(\.id)
        let fileNames = descriptors.map(\.scenario.artifactFileName)

        XCTAssertEqual(Set(ids).count, ids.count, "artifact ids must be unique")
        XCTAssertEqual(Set(fileNames).count, fileNames.count, "artifact file names must be unique")

        for fixture in KDBXCompatibilitySupport.smokeFixtures {
            XCTAssertTrue(
                ids.contains("\(fixture.id)-fixture-smoke-\(fixture.id)"),
                "smoke fixture \(fixture.id) has no artifact"
            )
        }

        let richID = KDBXCompatibilitySupport.Fixture.syntheticRich.id
        for scenario in KDBXCompatibilitySupport.fullEditScenarios() {
            XCTAssertTrue(
                ids.contains("\(richID)-\(scenario.id)"),
                "full-edit scenario \(scenario.id) has no artifact"
            )
        }

        for required in [
            "synthetic-no-recycle-bin-recycle-bin-creation",
            "kitchen-sink-fixture-smoke-kitchen-sink",
            "kitchen-sink-attachments-update-entry",
            "kitchen-sink-attachments-soft-delete-entry",
            "kitchen-sink-attachments-add-remove",
            "kitchen-sink-restore-rich-group",
            "kitchen-sink-group-tags-update-entry",
            "kitchen-sink-group-tags-update-group",
            "\(richID)-keeotp-source-matrix",
            "\(richID)-merge-remote-divergence",
            "aes-baseline-rekey-password-only",
            "aes-baseline-rekey-add-keyfile",
            "aes-baseline-rekey-add-generated-keyfile",
            "password-keyfile-rekey-remove-keyfile",
            "password-keyfile-rekey-keyfile-only",
            "\(richID)-custom-field-edits",
            "\(richID)-rename-custom-icon",
            "\(richID)-delete-custom-icon",
            "\(richID)-set-entry-expiry",
            "kitchen-sink-change-entry-expiry",
            "kitchen-sink-restore-foreign-recycled-entry",
            "kitchen-sink-merge-icon-renamed-after-deletion",
            "keepassxc-recycled-restore-keepassxc-recycled",
            "aes-baseline-encryption-settings-chacha20-argon2id",
            "foreign-twofish-encryption-settings-aes256-keep-kdf",
            "aes-baseline-encryption-settings-aes-kdf",
        ] {
            XCTAssertTrue(ids.contains(required), "missing artifact \(required)")
        }

        let customFields = try XCTUnwrap(descriptors.first { $0.scenario.id == "custom-field-edits" })
        XCTAssertEqual(customFields.scenario.expectedCustomFields.count, 1)
        XCTAssertEqual(customFields.scenario.expectedCustomFields.first?.current.fields.count, 5)
        XCTAssertEqual(customFields.scenario.expectedCustomFields.first?.current.absentFields.count, 2)
        XCTAssertEqual(customFields.scenario.expectedCustomFields.first?.history.count, 1)

        let expiryScenarioIDs = descriptors.filter { $0.scenario.expectedExpiries.isEmpty == false }.map(\.scenario.id)
        XCTAssertEqual(Set(expiryScenarioIDs), ["set-entry-expiry", "change-entry-expiry"])

        // The artifact set never shrinks silently: the gate's merged manifest
        // is compared against exactly this count.
        XCTAssertEqual(descriptors.count, 52)
    }

    func test_externalExpectationTables_areExhaustiveOverEveryArtifactScenario() throws {
        let scenarioIDs = Set(KDBXCompatibilitySupport.artifactDescriptors.map(\.scenario.id))

        for scenarioID in scenarioIDs {
            XCTAssertNoThrow(try KDBXCompatibilitySupport.expectedAttachments(forScenarioID: scenarioID))
            XCTAssertNoThrow(try KDBXCompatibilitySupport.expectedPasswords(forScenarioID: scenarioID))
            XCTAssertNoThrow(try KDBXCompatibilitySupport.expectedTOTPs(forScenarioID: scenarioID))
        }

        // An unknown id must fail rather than quietly return "no expectations".
        XCTAssertThrowsError(try KDBXCompatibilitySupport.expectedAttachments(forScenarioID: "not-a-scenario"))
        XCTAssertThrowsError(try KDBXCompatibilitySupport.expectedPasswords(forScenarioID: "not-a-scenario"))
        XCTAssertThrowsError(try KDBXCompatibilitySupport.expectedTOTPs(forScenarioID: "not-a-scenario"))

        let attachmentKeys = Set(KDBXCompatibilitySupport.attachmentExpectations.keys)
        let noAttachmentKeys = KDBXCompatibilitySupport.scenarioIDsWithoutAttachmentExpectations
        XCTAssertTrue(attachmentKeys.isDisjoint(with: noAttachmentKeys))
        XCTAssertEqual(attachmentKeys.union(noAttachmentKeys), scenarioIDs, "stale or missing attachment expectation ids")

        let passwordKeys = Set(KDBXCompatibilitySupport.passwordExpectations.keys)
        let noPasswordKeys = KDBXCompatibilitySupport.scenarioIDsWithoutPasswordExpectations
        XCTAssertTrue(passwordKeys.isDisjoint(with: noPasswordKeys))
        XCTAssertEqual(passwordKeys.union(noPasswordKeys), scenarioIDs, "stale or missing password expectation ids")

        let totpKeys = Set(KDBXCompatibilitySupport.totpExpectations.keys)
        let noTOTPKeys = KDBXCompatibilitySupport.scenarioIDsWithoutTOTPExpectations
        XCTAssertTrue(totpKeys.isDisjoint(with: noTOTPKeys))
        XCTAssertEqual(totpKeys.union(noTOTPKeys), scenarioIDs, "stale or missing TOTP expectation ids")

        // Every fixture that reaches the external gate contributes a password
        // check on a value it did not author itself.
        for fixture in KDBXCompatibilitySupport.smokeFixtures + [
            KDBXCompatibilitySupport.Fixture.kitchenSink,
            KDBXCompatibilitySupport.Fixture.keepassxcRecycled,
        ] {
            XCTAssertNotNil(
                KDBXCompatibilitySupport.fixtureEntryPasswords[fixture.id],
                "\(fixture.id) has no pre-existing entry password for the external gate"
            )
        }
    }

    @MainActor
    func test_keeOTPCompatibilityMatrix_preservesAndIntentionallyMutatesSources() throws {
        for testCase in KDBXCompatibilitySupport.keeOTPCases {
            for mutation in KeeOTPMutation.allCases {
                let reloaded = try editSaveReloadKeeOTP(testCase, mutation: mutation)
                let config = try XCTUnwrap(reloaded.totpConfig, "\(testCase.fieldName) \(testCase.label) \(mutation.rawValue)")
                let source = try XCTUnwrap(config.keeOTPSource)
                // Minimal sources omit default-valued parameters, so only
                // assert on parameters the original query carried.
                let hadEncoding = testCase.rawQuery.contains("Encoding=")
                let hadVendor = testCase.rawQuery.contains("vendor=")

                XCTAssertEqual(source.fieldName, testCase.fieldName)
                XCTAssertFalse(reloaded.customFields.keys.contains { $0.hasPrefix("TimeOtp-") })
                XCTAssertNil(reloaded.customFields["OTP"])
                XCTAssertNil(reloaded.customFields["Otp"])

                switch mutation {
                case .preserve:
                    XCTAssertEqual(source.rawQuery, testCase.rawQuery)
                    XCTAssertEqual(config.period, 30)
                    XCTAssertEqual(resolvedSecret(config), testCase.decodedSecret)
                case .period:
                    XCTAssertTrue(source.rawQuery.contains("step=45"))
                    if hadEncoding { XCTAssertTrue(source.rawQuery.contains("Encoding=\(testCase.encoding)")) }
                    if hadVendor { XCTAssertTrue(source.rawQuery.contains("vendor=keep%2Bme")) }
                    XCTAssertEqual(config.period, 45)
                    XCTAssertEqual(resolvedSecret(config), testCase.decodedSecret)
                case .secret:
                    XCTAssertTrue(source.rawQuery.contains("key=JBSWY3DP"))
                    if hadEncoding { XCTAssertTrue(source.rawQuery.contains("Encoding=Base32")) }
                    if hadVendor { XCTAssertTrue(source.rawQuery.contains("vendor=keep%2Bme")) }
                    XCTAssertEqual(resolvedSecret(config), Data("Hello".utf8))
                }
            }
        }
    }

    @MainActor
    func test_editorCoordinators_createUpdateRenameAndMove_surviveRealLocalSaveAndReopen() async throws {
        let fixture = KDBXTestFixture.test
        let sourceBytes = try fixture.data(in: bundle)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("editor-workflow.kdbx")
        try sourceBytes.write(to: databaseURL)
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL, autoFillEnabled: false)
        DatabaseListStore.testUpsert(reference)
        defer {
            try? FileManager.default.removeItem(at: DatabaseListStore.cacheLocation(for: reference))
            try? FileManager.default.removeItem(at: DatabaseListStore.databaseBackupDirectoryURL(for: reference))
        }
        let database = DatabaseViewModel(databaseReference: reference, storedKeyPresenceCheck: { _ in false })
        defer { database.lock() }
        await database.unlock(password: fixture.password)
        let root = try XCTUnwrap(database.rootGroup)
        let workspaceRoot = try XCTUnwrap(database.visibleRootGroup)
        let group = try XCTUnwrap(workspaceRoot.groups.first)
        let existing = try XCTUnwrap(root.allEntries.first)
        let sessionKey = try XCTUnwrap(database.sessionKey)
        let originalPassword = try existing.password.decrypt(using: sessionKey)
        var completions: [EntryEditCompletion] = []

        let createForm = EntryEditViewModel(createIn: group.id)
        createForm.title = "Coordinator-created entry"
        createForm.password = "created-protected-password"
        createForm.pendingTagText = "coordinator-tag"
        createForm.customFields = [.init(key: "Zulu", value: "z"), .init(key: "Alpha", value: "a")]
        let createEditor = DatabaseEditorCoordinator(entry: createForm, database: database)
        createEditor.activate()
        await createEditor.save { completions.append($0) }
        createEditor.deactivate()
        XCTAssertNil(createEditor.errorMessage)

        let updateForm = EntryEditViewModel(editing: existing, sessionKey: sessionKey)
        updateForm.title = "Coordinator-updated entry"
        updateForm.password = "updated-protected-password"
        let updateEditor = DatabaseEditorCoordinator(entry: updateForm, database: database)
        updateEditor.activate()
        await updateEditor.save { completions.append($0) }
        updateEditor.deactivate()
        XCTAssertNil(updateEditor.errorMessage)

        let groupForm = GroupEditViewModel(editing: group, isHiddenFromAutoFill: false)
        groupForm.configureParent(in: database)
        let destination = try XCTUnwrap(workspaceRoot.groups.first { $0.id != group.id && $0.id != root.recycleBinUUID })
        groupForm.parentGroupID = destination.id
        groupForm.name = "Coordinator-renamed group"
        let groupEditor = DatabaseEditorCoordinator(group: groupForm, database: database)
        groupEditor.activate()
        await groupEditor.save { completions.append($0) }
        groupEditor.deactivate()
        XCTAssertNil(groupEditor.errorMessage)
        let createdID = try XCTUnwrap(database.rootGroup?.allEntries.first { $0.title == createForm.title }?.id)
        XCTAssertEqual(completions, [.created(createdID), .saved, .saved])
        XCTAssertFalse(database.isDirty)
        XCTAssertFalse(database.hasUnsavedEditor)
        database.lock()

        let writtenData = try Data(contentsOf: databaseURL)
        let reopenedKey = SymmetricKey(size: .bits256)
        let reopened = try KDBXParser.parseWithMeta(
            data: writtenData, password: fixture.password, sessionKey: reopenedKey
        )
        let created = try XCTUnwrap(reopened.rootGroup.allEntries.first { $0.title == createForm.title })
        XCTAssertEqual(created.id, createdID)
        let updated = try XCTUnwrap(reopened.rootGroup.allEntries.first { $0.id == existing.id })
        let reopenedWorkspace = try XCTUnwrap(reopened.rootGroup.groups.first { $0.id == workspaceRoot.id })
        let movedParent = try XCTUnwrap(reopenedWorkspace.groups.first { $0.id == destination.id })
        let renamed = try XCTUnwrap(movedParent.groups.first { $0.id == group.id })
        XCTAssertFalse(reopenedWorkspace.groups.contains { $0.id == group.id })
        XCTAssertEqual(reopened.rootGroup.allEntries.count, root.allEntries.count + 1)
        XCTAssertTrue(renamed.entries.contains { $0.id == created.id })
        XCTAssertEqual(created.tags, ["coordinator-tag"])
        XCTAssertEqual(created.customFieldOrder, ["Zulu", "Alpha"])
        XCTAssertEqual(try created.password.decrypt(using: reopenedKey), "created-protected-password")
        XCTAssertEqual(updated.title, updateForm.title)
        XCTAssertEqual(try updated.password.decrypt(using: reopenedKey), "updated-protected-password")
        XCTAssertTrue(updated.history.contains { (try? $0.password.decrypt(using: reopenedKey)) == originalPassword })
        XCTAssertEqual(renamed.name, groupForm.name)
        XCTAssertEqual(try fixture.data(in: bundle), sourceBytes, "The bundled fixture must remain untouched")
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), writtenData)
    }

    @MainActor
    func test_editorCreateRetryAfterWriteFailure_savesOneUpdatedEntryWithProtectedFields() async throws {
        let fixture = KDBXTestFixture.test
        let sourceBytes = try fixture.data(in: bundle)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("editor-create-retry.kdbx")
        try sourceBytes.write(to: databaseURL)
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL, autoFillEnabled: false)
        DatabaseListStore.testUpsert(reference)
        defer {
            try? FileManager.default.removeItem(at: DatabaseListStore.cacheLocation(for: reference))
            try? FileManager.default.removeItem(at: DatabaseListStore.databaseBackupDirectoryURL(for: reference))
        }
        let attempts = EditorSaveAttempts()
        let database = DatabaseViewModel(
            databaseReference: reference,
            localSaveOperation: { draft, reference, key, hash, reconciledHash, newKey, settings in
                if await attempts.shouldFail() { throw DatabaseSaveError.networkUnavailable }
                return try await LocalDatabaseSaver.save(
                    draft: draft, reference: reference, compositeKey: key, openTimeSHA512: hash,
                    reconciledRemoteSHA512: reconciledHash, kdfPolicy: .mainApp,
                    newCompositeKey: newKey, encryptionSettings: settings
                )
            },
            storedKeyPresenceCheck: { _ in false }
        )
        defer { database.lock() }
        await database.unlock(password: fixture.password)
        let root = try XCTUnwrap(database.rootGroup)
        let group = try XCTUnwrap(root.groups.first)
        let form = EntryEditViewModel(createIn: root.id)
        form.title = "Creation before failed write"
        form.customFields = [.init(key: "Alpha", value: "a"), .init(key: "Zulu", value: "z")]
        form.password = "first-protected-password"
        form.addAttachment(named: "removed.txt", data: Data("remove before retry".utf8))
        let editor = DatabaseEditorCoordinator(entry: form, database: database)
        editor.activate()
        var completions: [EntryEditCompletion] = []

        await editor.save { completions.append($0) }
        let createdID = try XCTUnwrap(database.currentRootGroup?.allEntries.first { $0.title == form.title }?.id)
        XCTAssertTrue(completions.isEmpty)
        XCTAssertNotNil(editor.errorMessage)
        XCTAssertEqual(try Data(contentsOf: databaseURL), sourceBytes)

        form.title = "Creation after edited retry"
        form.moveCustomField(id: form.customFields[1].id, offset: -1)
        form.password = "retry-protected-password"
        form.username = "retry-user"
        form.pendingTagText = "retry-tag"
        form.removeAttachment(id: try XCTUnwrap(form.attachments.first?.id))
        form.setCreateDestination(to: group.id, inheritedTags: [])
        database.lockRequest(manuallyTriggered: true)
        let lockRequest = try XCTUnwrap(editor.pendingLockRequest)
        await editor.save(resuming: lockRequest) { completions.append($0) }
        editor.deactivate()
        XCTAssertEqual(completions, [.saved])
        XCTAssertNil(editor.errorMessage)
        XCTAssertFalse(database.isDirty)
        XCTAssertEqual(database.state, .locked)
        database.lock()

        let writtenData = try Data(contentsOf: databaseURL)
        let reopenedKey = SymmetricKey(size: .bits256)
        let reopened = try KDBXParser.parseWithMeta(
            data: writtenData, password: fixture.password, sessionKey: reopenedKey
        )
        let created = try XCTUnwrap(reopened.rootGroup.allEntries.first { $0.id == createdID })
        XCTAssertEqual(reopened.rootGroup.allEntries.count, root.allEntries.count + 1)
        XCTAssertTrue(try XCTUnwrap(reopened.rootGroup.groups.first { $0.id == group.id }).entries.contains { $0.id == createdID })
        XCTAssertEqual(created.title, form.title)
        XCTAssertEqual(created.username, "retry-user")
        XCTAssertEqual(created.customFieldOrder, ["Zulu", "Alpha"])
        XCTAssertEqual(created.tags, ["retry-tag"])
        XCTAssertEqual(try created.password.decrypt(using: reopenedKey), "retry-protected-password")
        XCTAssertTrue(created.attachments.isEmpty)
        XCTAssertTrue(created.history.contains {
            (try? $0.password.decrypt(using: reopenedKey)) == "first-protected-password"
        })
        XCTAssertEqual(try fixture.data(in: bundle), sourceBytes)
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), writtenData)
    }

    private actor EditorSaveAttempts {
        private var count = 0

        func shouldFail() -> Bool {
            count += 1
            return count == 1
        }
    }

    @MainActor
    func test_keeOTPRemovalAndMalformedReplacementRemainSafe() throws {
        let testCase = try XCTUnwrap(KDBXCompatibilitySupport.keeOTPCases.first { $0.fieldName == "OTP" && $0.encoding == "Base64" })
        let entry = try makeKeeOTPEntry(testCase)
        let root = KPGroup(name: "Root", entries: [entry])
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        viewModel.totpSecret = "not base32!"

        var updated = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        var reloaded = try writeAndReload(updated)
        XCTAssertEqual(reloaded.totpConfig?.keeOTPSource?.rawQuery, testCase.rawQuery)
        XCTAssertEqual(reloaded.totpConfig?.period, 30)
        XCTAssertEqual(reloaded.totpConfig.flatMap(resolvedSecret), testCase.decodedSecret)

        let removalViewModel = EntryEditViewModel(editing: reloaded, sessionKey: entrySessionKey)
        removalViewModel.totpSecret = ""
        updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [reloaded]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: reloaded.id, draft: removalViewModel.entryDraftPayload))
        reloaded = try writeAndReload(updated)
        XCTAssertNil(reloaded.totpConfig)
        XCTAssertNil(reloaded.otpURL)
        XCTAssertFalse(reloaded.customFields.keys.contains { $0.hasPrefix("TimeOtp-") || $0 == "OTP" || $0 == "Otp" })
    }

    @MainActor
    func test_keePassTOTPSecretInAnotherEncoding_keepsItsFieldUntilTheSecretChanges() throws {
        let xml = "<KeePassFile><Root><Group><Name>Root</Name><Entry>"
            + "<String><Key>Title</Key><Value>KeePass Hex</Value></String>"
            + "<String><Key>TimeOtp-Secret-Hex</Key><Value>3132333435363738393031323334353637383930</Value></String>"
            + "</Entry></Group></Root></KeePassFile>"
        let parsed = try ModelXML.parse(
            Data(xml.utf8), innerStream: .unprotected, key: Data(), sessionKey: entrySessionKey
        )
        let entry = try XCTUnwrap(parsed.rootGroup.allEntries.first)
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        viewModel.notes = "Edited"

        var updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        var reloaded = try writeAndReload(updated)
        var config = try XCTUnwrap(reloaded.totpConfig)
        XCTAssertEqual(config.keePassSecretField, .hex)
        XCTAssertEqual(try config.secret.decrypt(using: entrySessionKey), "3132333435363738393031323334353637383930")
        XCTAssertEqual(resolvedSecret(config), Data("12345678901234567890".utf8))
        XCTAssertFalse(reloaded.customFields.keys.contains { $0.hasPrefix("TimeOtp-") })

        // A new secret is typed as Base32 and replaces the hexadecimal field.
        let secretEdit = EntryEditViewModel(editing: reloaded, sessionKey: entrySessionKey)
        secretEdit.totpSecret = "JBSWY3DPEHPK3PXP"
        updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [reloaded]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: reloaded.id, draft: secretEdit.entryDraftPayload))
        reloaded = try writeAndReload(updated)
        config = try XCTUnwrap(reloaded.totpConfig)
        XCTAssertEqual(config.keePassSecretField, .base32)
        XCTAssertEqual(resolvedSecret(config), Base32.decode("JBSWY3DPEHPK3PXP"))
        XCTAssertFalse(reloaded.customFields.keys.contains { $0.hasPrefix("TimeOtp-") })
    }

    @MainActor
    func test_freshOTPAuthURIEnrollment_storesProtectedVerbatimURIAndLaterEditsDropIt() throws {
        let raw = "otpauth://totp/Compat:enroll@example.com?secret=JBSWY3DPEHPK3PXP&issuer=Compat&period=45&digits=8&algorithm=SHA256"
        let entry = KPEntry(
            title: "Enrollment Target",
            password: try EncryptedValue.encrypt("password", using: entrySessionKey)
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        viewModel.applyOTPAuthURI(try OTPAuthURI(string: raw))

        var updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        var reloaded = try writeAndReload(updated)
        var config = try XCTUnwrap(reloaded.totpConfig)
        XCTAssertEqual(reloaded.otpURL, raw, "Enrollment must store the URI verbatim, KeePassXC-style")
        XCTAssertTrue(reloaded.protectedStringKeys.contains("otp"))
        XCTAssertEqual(config.period, 45)
        XCTAssertEqual(config.digits, 8)
        XCTAssertEqual(config.algorithm, .sha256)
        XCTAssertEqual(resolvedSecret(config), Base32.decode("JBSWY3DPEHPK3PXP"))
        XCTAssertFalse(reloaded.customFields.keys.contains { $0.hasPrefix("TimeOtp-") })

        // A later field edit makes the stored URI stale: it must be dropped,
        // falling back to TimeOtp-* authoring, never rewritten.
        let editViewModel = EntryEditViewModel(editing: reloaded, sessionKey: entrySessionKey)
        editViewModel.totpPeriod = 60
        updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [reloaded]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: reloaded.id, draft: editViewModel.entryDraftPayload))
        reloaded = try writeAndReload(updated)
        config = try XCTUnwrap(reloaded.totpConfig)
        XCTAssertNil(reloaded.otpURL)
        XCTAssertEqual(config.period, 60)
        XCTAssertEqual(resolvedSecret(config), Base32.decode("JBSWY3DPEHPK3PXP"))
    }

    @MainActor
    func test_anEntryCreatedFromATemplate_reloadsAsOrdinaryProtectedCustomFields() throws {
        let form = EntryEditViewModel(createIn: UUID(), offersTemplates: true)
        form.title = "Example Card"
        form.applyTemplate(.creditCard)
        for (key, value) in ["CardNumber": "4111 1111 1111 1111", "Expiry": "12/2030", "CVV": "123"] {
            let index = try XCTUnwrap(form.customFields.firstIndex { $0.key == key })
            form.customFields[index].value = value
        }
        let root = KPGroup(name: "Root")
        let draft = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.createEntry(parentGroupID: root.id, draft: form.entryDraftPayload))

        let reloaded = try writeAndReload(draft)

        XCTAssertEqual(reloaded.customFields, ["CardNumber": "4111 1111 1111 1111", "Expiry": "12/2030", "CVV": "123"])
        XCTAssertEqual(reloaded.customFieldOrder, ["CardNumber", "Expiry", "CVV"])
        XCTAssertEqual(reloaded.protectedStringKeys.intersection(reloaded.customFields.keys), ["CardNumber", "CVV"])
        XCTAssertTrue(reloaded.unknownXML.nodes.isEmpty, "A template leaves no marker in the entry")
        let reopened = EntryEditViewModel(editing: reloaded, sessionKey: entrySessionKey)
        XCTAssertEqual(reopened.customFields.map(\.key), ["CardNumber", "Expiry", "CVV"])
        XCTAssertEqual(reopened.customFields.filter(\.isProtected).map(\.key), ["CardNumber", "CVV"])
        XCTAssertTrue(reopened.showsLoginFields)
    }

    @MainActor
    func test_customFieldProtectionCanBeCreatedChangedAndRemovedThroughSaveAndReopen() throws {
        let form = EntryEditViewModel(createIn: UUID())
        form.title = "Protected Fields"
        form.customFields = [.init(key: "PIN", value: "1234", isProtected: true),
                             .init(key: "Region", value: "EU")]
        let root = KPGroup(name: "Root")
        var draft = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.createEntry(parentGroupID: root.id, draft: form.entryDraftPayload))
        var reloaded = try writeAndReload(draft)
        XCTAssertEqual(reloaded.customFields, ["PIN": "1234", "Region": "EU"])
        XCTAssertEqual(reloaded.protectedStringKeys.intersection(reloaded.customFields.keys), ["PIN"])
        for protection in [false, true] {
            let editor = EntryEditViewModel(editing: reloaded, sessionKey: entrySessionKey)
            let index = try XCTUnwrap(editor.customFields.firstIndex { $0.key == "PIN" })
            editor.customFields[index].isProtected = protection
            draft = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [reloaded]),
                                      meta: KPMeta(), sessionKey: entrySessionKey)
                .apply(.updateEntry(entryID: reloaded.id, draft: editor.entryDraftPayload))
            reloaded = try writeAndReload(draft)
            XCTAssertEqual(reloaded.protectedStringKeys.contains("PIN"), protection)
            XCTAssertEqual(reloaded.customFields["PIN"], "1234")
            XCTAssertEqual(reloaded.history.first?.protectedStringKeys.contains("PIN"), !protection)
            XCTAssertEqual(reloaded.history.first?.customFields["PIN"], "1234")
        }
    }

    @MainActor
    func test_customFieldEditsInTheEditor_surviveWriteAndReloadWithProtectionIntact() throws {
        let entry = KPEntry(
            title: "Custom Fields",
            password: try EncryptedValue.encrypt("password", using: entrySessionKey),
            customFields: ["PIN": "1234", "Environment": "Staging", "Obsolete": "old"],
            customFieldOrder: ["PIN", "Obsolete", "Environment"],
            protectedStringKeys: ["PIN"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        let pinIndex = try XCTUnwrap(viewModel.customFields.firstIndex { $0.key == "PIN" })
        viewModel.customFields[pinIndex].key = "Card PIN"
        let environmentIndex = try XCTUnwrap(viewModel.customFields.firstIndex { $0.key == "Environment" })
        viewModel.customFields[environmentIndex].value = "Production"
        let obsolete = try XCTUnwrap(viewModel.customFields.first { $0.key == "Obsolete" })
        viewModel.removeCustomField(id: obsolete.id)
        viewModel.addCustomField()
        viewModel.customFields[viewModel.customFields.count - 1].key = "Account Number"
        viewModel.customFields[viewModel.customFields.count - 1].value = "42"
        viewModel.moveCustomField(id: viewModel.customFields[0].id, to: viewModel.customFields[1].id)
        XCTAssertTrue(viewModel.canSave)

        let updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        let reloaded = try writeAndReload(updated)

        XCTAssertEqual(
            reloaded.customFields,
            ["Card PIN": "1234", "Environment": "Production", "Account Number": "42"]
        )
        XCTAssertEqual(
            reloaded.protectedStringKeys.intersection(reloaded.customFields.keys),
            ["Card PIN"],
            "A renamed protected field stays protected; added fields are plain"
        )
        XCTAssertEqual(reloaded.history.first?.customFields["PIN"], "1234")
        XCTAssertEqual(reloaded.customFieldOrder, ["Environment", "Card PIN", "Account Number"])
        XCTAssertEqual(reloaded.history.first?.customFieldOrder, ["PIN", "Obsolete", "Environment"])
        XCTAssertEqual(EntryEditViewModel(editing: reloaded, sessionKey: entrySessionKey).customFields.map(\.key),
                       ["Environment", "Card PIN", "Account Number"])
        let restored = try updated.apply(.restoreEntryVersion(entryID: entry.id, historyIndex: 0))
        XCTAssertEqual(try writeAndReload(restored).customFieldOrder, ["PIN", "Obsolete", "Environment"])
    }

    /// The issue's stated use case (#107): a second website for one entry.
    /// KeePass2Android stores those as `KP2A_URL_*` custom fields, which
    /// KeeForge already reads for AutoFill matching, so authoring one in the
    /// editor has to reach `additionalURLs` after a write and reload.
    @MainActor
    func test_customFieldAddedForASecondWebsiteBecomesAnAdditionalURL() throws {
        let entry = KPEntry(
            title: "Two Sites",
            password: try EncryptedValue.encrypt("password", using: entrySessionKey),
            url: "https://first.example"
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        viewModel.addCustomField()
        viewModel.customFields[0].key = "KP2A_URL_1"
        viewModel.customFields[0].value = "https://second.example"

        let updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        let reloaded = try writeAndReload(updated)

        XCTAssertEqual(reloaded.additionalURLs, ["https://second.example"])
        XCTAssertEqual(reloaded.url, "https://first.example")
    }

    /// The editor's own URL rows (#209) are written the way KeePass2Android
    /// writes further URLs: plain `KP2A_URL_<n>` string fields, which is also
    /// what KeePassXC's browser integration reads.
    @MainActor
    func test_urlsAddedInTheEditor_surviveWriteAndReloadAsPlainKP2AURLFields() throws {
        let entry = KPEntry(
            title: "Three Sites",
            password: try EncryptedValue.encrypt("password", using: entrySessionKey),
            url: "https://first.example",
            customFields: ["KP2A_URL_1": "https://second.example", "Region": "EU"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        viewModel.addAdditionalURL()
        viewModel.additionalURLs[1].value = "https://third.example"
        XCTAssertTrue(viewModel.canSave)

        let updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        let reloaded = try writeAndReload(updated)

        XCTAssertEqual(reloaded.url, "https://first.example")
        XCTAssertEqual(reloaded.additionalURLs, ["https://second.example", "https://third.example"])
        XCTAssertEqual(
            reloaded.customFields,
            ["KP2A_URL_1": "https://second.example", "KP2A_URL_2": "https://third.example", "Region": "EU"]
        )
        XCTAssertTrue(reloaded.protectedStringKeys.isDisjoint(with: reloaded.customFields.keys))
        XCTAssertEqual(reloaded.history.first?.additionalURLs, ["https://second.example"])
    }

    @MainActor
    func test_reusingARenamedProtectedFieldsNameDoesNotProtectTheNewField() throws {
        let entry = KPEntry(
            title: "Audit",
            password: try EncryptedValue.encrypt("password", using: entrySessionKey),
            customFields: ["PIN": "1234"],
            protectedStringKeys: ["PIN"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        viewModel.customFields[0].key = "Card PIN"
        viewModel.addCustomField()
        viewModel.customFields[1].key = "PIN"
        viewModel.customFields[1].value = "not a secret"

        let updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        let reloaded = try writeAndReload(updated)

        XCTAssertEqual(reloaded.customFields, ["Card PIN": "1234", "PIN": "not a secret"])
        XCTAssertEqual(
            reloaded.protectedStringKeys.intersection(reloaded.customFields.keys),
            ["Card PIN"],
            "Protection follows field identity, not a reused name"
        )
    }

    /// `OTP` is one of the names the parser reads as KeeOTP storage, but only
    /// for a `key=` value; an entry that already uses it for something else
    /// must keep it through an edit.
    @MainActor
    func test_anExistingNonKeeOTPOTPField_survivesAnEditInTheEditor() throws {
        let entry = KPEntry(
            title: "Backup Codes",
            password: try EncryptedValue.encrypt("password", using: entrySessionKey),
            customFields: ["OTP": "1111 2222"]
        )
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        viewModel.customFields[0].value = "3333 4444"
        XCTAssertTrue(viewModel.canSave)

        let updated = try DatabaseDraft(rootGroup: KPGroup(name: "Root", entries: [entry]), meta: KPMeta(), sessionKey: entrySessionKey)
            .apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        let reloaded = try writeAndReload(updated)

        XCTAssertEqual(reloaded.displayCustomFields, ["OTP": "3333 4444"])
        XCTAssertNil(reloaded.totpConfig)
    }

    func test_passkeyPrivateKey_divertedOnParse_andPreservedThroughEditSaveReload() throws {
        let loaded = try KDBXCompatibilitySupport.load(.syntheticRich, bundle: bundle, sessionKey: entrySessionKey)
        let entry = try XCTUnwrap(firstEntry(titled: "Compat Update Target", in: loaded.rootGroup))

        // Parse diverts the PEM out of customFields into the sealed value.
        XCTAssertNil(entry.customFields[PasskeyCredential.privateKeyPEMKey])
        XCTAssertEqual(
            try XCTUnwrap(entry.passkeyPrivateKey).decrypt(using: entrySessionKey),
            "private-key-pem"
        )
        XCTAssertTrue(entry.protectedStringKeys.contains(PasskeyCredential.privateKeyPEMKey))
        XCTAssertNotNil(entry.passkeyCredential)

        // An unrelated edit must carry the sealed key through draft, write,
        // and reparse — including into the history snapshot the edit creates.
        let payload = EntryDraftPayload(
            title: entry.title,
            username: entry.username,
            password: try entry.password.decrypt(using: entrySessionKey),
            url: entry.url,
            notes: "Edited for passkey preservation",
            customFields: entry.customFields,
            tags: entry.tags,
            totpConfig: (entry.totpConfig).map {
                EntryDraftPayload.TOTPConfiguration(
                    secret: (try? $0.secret.decrypt(using: entrySessionKey)) ?? "",
                    period: $0.period,
                    digits: $0.digits,
                    algorithm: $0.algorithm
                )
            }
        )
        let updatedDraft = try DatabaseDraft(
            rootGroup: loaded.rootGroup,
            meta: loaded.meta,
            sessionKey: entrySessionKey
        ).apply(.updateEntry(entryID: entry.id, draft: payload))

        let written = try KDBXWriter.write(
            rootGroup: updatedDraft.rootGroup,
            meta: updatedDraft.meta,
            compositeKey: loaded.compositeKey,
            header: loaded.header,
            sessionKey: updatedDraft.writerSessionKey
        )
        let reparsed = try KDBXParser.parseWithMeta(
            data: written,
            compositeKey: loaded.compositeKey,
            sessionKey: entrySessionKey
        )
        let reloaded = try XCTUnwrap(firstEntry(titled: "Compat Update Target", in: reparsed.rootGroup))

        XCTAssertEqual(reloaded.notes, "Edited for passkey preservation")
        XCTAssertNil(reloaded.customFields[PasskeyCredential.privateKeyPEMKey])
        XCTAssertEqual(
            try XCTUnwrap(reloaded.passkeyPrivateKey).decrypt(using: entrySessionKey),
            "private-key-pem"
        )
        XCTAssertTrue(reloaded.protectedStringKeys.contains(PasskeyCredential.privateKeyPEMKey))

        // History entries flow through the same EntryBuilder, so the pre-edit
        // snapshot must carry the diverted key too.
        let historySnapshot = try XCTUnwrap(reloaded.history.first)
        XCTAssertNil(historySnapshot.customFields[PasskeyCredential.privateKeyPEMKey])
        XCTAssertEqual(
            try XCTUnwrap(historySnapshot.passkeyPrivateKey).decrypt(using: entrySessionKey),
            "private-key-pem"
        )
    }

    func test_passkeyEntry_serializeParseSerialize_isByteIdenticalAndReprotected() throws {
        let pem = "-----BEGIN PRIVATE KEY-----\nCOMPAT-BYTE-IDENTITY\n-----END PRIVATE KEY-----"
        let innerStreamKey = Data("KeeForge Passkey Inner Stream Key".utf8)
        let entry = KPEntry(
            title: "Passkey Byte Identity",
            username: "alice",
            password: try EncryptedValue.encrypt("password", using: entrySessionKey),
            customFields: [
                "AAA Leading": "before-pem",
                PasskeyCredential.credentialIDKey: "dGVzdC1jcmVkZW50aWFsLWlk",
                PasskeyCredential.relyingPartyKey: "example.com",
                PasskeyCredential.usernameKey: "alice@example.com",
                PasskeyCredential.userHandleKey: "dXNlci1oYW5kbGU",
                "ZZZ Trailing": "after-pem",
            ],
            passkeyPrivateKey: try EncryptedValue.encrypt(pem, using: entrySessionKey),
            protectedStringKeys: [PasskeyCredential.privateKeyPEMKey]
        )
        let rootGroup = KPGroup(name: "Root", entries: [entry])
        let meta = KPMeta()

        let firstSerializer = ModelXML.Serializer(
            rootGroup: rootGroup,
            meta: meta,
            innerStreamKey: innerStreamKey,
            sessionKey: entrySessionKey
        )
        let firstXML = try firstSerializer.serialize()
        let firstXMLString = String(decoding: firstXML, as: UTF8.self)

        // The diverted key is re-emitted under its original field name as a
        // Protected value; the plaintext PEM never appears in the XML.
        XCTAssertTrue(
            firstXMLString.contains("<Key>\(PasskeyCredential.privateKeyPEMKey)</Key><Value Protected=\"True\">")
        )
        XCTAssertFalse(firstXMLString.contains("COMPAT-BYTE-IDENTITY"))

        let reparsed = try ModelXML.parse(firstXML, innerStream: .chaCha20, key: innerStreamKey, sessionKey: entrySessionKey)
        let reparsedEntry = try XCTUnwrap(firstEntry(titled: "Passkey Byte Identity", in: reparsed.rootGroup))

        XCTAssertNil(reparsedEntry.customFields[PasskeyCredential.privateKeyPEMKey])
        XCTAssertEqual(
            try XCTUnwrap(reparsedEntry.passkeyPrivateKey).decrypt(using: entrySessionKey),
            pem
        )
        XCTAssertEqual(reparsedEntry.customFields["AAA Leading"], "before-pem")
        XCTAssertEqual(reparsedEntry.customFields["ZZZ Trailing"], "after-pem")

        let secondSerializer = ModelXML.Serializer(
            rootGroup: reparsed.rootGroup,
            meta: reparsed.meta,
            innerStreamKey: innerStreamKey,
            sessionKey: entrySessionKey
        )
        let secondXML = try secondSerializer.serialize()

        XCTAssertEqual(firstXML, secondXML, "Passkey round-trip must be byte-identical")
    }

    @MainActor
    func test_autoFillSave_finishesAfterCancellation_preservesCommittedPasskeyWithoutCompletingReplacement() async throws {
        let fixture = KDBXTestFixture.test
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let databaseURL = directory.appendingPathComponent("autofill-cancellation.kdbx")
        let sourceBytes = try fixture.data(in: bundle)
        try sourceBytes.write(to: databaseURL)
        let reference = try TestDatabaseSupport.makeReference(for: databaseURL)
        DatabaseListStore.testUpsert(reference)
        let previousActiveDatabaseID = DatabaseListStore.activeAutoFillDatabaseID
        defer {
            DatabaseListStore.activeAutoFillDatabaseID = previousActiveDatabaseID
            try? FileManager.default.removeItem(at: DatabaseListStore.cacheLocation(for: reference))
            try? FileManager.default.removeItem(at: DatabaseListStore.databaseBackupDirectoryURL(for: reference))
            if let snapshot = try? PendingLocalSaveStore.recovery(for: reference.id) { _ = try? PendingLocalSaveStore.discard(snapshot) }
        }
        // The Mac extension cannot open the bookmarked file: it reads the
        // shared copy and saves there, leaving the file to the app (#182).
        try DatabaseListStore.cacheDatabaseCopy(sourceBytes, for: reference)
        #if os(macOS)
        let committedURL = DatabaseListStore.cacheLocation(for: reference)
        #else
        let committedURL = databaseURL
        #endif
        let sessionKey = SymmetricKey(size: .bits256)
        let parsed = try fixture.parse(in: bundle, sessionKey: sessionKey)
        let presenter = CredentialProviderPresentingSpy()
        let coordinator = CredentialProviderCoordinator(presenter: presenter)
        coordinator.activeDatabaseReference = reference
        coordinator.parsedRootGroup = parsed.rootGroup
        coordinator.parsedMeta = parsed.meta
        coordinator.parsedEntries = parsed.rootGroup.allEntries
        coordinator.sessionKey = sessionKey
        coordinator.compositeKey = parsed.compositeKey
        coordinator.openTimeSHA512 = FileDigest.sha512(sourceBytes)
        let gate = AutoFillSaveCompletionGate()
        let saveCommitted = expectation(description: "passkey bytes committed")
        var environment = AutoFillSaveCoordinator.Environment.live
        let saveDraft = environment.saveDraft
        environment.saveDraft = { draft, reference, key, hash in
            let result = try await saveDraft(draft, reference, key, hash)
            await gate.wait(committed: saveCommitted)
            return result
        }
        environment.populateCredentialStore = { _, _ in }
        coordinator.saveEnvironment = environment
        let identity = ASPasskeyCredentialIdentity(
            relyingPartyIdentifier: "example.com",
            userName: "alice",
            credentialID: Data(),
            userHandle: Data("alice-handle".utf8),
            recordIdentifier: nil
        )
        coordinator.pendingPasskeyRegistrationRequest = ASPasskeyCredentialRequest(
            credentialIdentity: identity,
            clientDataHash: Data(repeating: 7, count: 32),
            userVerificationPreference: .preferred,
            supportedAlgorithms: [.ES256]
        )
        XCTAssertTrue(coordinator.handlePendingPasskeyRegistrationIfNeeded())
        let creator = try XCTUnwrap(presenter.passkeyCreator)
        let saveTask = Task { await creator.onSave("Committed AutoFill Passkey") }
        await fulfillment(of: [saveCommitted], timeout: 10)
        let bytesBeforeCancellation = try? Data(contentsOf: committedURL)

        coordinator.cancelRequest(code: .userCanceled)
        presenter.isPresentationActive = false
        coordinator.prepareCredentialList(for: [])
        let replacementRoot = KPGroup(name: "Replacement")
        coordinator.parsedRootGroup = replacementRoot
        await gate.resume()
        let outcome = await saveTask.value

        guard case .completed = outcome else {
            return XCTFail("An obsolete save must not present an alert, got \(outcome)")
        }
        XCTAssertEqual(coordinator.parsedRootGroup?.id, replacementRoot.id)
        XCTAssertNil(coordinator.openTimeSHA512)
        XCTAssertNil(presenter.completedRegistration)
        XCTAssertEqual(presenter.cancelledErrorCodes, [.userCanceled])
        let committedBytes = try XCTUnwrap(bytesBeforeCancellation)
        XCTAssertNotEqual(committedBytes, sourceBytes)
        XCTAssertEqual(try Data(contentsOf: committedURL), committedBytes)
        XCTAssertEqual(try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)), committedBytes)
        #if os(macOS)
        XCTAssertEqual(try Data(contentsOf: databaseURL), sourceBytes)
        XCTAssertEqual(
            try PendingLocalSaveStore.saves(for: reference.id).map { try Data(contentsOf: $0.fileURL) },
            [committedBytes]
        )
        #else
        XCTAssertFalse(PendingLocalSaveStore.hasSaves(for: reference.id))
        #endif
        let reopenedKey = SymmetricKey(size: .bits256)
        let reopened = try KDBXParser.parseWithMetaAndHeader(
            data: committedBytes,
            password: fixture.password,
            sessionKey: reopenedKey
        )
        let saved = try XCTUnwrap(reopened.rootGroup.allEntries.first { $0.title == "Committed AutoFill Passkey" })
        let passkey = try XCTUnwrap(saved.passkeyCredential)
        XCTAssertEqual(passkey.relyingParty, "example.com")
        XCTAssertNotNil(try PasskeyCrypto.privateKey(fromPEM: passkey.privateKeyPEM(using: reopenedKey)))
        XCTAssertEqual(reopened.rootGroup.allEntries.count, parsed.rootGroup.allEntries.count + 1)
        XCTAssertEqual(reopened.header.cipherID, parsed.header.cipherID)
        XCTAssertEqual(try fixture.data(in: bundle), sourceBytes)
        coordinator.cancelRequest(code: .userCanceled)
    }

    private actor AutoFillSaveCompletionGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var isResumed = false

        func wait(committed: XCTestExpectation) async {
            guard !isResumed else { return }
            await withCheckedContinuation { continuation in
                self.continuation = continuation
                committed.fulfill()
            }
        }

        func resume() {
            isResumed = true
            continuation?.resume()
            continuation = nil
        }
    }

    func test_passkeyEntryCreation_protectsPasskeyFieldsThroughWriteAndReparse() throws {
        let loaded = try KDBXCompatibilitySupport.load(.syntheticRich, bundle: bundle, sessionKey: entrySessionKey)
        let pem = "-----BEGIN PRIVATE KEY-----\nCREATED-PASSKEY-PEM\n-----END PRIVATE KEY-----"
        let protectedKeys: Set<String> = [
            PasskeyCredential.credentialIDKey,
            PasskeyCredential.privateKeyPEMKey,
            PasskeyCredential.userHandleKey,
        ]
        let payload = EntryDraftPayload(
            title: "Created Passkey Entry",
            username: "alice@example.com",
            password: "created-passkey-password",
            url: "https://example.com",
            customFields: [
                PasskeyCredential.credentialIDKey: "3q2-7wEj",
                PasskeyCredential.privateKeyPEMKey: pem,
                PasskeyCredential.relyingPartyKey: "example.com",
                PasskeyCredential.usernameKey: "alice@example.com",
                PasskeyCredential.userHandleKey: "AAEC-_z9",
            ],
            protectedCustomFieldKeys: protectedKeys
        )

        let updatedDraft = try DatabaseDraft(
            rootGroup: loaded.rootGroup,
            meta: loaded.meta,
            sessionKey: entrySessionKey
        ).apply(.createEntry(
            parentGroupID: TestDatabaseSupport.visibleRootGroupID(in: loaded.rootGroup),
            draft: payload
        ))

        let written = try KDBXWriter.write(
            rootGroup: updatedDraft.rootGroup,
            meta: updatedDraft.meta,
            compositeKey: loaded.compositeKey,
            header: loaded.header,
            sessionKey: updatedDraft.writerSessionKey
        )
        let reparsed = try KDBXParser.parseWithMeta(
            data: written,
            compositeKey: loaded.compositeKey,
            sessionKey: entrySessionKey
        )
        let reloaded = try XCTUnwrap(firstEntry(titled: "Created Passkey Entry", in: reparsed.rootGroup))

        XCTAssertEqual(reloaded.protectedStringKeys.intersection(PasskeyCredential.allFieldKeys), protectedKeys)
        XCTAssertNil(reloaded.customFields[PasskeyCredential.privateKeyPEMKey])
        XCTAssertEqual(try XCTUnwrap(reloaded.passkeyPrivateKey).decrypt(using: entrySessionKey), pem)
        XCTAssertEqual(reloaded.customFields[PasskeyCredential.relyingPartyKey], "example.com")
        XCTAssertEqual(reloaded.customFields[PasskeyCredential.usernameKey], "alice@example.com")

        let credentialID = try XCTUnwrap(reloaded.customFields[PasskeyCredential.credentialIDKey])
        XCTAssertEqual(credentialID, "3q2-7wEj")
        XCTAssertEqual(base64URLDecode(credentialID), Data([0xDE, 0xAD, 0xBE, 0xEF, 0x01, 0x23]))
        XCTAssertEqual(base64URLDecode(credentialID).map(base64URLEncode), credentialID)
        let userHandle = try XCTUnwrap(reloaded.customFields[PasskeyCredential.userHandleKey])
        XCTAssertEqual(userHandle, "AAEC-_z9")
        XCTAssertEqual(base64URLDecode(userHandle), Data([0x00, 0x01, 0x02, 0xFB, 0xFC, 0xFD]))
        XCTAssertEqual(base64URLDecode(userHandle).map(base64URLEncode), userHandle)

        XCTAssertNotNil(reloaded.passkeyCredential)
    }

    private func firstEntry(titled title: String, in group: KPGroup) -> KPEntry? {
        group.allEntries.first { $0.title == title }
    }

    /// Cipher and KDF identity must survive every edit; asserted against the
    /// header the scenario already reparsed, so this costs no extra KDF work.
    private func assertHeaderPreserved(
        _ result: KDBXCompatibilitySupport.ScenarioResult,
        loaded: KDBXCompatibilitySupport.LoadedFixture,
        scenario: KDBXCompatibilitySupport.Scenario,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let label = "\(loaded.fixture.id)/\(scenario.id)"
        XCTAssertEqual(result.afterHeader.cipherID, loaded.header.cipherID, label, file: file, line: line)
        XCTAssertEqual(
            result.afterHeader.kdfParameters.bytes("$UUID"),
            loaded.header.kdfParameters.bytes("$UUID"),
            label,
            file: file,
            line: line
        )
    }

    /// Generic shape checks shared by every `fixtureSmokeScenario` run,
    /// including the two fixtures with their own deeper test method.
    private func assertSmokeShape(
        _ result: KDBXCompatibilitySupport.ScenarioResult,
        fixture: KDBXCompatibilitySupport.Fixture,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertFalse(
            result.written.isEmpty,
            "\(fixture.displayName) should produce encrypted output",
            file: file,
            line: line
        )
        XCTAssertEqual(result.after.entries.count, result.before.entries.count + 1, file: file, line: line)
    }

    private let entrySessionKey = SymmetricKey(size: .bits256)

    @MainActor
    private func editSaveReloadKeeOTP(
        _ testCase: KDBXCompatibilitySupport.KeeOTPCase,
        mutation: KeeOTPMutation
    ) throws -> KPEntry {
        let entry = try makeKeeOTPEntry(testCase)
        let viewModel = EntryEditViewModel(editing: entry, sessionKey: entrySessionKey)
        switch mutation.rawValue {
        case "period": viewModel.totpPeriod = 45
        case "secret": viewModel.totpSecret = "JBSWY3DP"
        default: viewModel.notes = "Unrelated edit"
        }
        let updated = try DatabaseDraft(
            rootGroup: KPGroup(name: "Root", entries: [entry]),
            meta: KPMeta(),
            sessionKey: entrySessionKey
        ).apply(.updateEntry(entryID: entry.id, draft: viewModel.entryDraftPayload))
        return try writeAndReload(updated)
    }

    private func makeKeeOTPEntry(_ testCase: KDBXCompatibilitySupport.KeeOTPCase) throws -> KPEntry {
        let source = KeeOTPSource(fieldName: testCase.fieldName, rawQuery: testCase.rawQuery)
        return KPEntry(
            title: "KeeOTP \(testCase.fieldName) \(testCase.label)",
            password: try EncryptedValue.encrypt("password", using: entrySessionKey),
            customFields: testCase.fieldName == "otp" ? [:] : [testCase.fieldName: testCase.rawQuery],
            totpConfig: TOTPConfig(
                secret: try EncryptedValue.encrypt(testCase.secret, using: entrySessionKey),
                decodedSecret: try EncryptedValue.encrypt(testCase.decodedSecret, using: entrySessionKey),
                keeOTPSource: source
            ),
            otpURL: testCase.fieldName == "otp" ? testCase.rawQuery : nil
        )
    }

    private func writeAndReload(_ draft: DatabaseDraft) throws -> KPEntry {
        let loaded = try KDBXCompatibilitySupport.load(.syntheticRich, bundle: bundle, sessionKey: entrySessionKey)
        let data = try KDBXWriter.write(
            rootGroup: draft.rootGroup,
            meta: draft.meta,
            compositeKey: loaded.compositeKey,
            header: loaded.header,
            sessionKey: draft.writerSessionKey
        )
        let reparsed = try KDBXParser.parse(data: data, compositeKey: loaded.compositeKey, sessionKey: entrySessionKey)
        return try XCTUnwrap(reparsed.allEntries.first)
    }

    private func resolvedSecret(_ config: TOTPConfig) -> Data? {
        TOTPGenerator.decryptedSecret(config: config, sessionKey: entrySessionKey)
    }
}

#if os(iOS)
extension KDBXCompatibilityTests {
    @MainActor
    func test_googleDriveAutoFillWriteQueuesAndUploadsReadableCiphertext() async throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll() }
        let loaded = try KDBXCompatibilitySupport.load(.aesBaseline, bundle: bundle)
        let base = loaded.sourceData
        var reference = try DatabaseListStore.addCloud(provider: "googledrive", accountId: "test-account",
            file: CloudFile(id: "fixture-file", name: "Fixture.kdbx", path: "Fixture.kdbx", isFolder: false,
                modifiedDate: .now, size: Int64(base.count)))
        reference.updateCloudSyncMetadata {
            $0.remoteRev = "base"
            $0.remoteContentHash = DriveTransport.md5(base)
        }
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(base, for: reference)
        var autoFill = AutoFillSaveCoordinator.Environment.live
        autoFill.populateCredentialStore = { _, _ in }
        let title = "Drive AutoFill fixture"
        let result = try await AutoFillSaveCoordinator.saveNewEntry(
            draftPayload: .init(title: title, username: "fixture", password: "synthetic", url: "", notes: ""),
            reference: reference, rootGroup: loaded.rootGroup, meta: loaded.meta, sessionKey: loaded.sessionKey,
            compositeKey: loaded.compositeKey, openTimeSHA512: FileDigest.sha512(base), environment: autoFill)
        guard case .saved = result else { return XCTFail("AutoFill must save a durable copy") }
        let marker = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        let payload = try PendingUploadQueue.readImmutablePayload(marker)
        XCTAssertEqual(DatabaseListStore.recentBackups(for: reference).compactMap { try? Data(contentsOf: $0) }, [base])

        let baseline = try DriveTransport.Reply.file(base, revision: "base")
        let receipt = try DriveTransport.Reply.file(payload, revision: "our-write")
        let transport = DriveTransport([
            baseline, .body(Data(), status: 500),
            baseline, .body(Data(), status: 500),
            baseline, .json(["revisions": [["id": "base"]]]), baseline, receipt,
            .json(["revisions": [["id": "base"], ["id": "our-write"]]]), receipt,
        ])
        let vault = DriveTestCredentials()
        try vault.seed()
        let provider = GoogleDriveCloudProvider(authorization: try vault.authorization(), transport: transport)
        var saver = CloudDatabaseSaver.Environment.live
        saver.getMetadata = { _ in
            try await provider.getMetadata(accountId: "test-account", fileId: "fixture-file")
        }
        saver.uploadObserved = { _, bytes, observed in
            try await provider.upload(accountId: "test-account", fileId: "fixture-file", data: bytes, observed: observed) { _ in }
        }
        var environment = PendingUploadDrainer.Environment.live
        let saveEnvironment = saver
        environment.deliverMarker = { try await CloudDatabaseSaver.deliver($0, reference: $1, environment: saveEnvironment) }
        let drainer = PendingUploadDrainer(environment: environment)
        for _ in 0..<2 {
            let blocked = await drainer.drain(databaseId: reference.id)
            XCTAssertTrue(blocked.drainedDatabaseIDs.isEmpty)
            let stored = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
            XCTAssertEqual(stored.cloudSyncMetadata?.lastSyncIssue, .driveRevisionHistoryUnavailable)
            let message = String(localized: "KeeForge can’t save changes to this file because Google Drive did not provide its revision history.")
            XCTAssertEqual(blocked.userIssue?.message, message)
            XCTAssertEqual(stored.cloudSyncMetadata?.warningText(isAuthenticated: true), message)
        }
        let failedRequests = await transport.requests
        XCTAssertEqual(failedRequests.map(\.httpMethod), ["GET", "GET", "GET", "GET"])
        XCTAssertEqual(failedRequests.last?.url?.path, "/drive/v3/files/fixture-file/revisions")
        let ready = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(CloudJournalDecision.state(of: ready.marker), .ready)
        XCTAssertNil(CloudJournalDecision.driveUploadRecoveryIssue(for: ready.marker))
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(ready), payload)

        let delivery = await drainer.drain(databaseId: reference.id)
        XCTAssertEqual(delivery.drainedDatabaseIDs, [reference.id])
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        XCTAssertEqual(DatabaseListStore.recentBackups(for: reference).compactMap { try? Data(contentsOf: $0) }, [base])
        let requests = await transport.requests
        XCTAssertEqual(requests.filter { $0.httpMethod == "PATCH" }.count, 1)
        let request = try XCTUnwrap(requests.first { $0.httpMethod == "PATCH" })
        XCTAssertNotNil(request.httpBody?.range(of: payload))
        let decoded = try KDBXParser.parseWithMetaAndHeader(data: payload, compositeKey: loaded.compositeKey,
            sessionKey: loaded.sessionKey, kdfPolicy: .mainApp)
        XCTAssertTrue(decoded.rootGroup.allEntries.contains { $0.title == title && $0.username == "fixture" })
        let synced = DatabaseListStore.databases.first { $0.id == reference.id }?.cloudSyncMetadata
        XCTAssertEqual(synced?.remoteRev, "our-write")
        XCTAssertNil(synced?.lastSyncIssue)
    }
}
#endif

extension KDBXCompatibilityTests {
    /// An AutoFill save refused during an upload it sees no lease for leaves the encrypted copy as it was, and the
    /// retry once that upload ends writes a database that reopens with every earlier entry and the new one.
    @MainActor
    func test_autoFillSaveRefusedDuringUpload_keepsTheCopyAndTheRetryReopens() async throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll() }
        let loaded = try KDBXCompatibilitySupport.load(.aesBaseline, bundle: bundle)
        let base = loaded.sourceData
        var reference = try DatabaseListStore.addCloud(provider: CloudProviderKind.dropbox.rawValue,
            accountId: "test-account", file: CloudFile(id: "fixture-file", name: "Fixture.kdbx",
                path: "/Fixture.kdbx", isFolder: false, modifiedDate: .now, size: Int64(base.count)))
        reference.updateCloudSyncMetadata { $0.remoteRev = "base" }
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(base, for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        var environment = AutoFillSaveCoordinator.Environment.live
        environment.populateCredentialStore = { _, _ in }
        func save(_ title: String) async throws -> AutoFillSaveCoordinator.SaveResult {
            let source = try Data(contentsOf: cacheURL)
            let parsed = try KDBXParser.parseWithMetaAndHeader(data: source, compositeKey: loaded.compositeKey,
                sessionKey: loaded.sessionKey, kdfPolicy: .autoFillExtension)
            let current = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
            return try await AutoFillSaveCoordinator.saveNewEntry(
                draftPayload: .init(title: title, username: "fixture", password: "synthetic", url: "", notes: ""),
                reference: current, rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: loaded.sessionKey,
                compositeKey: loaded.compositeKey, openTimeSHA512: FileDigest.sha512(source), environment: environment)
        }
        func reopen(_ data: Data) throws -> [String] {
            try KDBXParser.parseWithMetaAndHeader(data: data, compositeKey: loaded.compositeKey,
                sessionKey: loaded.sessionKey, kdfPolicy: .mainApp).rootGroup.allEntries.map(\.title)
        }
        let fixtureTitles = loaded.rootGroup.allEntries.map(\.title)

        guard case .saved = try await save("First AutoFill entry") else { return XCTFail("Expected the first save") }
        // The app is sending this attempt; the host app's drainer would settle one no live upload owns as unresolved.
        let attempt = UUID()
        await CloudDatabaseSaver.LiveUploads.shared.begin(attempt, database: reference.id)
        // Without its lease file AutoFill reads the attempt as not live, as once the app's background time ran out.
        PendingUploadQueue.sweepAttemptLeases(keeping: [])
        var stored = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        stored.marker.uploadAttemptID = attempt
        stored.marker.attemptIsFenced = false
        stored = try PendingUploadQueue.update(stored)
        let committed = try Data(contentsOf: cacheURL)

        do {
            _ = try await save("Second AutoFill entry")
            CloudDatabaseSaver.LiveUploads.shared.end(attempt)
            return XCTFail("Expected the save to be refused while the upload attempt is unsettled")
        } catch let failure as LocalSaveBeforeReplacementFailure {
            XCTAssertTrue(failure.underlying is CloudUploadInProgress, "\(failure.underlying)")
        }
        XCTAssertEqual(try Data(contentsOf: cacheURL), committed)
        XCTAssertEqual(try reopen(committed).sorted(), (fixtureTitles + ["First AutoFill entry"]).sorted())

        // The attempt ends without a response: AutoFill points the user to Merge or Discard in the app.
        stored.marker.attemptOutcomeUnknown = true
        stored.marker.isConflicted = true
        stored = try PendingUploadQueue.update(stored)
        CloudDatabaseSaver.LiveUploads.shared.end(attempt)
        XCTAssertEqual(CloudJournalDecision.state(of: stored.marker), .unresolved)
        do {
            _ = try await save("Second AutoFill entry")
            return XCTFail("Expected the save to be refused while the upload is unresolved")
        } catch let failure as LocalSaveBeforeReplacementFailure {
            XCTAssertTrue(failure.underlying is CloudUploadUnresolved, "\(failure.underlying)")
            XCTAssertEqual(failure.localizedDescription, CloudUploadUnresolved().localizedDescription)
        }
        XCTAssertEqual(try Data(contentsOf: cacheURL), committed)

        stored.marker.confirmedAt = .now
        _ = try PendingUploadQueue.update(stored)
        guard case .saved = try await save("Second AutoFill entry") else { return XCTFail("Expected the retry to save") }
        XCTAssertEqual(try reopen(Data(contentsOf: cacheURL)).sorted(),
            (fixtureTitles + ["First AutoFill entry", "Second AutoFill entry"]).sorted())
    }
}

extension KDBXCompatibilityTests {
    /// A cloud save made while this process is still uploading the previous one commits behind it at once and is
    /// uploaded after it; the cached copy and the uploaded file both reopen with every entry.
    @MainActor
    func test_cloudSaveDuringAnUploadChainsBehindItThenReopensWithBothChanges() async throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll() }
        let loaded = try KDBXCompatibilitySupport.load(.aesBaseline, bundle: bundle)
        let base = loaded.sourceData
        var reference = try DatabaseListStore.addCloud(provider: CloudProviderKind.dropbox.rawValue,
            accountId: "test-account", file: CloudFile(id: "/Fixture.kdbx", name: "Fixture.kdbx",
                path: "/Fixture.kdbx", isFolder: false, modifiedDate: .now, size: Int64(base.count)))
        reference.updateCloudSyncMetadata {
            $0.remoteRev = "rev-A"
            $0.remoteContentHash = "remote-hash-rev-A"
        }
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(base, for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)

        let remote = CompatibilityRemote(rev: "rev-A")
        let firstUpload = SaveGate()
        var environment = CloudDatabaseSaver.Environment.live
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.getMetadata = { _ in await remote.metadata }
        environment.upload = { _, data, _, _ in
            if await remote.uploadCount == 0 {
                await firstUpload.signalStarted()
                await firstUpload.waitUntilOpen()
            }
            return await remote.store(data)
        }
        environment.revisionIdentifiesContent = { _, revision in revision?.isEmpty == false }

        func save(_ title: String, over source: Data, reference: DatabaseReference) async throws -> SaveResult {
            let parsed = try KDBXParser.parseWithMeta(data: source, compositeKey: loaded.compositeKey,
                sessionKey: loaded.sessionKey)
            let draft = try DatabaseDraft(rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: loaded.sessionKey)
                .apply(.createEntry(parentGroupID: parsed.rootGroup.id,
                    draft: EntryDraftPayload(title: title, username: "fixture", password: "synthetic")))
            return try await CloudDatabaseSaver.save(draft: draft, reference: reference, compositeKey: loaded.compositeKey,
                openTimeSHA512: FileDigest.sha512(source), expectedRev: reference.expectedCloudRevision,
                kdfPolicy: .mainApp, environment: environment)
        }
        func titles(_ data: Data) throws -> [String] {
            try KDBXParser.parseWithMeta(data: data, compositeKey: loaded.compositeKey,
                sessionKey: loaded.sessionKey).rootGroup.allEntries.map(\.title).sorted()
        }
        func current() throws -> DatabaseReference {
            try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        }

        guard case .saved = try await save("First cloud edit", over: base, reference: reference) else {
            return XCTFail("Expected the first save to commit locally")
        }
        let firstPayload = try Data(contentsOf: cacheURL)
        let queued = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        let sending = try current()
        let delivery = Task { try await CloudDatabaseSaver.deliver(queued, reference: sending, environment: environment) }
        await firstUpload.waitUntilStarted()

        guard case .saved = try await save("Second cloud edit", over: firstPayload, reference: try current()) else {
            await firstUpload.open()
            return XCTFail("A save behind this process's upload commits locally")
        }
        let chained = try PendingUploadQueue.readJournal(for: reference.id)
        XCTAssertEqual(chained.count, 2)
        XCTAssertEqual(chained.last?.marker.predecessorOperationID, queued.id)
        XCTAssertEqual(try titles(Data(contentsOf: cacheURL)),
            (loaded.rootGroup.allEntries.map(\.title) + ["First cloud edit", "Second cloud edit"]).sorted())

        await firstUpload.open()
        guard case .saved? = try await delivery.value else { return XCTFail("Expected the held upload to be delivered") }
        let second = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(second.id, chained.last?.id)
        guard case .saved? = try await CloudDatabaseSaver.deliver(second, reference: try current(), environment: environment) else {
            return XCTFail("Expected the second change to be delivered")
        }

        let expected = (loaded.rootGroup.allEntries.map(\.title) + ["First cloud edit", "Second cloud edit"]).sorted()
        let cached = try Data(contentsOf: cacheURL)
        XCTAssertEqual(try titles(cached), expected)
        let uploaded = await remote.lastUpload
        XCTAssertEqual(uploaded, cached, "The provider holds the bytes the cache reopens")
        let uploadCount = await remote.uploadCount
        XCTAssertEqual(uploadCount, 2)
    }

    /// An AutoFill save made while the app is still uploading commits behind that upload through the app's attempt
    /// lease and is uploaded after it; the cached copy and the uploaded file both reopen with every entry.
    @MainActor
    func test_autoFillSaveDuringAnAppUploadChainsBehindItThenReopensWithBothChanges() async throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll() }
        let loaded = try KDBXCompatibilitySupport.load(.aesBaseline, bundle: bundle)
        let base = loaded.sourceData
        var reference = try DatabaseListStore.addCloud(provider: CloudProviderKind.dropbox.rawValue,
            accountId: "test-account", file: CloudFile(id: "/Fixture.kdbx", name: "Fixture.kdbx",
                path: "/Fixture.kdbx", isFolder: false, modifiedDate: .now, size: Int64(base.count)))
        reference.updateCloudSyncMetadata {
            $0.remoteRev = "rev-A"
            $0.remoteContentHash = "remote-hash-rev-A"
        }
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(base, for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)

        let remote = CompatibilityRemote(rev: "rev-A")
        let firstUpload = SaveGate()
        var environment = CloudDatabaseSaver.Environment.live
        environment.beginBackgroundTask = { _ in .invalid }
        environment.endBackgroundTask = { _ in }
        environment.getMetadata = { _ in await remote.metadata }
        environment.upload = { _, data, _, _ in
            if await remote.uploadCount == 0 {
                await firstUpload.signalStarted()
                await firstUpload.waitUntilOpen()
            }
            return await remote.store(data)
        }
        environment.revisionIdentifiesContent = { _, revision in revision?.isEmpty == false }
        var autoFill = AutoFillSaveCoordinator.Environment.live
        autoFill.populateCredentialStore = { _, _ in }
        func titles(_ data: Data) throws -> [String] {
            try KDBXParser.parseWithMeta(data: data, compositeKey: loaded.compositeKey,
                sessionKey: loaded.sessionKey).rootGroup.allEntries.map(\.title).sorted()
        }
        func current() throws -> DatabaseReference {
            try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        }

        let parsedBase = try KDBXParser.parseWithMeta(data: base, compositeKey: loaded.compositeKey, sessionKey: loaded.sessionKey)
        let appDraft = try DatabaseDraft(rootGroup: parsedBase.rootGroup, meta: parsedBase.meta, sessionKey: loaded.sessionKey)
            .apply(.createEntry(parentGroupID: parsedBase.rootGroup.id,
                draft: EntryDraftPayload(title: "App edit", username: "fixture", password: "synthetic")))
        guard case .saved = try await CloudDatabaseSaver.save(draft: appDraft, reference: reference,
            compositeKey: loaded.compositeKey, openTimeSHA512: FileDigest.sha512(base),
            expectedRev: reference.expectedCloudRevision, kdfPolicy: .mainApp, environment: environment) else {
            return XCTFail("Expected the app save to commit locally")
        }
        let queued = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        let sending = try current()
        let delivery = Task { try await CloudDatabaseSaver.deliver(queued, reference: sending, environment: environment) }
        await firstUpload.waitUntilStarted()

        let source = try Data(contentsOf: cacheURL)
        let parsed = try KDBXParser.parseWithMetaAndHeader(data: source, compositeKey: loaded.compositeKey,
            sessionKey: loaded.sessionKey, kdfPolicy: .autoFillExtension)
        guard case .saved = try await AutoFillSaveCoordinator.saveNewEntry(
            draftPayload: .init(title: "AutoFill entry", username: "fixture", password: "synthetic", url: "", notes: ""),
            reference: try current(), rootGroup: parsed.rootGroup, meta: parsed.meta, sessionKey: loaded.sessionKey,
            compositeKey: loaded.compositeKey, openTimeSHA512: FileDigest.sha512(source), environment: autoFill) else {
            await firstUpload.open()
            return XCTFail("An AutoFill save behind the app's upload commits locally")
        }
        let chained = try PendingUploadQueue.readJournal(for: reference.id)
        XCTAssertEqual(chained.count, 2)
        XCTAssertEqual(chained.last?.marker.predecessorOperationID, queued.id)

        await firstUpload.open()
        guard case .saved? = try await delivery.value else { return XCTFail("Expected the held upload to be delivered") }
        let child = try XCTUnwrap(try PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertEqual(child.id, chained.last?.id)
        guard case .saved? = try await CloudDatabaseSaver.deliver(child, reference: try current(), environment: environment) else {
            return XCTFail("Expected the AutoFill change to be delivered")
        }

        let expected = (loaded.rootGroup.allEntries.map(\.title) + ["App edit", "AutoFill entry"]).sorted()
        let cached = try Data(contentsOf: cacheURL)
        XCTAssertEqual(try titles(cached), expected)
        let uploaded = await remote.lastUpload
        XCTAssertEqual(uploaded, cached, "The provider holds the bytes the cache reopens")
        let uploadCount = await remote.uploadCount
        XCTAssertEqual(uploadCount, 2)
    }
}

private actor CompatibilityRemote {
    private(set) var metadata: CloudFileMetadata
    private(set) var uploadCount = 0
    private(set) var lastUpload: Data?

    init(rev: String) {
        metadata = CloudFileMetadata(modifiedDate: .now, contentHash: "remote-hash-\(rev)", size: 1, rev: rev)
    }

    func store(_ data: Data) -> CloudFileMetadata {
        uploadCount += 1
        lastUpload = data
        let rev = "rev-\(uploadCount + 1)"
        metadata = CloudFileMetadata(modifiedDate: .now, contentHash: "remote-hash-\(rev)", size: Int64(data.count), rev: rev)
        return metadata
    }
}
