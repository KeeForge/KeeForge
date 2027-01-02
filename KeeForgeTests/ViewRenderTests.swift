#if os(iOS)
import CryptoKit
import KDBXKit
import SwiftUI
import XCTest
@testable import KeeForge

/// Renders views in each of their states to PNGs for visual review, in the
/// test run's language. Skipped unless `VIEW_RENDER_DIR` names an output
/// directory; `scripts/render-views.sh` sets it and runs each shipped language.
@MainActor
final class ViewRenderTests: XCTestCase {
    private var outputDirectory: URL!
    private var language: String!

    override func setUpWithError() throws {
        guard let path = ProcessInfo.processInfo.environment["VIEW_RENDER_DIR"], path.isEmpty == false else {
            throw XCTSkip("Set VIEW_RENDER_DIR to render views.")
        }
        language = Bundle.main.preferredLocalizations.first ?? "en"
        outputDirectory = URL(fileURLWithPath: path).appendingPathComponent(language)
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
    }

    func testLocalSaveRecovery() async throws {
        let ref = reference("Local Recovery")
        let bytes = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        _ = try PendingLocalSaveStore.prepareSource(bytes, for: ref.id, baseCacheSHA512: FileDigest.sha512(bytes))
        defer { PendingLocalSaveStore.clearAll() }
        let recovery = PendingLocalRecoveryViewModel(databaseID: ref.id, reference: ref)
        await recovery.refresh()
        try renderScreens([("Encrypted snapshot", AnyView(NavigationStack {
            Form {
                LocalSaveRecoveryContents(recovery: recovery, reference: ref, export: { _ in }, requestDiscard: { _, _ in }, refresh: {})
            }.navigationTitle("Local Save Recovery")
        }))], named: "local-save-recovery")
    }

    func testCloudKeyCheck() async throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll(); try? PendingUploadQueue.clearAll() }
        let file = CloudFile(id: "/rekey.kdbx", name: "Family.kdbx", path: "/rekey.kdbx", isFolder: false, modifiedDate: nil, size: nil)
        let ref = try DatabaseListStore.addCloud(provider: CloudProviderKind.webDAV.rawValue, accountId: "account", file: file)
        let bytes = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        try DatabaseListStore.cacheDatabaseCopy(bytes, for: ref)
        var change = try PendingUploadQueue.withCommitLock(for: ref.id) {
            try PendingUploadQueue.prepare(reference: ref, currentData: bytes, intendedData: Data("rekeyed".utf8),
                cacheURL: DatabaseListStore.cacheLocation(for: ref), keyChange: .init(keyFileBookmarkData: nil, keyFileFilename: nil))
        }
        change.marker.uploadAttemptID = UUID()
        _ = try PendingUploadQueue.update(change)
        let session = DatabaseViewModel(databaseReference: ref, cloudSyncOperation: { reference, _ in
            CloudSyncResolution(reference: reference, localURL: DatabaseListStore.cacheLocation(for: reference), data: bytes, status: .refreshSkipped)
        })
        let model = session.cloudKeyCheck
        try renderScreens([("Unlock", AnyView(NavigationStack {
            UnlockView(viewModel: session, onBackToDatabaseList: {}, rememberKeyFile: { _, _ in })
        }))], named: "cloud-key-check-unlock")
        XCTAssertTrue(model.isPending, "The unlock form reads the pending change when it appears")
        let opened = await session.unlock(password: KDBXTestFixture.test.password)
        XCTAssertTrue(opened)
        XCTAssertEqual(session.state, .awaitingKeyCheck)
        func screen() -> AnyView { AnyView(NavigationStack { CloudKeyCheckScreen(session: session) {} }) }
        try renderScreens([("Key check", screen())], named: "cloud-key-check-screen")
        // No WebDAV account is stored, so the check asks to sign in again.
        await model.check()
        XCTAssertEqual(model.checkFailure, .signInNeeded)
        try renderScreens([("Sign in again", screen())], named: "cloud-key-check-sign-in")
        model.continueReadOnly()
        try renderScreens([("Read-only", AnyView(DatabaseNavigationView(viewModel: session))),
                           ("New key", AnyView(CloudKeyCheckKeySheet(model: model)))], named: "cloud-key-check")
    }

    // MARK: Vault root

    func testCloudSyncStatusRow() async throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll() }
        let fixture = KDBXTestFixture.test
        let bytes = try fixture.data(in: Bundle(for: Self.self))
        var screens: [(String, AnyView)] = []
        for (caption, status) in [("Opened without checking", CloudSyncResolution.Status.refreshSkipped),
                                  ("Offline cached copy", .offlineCached)] {
            let file = CloudFile(id: "/\(caption).kdbx", name: "DatabaseRedux.kdbx", path: "/\(caption).kdbx",
                                 isFolder: false, modifiedDate: nil, size: nil)
            var ref = try DatabaseListStore.addCloud(provider: CloudProviderKind.webDAV.rawValue, accountId: "account", file: file)
            ref.cloudSyncPolicy = .manual
            ref.updateCloudSyncMetadata { $0.lastSyncedAt = .now.addingTimeInterval(-180) }
            DatabaseListStore.testUpsert(ref)
            let vm = DatabaseViewModel(databaseReference: ref, cloudSyncOperation: { reference, _ in
                CloudSyncResolution(reference: reference, localURL: DatabaseListStore.cacheLocation(for: reference),
                                    data: bytes, status: status)
            })
            await vm.unlock(password: fixture.password)
            XCTAssertEqual(vm.state, .unlocked)
            screens.append((caption, AnyView(NavigationStack {
                List {
                    Section { CloudSyncStatusRow(viewModel: vm) }
                    Section { Text(verbatim: "Banking") }
                }
                .navigationTitle("DatabaseRedux")
            })))
        }
        try renderScreens(screens, named: "cloud-sync-status-row")
    }

    func testDatabaseListToolbar() throws {
        try renderScreens([("Database list", AnyView(NavigationStack {
            DatabaseListView(viewModel: DatabaseListViewModel(), onSelectDatabase: { _ in }, onCreateDatabase: { _ in })
        }))], named: "database-list")
    }

    // MARK: Database list rows

    func testDatabaseListRows() throws {
        let states: [(String, DatabaseReference, DatabaseRowStatus)] = [
            ("Local, opened 3 days ago", reference("Personal", lastOpenedAt: .now.addingTimeInterval(-3 * 86_400)), status()),
            ("Local, never opened", reference("Archive"), status()),
            ("Quick Launch", reference("Work", isQuickLaunch: true, lastOpenedAt: .now.addingTimeInterval(-3_600)), status()),
            ("Read-only", reference("Family", isReadOnly: true, lastOpenedAt: .now.addingTimeInterval(-86_400)), status()),
            ("Cloud, synced 13 min ago", reference("test", provider: .oneDrive, lastSyncedAt: .now.addingTimeInterval(-13 * 60)), status(cloud: .some(nil))),
            ("Cloud, sync older than 24h", reference("main", provider: .dropbox, lastSyncedAt: .now.addingTimeInterval(-2 * 86_400)), status(cloud: CloudSyncMetadata.staleWarning)),
            ("Cloud, disconnected", reference("Team", provider: .ftp, lastSyncedAt: .now.addingTimeInterval(-600)), status(cloud: String(localized: "Disconnected"))),
            ("Upload pending (3)", reference("Shared", provider: .webDAV, lastSyncedAt: .now.addingTimeInterval(-600)), status(pending: 3, cloud: .some(nil))),
            ("Upload conflicts (2)", reference("Shared", provider: .webDAV, lastSyncedAt: .now.addingTimeInterval(-600)), status(pending: 2, conflicts: 2, cloud: .some(nil))),
            ("File unavailable", reference("Old Laptop"), status(accessIssue: true)),
            ("Cloud cache unavailable", reference("Travel", provider: .dropbox, lastSyncedAt: .now.addingTimeInterval(-600)), status(accessIssue: true, cloud: .some(nil))),
            ("Removed from KeeForge folder", reference("Imported"), status(documentsFileMissing: true)),
            ("Usage stats off: no last synced", reference("Hidden", provider: .dropbox, lastSyncedAt: .now.addingTimeInterval(-600)), status(cloud: .some(nil))),
            ("All badges, long name", reference("Household Finances and Insurance", isQuickLaunch: true, isReadOnly: true, provider: .dropbox, lastSyncedAt: .now.addingTimeInterval(-600)), status(pending: 12, cloud: .some(nil))),
        ]

        let rows = states.map { caption, reference, status in
            let showsUsageStats = caption.hasPrefix("Usage stats off") == false
            return RenderedState(caption: caption) {
                DatabaseListRow(
                    reference: reference,
                    status: status,
                    lastOpenedDescription: DatabaseListViewModel.lastOpenedDescription(for: reference, showsUsageStats: showsUsageStats),
                    showsUsageStats: showsUsageStats
                )
            }
        }
        try render(rows, named: "database-rows")
    }

    func testEntryRowPasswordStrength() throws {
        let totp = TOTPConfig(secret: EncryptedValue(sealedData: Data([0]), hasValue: true))
        let states: [(String, KPEntry, PasswordStrengthEstimate.Level?)] = [
            ("Very weak", KPEntry(title: "Example Bank", username: "jdoe"), .veryWeak),
            ("Weak", KPEntry(title: "Example Mail", username: "jdoe@example.com"), .weak),
            ("Good, with a code", KPEntry(title: "Example Git", username: "jdoe", totpConfig: totp), .good),
            ("Very good, expired", KPEntry(title: "Example Shop", username: "jdoe", expires: true,
                                           expiryTime: .now.addingTimeInterval(-60)), .veryGood),
            ("No rating (setting off, empty or reference)", KPEntry(title: "Example Forum", username: "jdoe"), nil),
        ]
        let rows = states.map { caption, entry, level in
            RenderedState(caption: caption) {
                EntryRow(entry: entry, username: entry.username, passwordStrength: level)
            }
        }
        try render(rows, named: "entry-row-strength")
    }

    func testDisplaySettingsWithPasswordStrength() throws {
        let screen = NavigationStack {
            DisplaySettingsView(
                showWebsiteIcons: .constant(false),
                showDatabaseUsageStats: .constant(true),
                showPasswordStrengthInLists: .constant(true),
                showWhatsNewAfterUpdates: .constant(true),
                appearanceMode: .constant(.system),
                appAccentColor: .constant(nil),
                sortOrder: .constant(.title),
                sortAscending: .constant(true),
                clearFaviconCache: {}
            )
        }
        try renderScreens([("Show Password Strength on", AnyView(screen))], named: "display-settings")
    }

    func testEntryRows() throws {
        let iconData = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).pngData { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            UIColor.white.setFill()
            context.fill(CGRect(x: 8, y: 8, width: 16, height: 16))
        }
        let customIcon = UIImage(data: iconData)
        let states: [(String, KPEntry, UIImage?)] = [
            ("Custom icon", KPEntry(title: "Router Admin", username: "admin"), customIcon),
            ("Monogram", KPEntry(title: "GitHub", username: "octocat"), nil),
            ("Standard icon", KPEntry(title: "Mail Account", username: "me@example.com", iconID: 19), nil),
            ("Untitled, no username", KPEntry(title: ""), nil),
        ]
        let rows = states.map { caption, entry, icon in
            RenderedState(caption: caption) {
                EntryRow(entry: entry, username: entry.username, customIcon: icon, folderPath: "Personal / Work")
            }
        }
        try render(rows, named: "entry-rows")
    }

    // MARK: Save notices

    func testSaveNotices() throws {
        let session = DatabaseViewModel(databaseReference: reference("Personal"))
        try render([
            RenderedState(caption: "Changes not saved", card: false) { UnsavedChangesBanner(viewModel: session) },
        ], named: "save-notices")
    }

    func testCloudUpdateNotices() throws {
        let holds: [(String, CloudUpdateHold)] = [("YubiKey", .hardwareKey), ("Different master key", .differentKey), ("Unreadable copy", .unreadable), ("Editing", .editing)]
        var states = holds.map { caption, hold in
            RenderedState(caption: caption, card: false) { CloudUpdateNotice(hold: hold, providerName: "Dropbox", onLock: {}) }
        }
        for changed in [false, true] {
            let update = AppliedCloudUpdate(date: .now, changedShownEntry: changed)
            states.append(RenderedState(caption: "Updated", card: false) { CloudUpdateMessage(text: update.message(provider: "Dropbox")) })
        }
        try render(states, named: "cloud-update-notices")
    }

    // MARK: Unlock failures

    func testUnlockFailureCards() throws {
        let states: [(String, DatabaseOpenFailure)] = [
            ("Wrong password", .classify(KDBXCrypto.CryptoError.hmacMismatch, isCloudBacked: false)),
            ("Wrong password, YubiKey possible", .classify(KDBXCrypto.CryptoError.hmacMismatch, isCloudBacked: false, hardwareKeyContext: .available)),
            ("Wrong password, YubiKey configured", .classify(KDBXCrypto.CryptoError.hmacMismatch, isCloudBacked: false, hardwareKeyContext: .configured)),
            ("Key file hash mismatch", .classify(KDBXKeyFile.KeyFileError.xmlHashMismatch, isCloudBacked: false)),
        ]
        let cards = states.map { caption, failure in
            RenderedState(caption: caption, card: false) {
                UnlockFailureCard(failure: failure, onSendFeedback: {})
            }
        }
        try render(cards, named: "unlock-failure-cards")
    }

    // MARK: Unlock form

    func testUnlockKeyFileName() throws {
        let saved = SettingsService.hideKeyFileName
        defer { SettingsService.hideKeyFileName = saved }
        let keyFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("personal.keyx")
        try Data(repeating: 1, count: 32).write(to: keyFileURL)
        defer { try? FileManager.default.removeItem(at: keyFileURL) }
        var reference = reference("Personal")
        reference.source = .local
        reference.keyFileFilename = keyFileURL.lastPathComponent
        reference.keyFileBookmarkData = try SecurityScopedBookmarkManager.makeBookmarkData(for: keyFileURL, readOnly: true)
        reference.bookmarkData = reference.keyFileBookmarkData

        for hidesName in [false, true] {
            SettingsService.hideKeyFileName = hidesName
            let session = DatabaseViewModel(databaseReference: reference)
            try renderScreens(
                [(hidesName ? "Name hidden" : "Name shown", AnyView(NavigationStack {
                    UnlockView(viewModel: session, onBackToDatabaseList: {}, rememberKeyFile: { _, _ in })
                }))],
                named: hidesName ? "unlock-key-file-hidden" : "unlock-key-file-shown"
            )
        }
    }

    // MARK: Opening

    func testDatabaseOpeningSteps() throws {
        func opening(_ step: DatabaseViewModel.OpeningStep, progress: Double? = nil, reachedCloud: Bool = false) -> AnyView {
            AnyView(NavigationStack {
                DatabaseOpeningView(databaseName: "Personal", filename: "Personal.kdbx",
                                    statusMessage: DatabaseViewModel.decryptingStatusMessage, progress: progress,
                                    step: step, provider: .webDAV, isCloudBacked: true, syncReachedCloud: reachedCloud)
            })
        }
        try renderScreens([
            ("Syncing", opening(.syncing, progress: 0.4)),
            ("Synced, decrypting", opening(.decrypting, reachedCloud: true)),
            ("Sync skipped, decrypting", opening(.decrypting)),
        ], named: "database-opening")
    }

    // MARK: Cloud sync status

    /// The vault root's sync row while a change saved through AutoFill waits
    /// to upload, after the open and after Sync Now.
    func testCloudSyncStatusAutoFillPending() async throws {
        DatabaseListStore.clearAll()
        defer { DatabaseListStore.clearAll() }
        let data = try KDBXTestFixture.test.data(in: Bundle(for: Self.self))
        let file = CloudFile(id: "/Passwords.kdbx", name: "Passwords.kdbx", path: "/Passwords.kdbx",
            isFolder: false, modifiedDate: Date(timeIntervalSince1970: 100), size: Int64(data.count))
        var stored = try DatabaseListStore.addCloud(provider: CloudProviderKind.webDAV.rawValue, accountId: "account", file: file)
        stored.cloudSyncPolicy = .manual
        stored.updateCloudSyncMetadata { $0.lastSyncedAt = .now.addingTimeInterval(-9) }
        DatabaseListStore.testUpsert(stored)
        let reference = stored
        var queued = PendingUploadQueue.Marker(databaseId: reference.id, encryptedBytesCacheURL: "render",
            openTimeSHA512: FileDigest.sha512(data), expectedRev: nil, createdAt: .now)
        queued.remoteBaseSHA512 = FileDigest.sha512(data)
        let source = PendingUploadQueue.StoredMarker(id: UUID(), fileURL: URL(fileURLWithPath: "/render.json"), marker: queued)

        func unlockedSession(syncWithQueuedSource: Bool?) async -> DatabaseViewModel {
            let cached: DatabaseViewModel.CloudSyncOperation = { reference, _ in
                CloudSyncResolution(reference: reference, localURL: URL(fileURLWithPath: "/render.kdbx"), data: data, status: .refreshSkipped)
            }
            let refresh: DatabaseViewModel.CloudSyncOperation = { reference, _ in
                var resolution = CloudSyncResolution(reference: reference, localURL: URL(fileURLWithPath: "/render.kdbx"),
                    data: data, status: syncWithQueuedSource == true ? .downloaded : .current)
                if syncWithQueuedSource == true { resolution.pendingUploadSources = [source] }
                return resolution
            }
            let session = DatabaseViewModel(databaseReference: reference, cloudSyncOperation: cached,
                cloudRefreshOperation: refresh, pendingUploadMarkerCheck: { _ in true })
            await session.unlock(password: "testpassword123")
            if syncWithQueuedSource != nil { await session.syncCloudNow() }
            return session
        }

        let opened = await unlockedSession(syncWithQueuedSource: nil)
        let syncedWhileQueued = await unlockedSession(syncWithQueuedSource: true)
        let syncedWithNothingNewer = await unlockedSession(syncWithQueuedSource: false)
        defer { [opened, syncedWhileQueued, syncedWithNothingNewer].forEach { $0.lock() } }
        XCTAssertTrue(opened.isCloudRefreshPending)
        XCTAssertTrue(opened.hasPendingCloudUploads)
        XCTAssertEqual(syncedWhileQueued.cloudSyncOutcome, .uploadsPending)
        XCTAssertNil(syncedWhileQueued.saveConflict)
        XCTAssertEqual(syncedWithNothingNewer.cloudSyncOutcome, .uploadsPending)
        try render([
            RenderedState(caption: "Opened from the cache, AutoFill change waiting") {
                CloudSyncStatusRow(viewModel: opened)
            },
            RenderedState(caption: "Sync Now while the AutoFill upload is queued") {
                CloudSyncStatusRow(viewModel: syncedWhileQueued)
            },
            RenderedState(caption: "Sync Now, nothing newer, change still waiting") {
                CloudSyncStatusRow(viewModel: syncedWithNothingNewer)
            },
        ], named: "cloud-sync-autofill-pending")
    }

    // MARK: Sheets

    func testNewDatabaseSheet() throws {
        let empty = DatabaseCreationViewModel()

        let filled = DatabaseCreationViewModel()
        filled.databaseName = "Family"
        filled.password = "correct-Horse-battery-staple-42"
        filled.confirmPassword = filled.password
        filled.cipher = .chacha20

        let weak = DatabaseCreationViewModel()
        weak.databaseName = "Team: Shared/Keys"
        weak.password = "hunter2"
        weak.destinationChoice = DatabaseCreationDestinationChoice.availableChoices.last ?? .files
        let keyFile = FileManager.default.temporaryDirectory.appendingPathComponent("Family.keyx")
        try Data("render".utf8).write(to: keyFile)
        try weak.selectKeyFile(url: keyFile)

        try renderScreens([
            ("Filled", AnyView(DatabaseCreationView(viewModel: filled, onCreated: { _ in }))),
            ("Empty", AnyView(DatabaseCreationView(viewModel: empty, onCreated: { _ in }))),
            ("Weak password, key file, cloud", AnyView(DatabaseCreationView(viewModel: weak, onCreated: { _ in }))),
        ], named: "new-database")
    }

    func testCloudRecoveryCreationStates() throws {
        guard AppGroupContainer.isRedirectedForTesting else { throw XCTSkip("Requires isolated test App Group") }
        let account = "render-" + UUID().uuidString
        let ids = [UUID(), UUID(), UUID()]
        defer {
            for id in ids {
                let root = AppGroupContainer.url.appendingPathComponent("cloud-creation-journal")
                for suffix in [".creation", ".kdbx", ".stage"] {
                    try? FileManager.default.removeItem(at: root.appendingPathComponent(id.uuidString + suffix))
                }
            }
        }
        func prepare(_ index: Int) throws -> PendingUploadQueue.StoredCreation {
            let template = DatabaseReference(id: UUID(), nickname: nil, filename: ["Prepared.kdbx", "Attempting.kdbx", "Confirmed.kdbx"][index],
                bookmarkData: nil, keyFileBookmarkData: nil, keyFileFilename: nil, isQuickLaunch: false, lastOpenedAt: nil,
                addedAt: .now, colorTag: nil, legacyKeychainFilename: nil)
            return try PendingUploadQueue.prepareCreation(operationID: ids[index], provider: "webdav", accountID: account,
                target: "/" + template.filename, payload: Data([1, 2, 3]), referenceTemplate: template, isConflictCopy: false)
        }
        _ = try prepare(0)
        let second = try prepare(1)
        _ = try PendingUploadQueue.transitionCreation(second, to: .attempting)
        let third = try prepare(2)
        let attempting = try PendingUploadQueue.transitionCreation(third, to: .attempting)
        var receipt = third.intent.referenceTemplate
        receipt.source = .cloud(CloudSyncMetadata(provider: "webdav", accountId: account, fileId: "created", displayPath: "/Confirmed.kdbx",
            remoteContentHash: nil, remoteModifiedAt: nil, lastSyncedAt: nil, lastSyncIssue: nil))
        receipt.updateCloudSyncMetadata { $0.localHeadOperationID = ids[2] }
        _ = try PendingUploadQueue.transitionCreation(attempting, to: .confirmed, receipt: receipt)
        let view = NavigationStack { CloudRecoveryView() }
        if UIDevice.current.userInterfaceIdiom == .pad {
            let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: 768, height: 1024)
            window.windowLevel = .alert + 1
            window.rootViewController = UIHostingController(rootView: view.environment(\.locale, Locale(identifier: language)))
            window.isHidden = false
            RunLoop.main.run(until: Date().addingTimeInterval(2))
            let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            window.isHidden = true
            try XCTUnwrap(image.pngData()).write(to: outputDirectory.appendingPathComponent("cloud-recovery-ipad.png"))
        } else {
            try renderScreens([("Creation states", AnyView(view))], named: "cloud-recovery-iphone")
        }
    }

    func testSecuritySettings() throws {
        let states = [SettingsService.AuthenticationGracePeriod.never, .fiveMinutes].map { period in
            (period.title, AnyView(NavigationStack {
                SecuritySettingsView(
                    autoLockTimeout: .constant(.fiveMinutes),
                    lockOnBackground: .constant(true),
                    authenticationGracePeriod: .constant(period),
                    quickUnlockPasswordInterval: .constant(.never),
                    autoUnlockWithFaceID: .constant(false),
                    biometricType: .faceID
                )
            }))
        }
        try renderScreens(states, named: "security-settings")
    }

    func testPrivacySettings() throws {
        let states = [("On", true), ("Off", false)].map { name, isOn in
            (name, AnyView(NavigationStack {
                PrivacySettingsView(
                    clipboardTimeout: .constant(.thirtySeconds),
                    blockScreenCapture: .constant(isOn),
                    hideKeyFileName: .constant(isOn),
                    searchProtectedFields: .constant(isOn)
                )
            }))
        }
        try renderScreens(states, named: "privacy-settings")
    }

    func testWebDAVClientCertificate() async throws {
        let empty = WebDAVConnectViewModel(connector: RenderCertificateManager(details: nil))
        let chosen = WebDAVConnectViewModel(
            connector: RenderCertificateManager(details: nil),
            clientCertificate: WebDAVClientCertificateInput { _ in Data() })
        await chosen.clientCertificate.chooseFile(at: URL(fileURLWithPath: "/demo-client.p12"))
        let nextcloud = WebDAVConnectViewModel(
            connector: RenderCertificateManager(details: nil),
            isNextcloud: true,
            clientCertificate: WebDAVClientCertificateInput { _ in Data() })
        await nextcloud.clientCertificate.chooseFile(at: URL(fileURLWithPath: "/demo-client.p12"))
        try renderScreens([("No certificate", empty), ("Certificate chosen", chosen), ("Nextcloud, certificate chosen", nextcloud)].map { name, form in
            (name, AnyView(WebDAVConnectView(viewModel: form, onConnected: { _ in }, onCancel: {})))
        }, named: "webdav-connect-certificate")

        let date = Date(timeIntervalSince1970: 1_900_000_000)
        let states: [(String, WebDAVClientCertificateDetails?)] = [
            ("None", nil),
            ("Stored", .init(name: "Demo Client", expirationDate: date, isExpired: false)),
            ("Expired", .init(name: "Demo Client", expirationDate: date, isExpired: true)),
        ]
        var screens: [(String, AnyView)] = []
        for (name, details) in states {
            let model = WebDAVClientCertificateViewModel(manager: RenderCertificateManager(details: details), accountID: "demo")
            await model.load()
            screens.append((name, AnyView(WebDAVClientCertificateView(accountName: "demo@dav.example.com", viewModel: model))))
        }
        let replacing = WebDAVClientCertificateViewModel(
            manager: RenderCertificateManager(details: states[1].1), accountID: "demo",
            input: WebDAVClientCertificateInput { _ in Data() })
        await replacing.load()
        await replacing.input.chooseFile(at: URL(fileURLWithPath: "/demo-client.p12"))
        screens.append(("Replacement chosen", AnyView(WebDAVClientCertificateView(accountName: "demo@dav.example.com", viewModel: replacing))))
        try renderScreens(screens, named: "webdav-client-certificate")
    }

    func testPasswordGeneratorSheet() throws {
        let saved = SettingsService.passwordGeneratorOptions
        defer { SettingsService.passwordGeneratorOptions = saved }

        // One render per state: the sheet's model reads the saved options when it first renders.
        SettingsService.passwordGeneratorOptions = PasswordGenerator.Options(length: 24)
        try renderScreens([("Password, 24 characters", AnyView(PasswordGeneratorSheet(onUse: { _ in })))],
                          named: "password-generator")
        SettingsService.passwordGeneratorOptions = PasswordGenerator.Options(length: PasswordGenerator.lengthRange.upperBound)
        try renderScreens([("Password, maximum length", AnyView(PasswordGeneratorSheet(onUse: { _ in })))],
                          named: "password-generator-maximum-length")

        SettingsService.passwordGeneratorOptions = PasswordGenerator.Options(mode: .passphrase)
        try renderScreens([("Passphrase", AnyView(PasswordGeneratorSheet(onUse: { _ in })))], named: "password-generator-passphrase")

        SettingsService.passwordGeneratorOptions = PasswordGenerator.Options(excludedCharacters: "xyz")
        try renderScreens([("Standalone, excluded characters", AnyView(PasswordGeneratorSheet()))],
                          named: "password-generator-standalone-excluded")
        SettingsService.passwordGeneratorOptions = PasswordGenerator.Options(
            includeUppercase: false, includeLowercase: false, includeDigits: true, includeSymbols: false,
            excludedCharacters: "0123456789"
        )
        try renderScreens([("Standalone, every character excluded", AnyView(PasswordGeneratorSheet()))],
                          named: "password-generator-standalone-no-characters")
    }

    func testEntryEditor() throws {
        let form = EntryEditViewModel(
            mode: .create(parentGroupID: UUID()),
            title: "Example",
            username: "ada@example.com",
            password: "correct-Horse-battery-staple-42",
            url: "https://example.com",
            additionalURLs: [.init(key: "KP2A_URL_1", value: "https://login.example.com")],
            tags: ["work"],
            editableCustomFields: [
                .init(key: "PIN", value: "4821"),
                .init(key: "Recovery Email Address", value: "recovery@example.com"),
                .init(key: "API Token", value: "custom-secret", isProtected: true),
            ]
        )
        let editor = NavigationStack {
            EntryEditView(formViewModel: form, databaseViewModel: DatabaseViewModel(databaseReference: reference("Personal")))
        }
        let shielded = EntryEditViewModel(
            mode: .edit(entryID: UUID()),
            title: "Example",
            username: "ada@example.com",
            password: "correct-Horse-battery-staple-42",
            url: "https://example.com",
            notes: "Recovery codes in the safe",
            protectedStandardFields: [.username, .url, .notes]
        )
        let protectedEditor = NavigationStack {
            EntryEditView(formViewModel: shielded, databaseViewModel: DatabaseViewModel(databaseReference: reference("Personal")))
        }
        try renderScreens([
            ("New entry, filled", AnyView(editor)),
            ("Editing, protected fields", AnyView(protectedEditor)),
        ], named: "entry-editor")
    }

    func testEntryEditorTemplates() throws {
        let database = DatabaseViewModel(databaseReference: reference("Personal"))
        let card = EntryEditViewModel(createIn: UUID(), offersTemplates: true)
        card.title = "Example Card"
        card.applyTemplate(.creditCard)
        if let holder = card.customFields.firstIndex(where: { $0.key == "CardHolderName" }) {
            card.customFields[holder].value = "Jane Example"
        }
        let note = EntryEditViewModel(createIn: UUID(), offersTemplates: true)
        note.title = "Example Note"
        note.notes = "Wi-Fi at the cabin: example-network"
        note.applyTemplate(.secureNote)
        try renderScreens([
            ("New entry, Credit Card", AnyView(NavigationStack { EntryEditView(formViewModel: card, databaseViewModel: database) })),
            ("New entry, Secure Note", AnyView(NavigationStack { EntryEditView(formViewModel: note, databaseViewModel: database) })),
        ], named: "entry-editor-template")
    }

    // MARK: Passkey exchange

    func testPasskeyExchange() async throws {
        let key = SymmetricKey(size: .bits256)
        func passkey(_ title: String, _ relyingPartyID: String, _ userName: String,
                     privateKey: Data = P256.Signing.PrivateKey().derRepresentation,
                     carriesExtensionState: Bool = false) -> ExchangedPasskey {
            ExchangedPasskey(itemTitle: title, relyingPartyID: relyingPartyID, userName: userName, userDisplayName: userName,
                             credentialID: Data((0..<32).map { _ in UInt8.random(in: 0...255) }),
                             userHandle: Data((0..<16).map { _ in UInt8.random(in: 0...255) }), privateKey: privateKey,
                             carriesExtensionState: carriesExtensionState)
        }
        let storedBatch = ExchangedCredentialBatch(sourceName: "", passkeys: [passkey("Example", "example.com", "ada@example.com")],
                                                  items: [], otherCredentialCount: 0)
        let root = KPGroup(name: "Personal", groups: [KPGroup(name: "Work")])
        let stored = try DatabaseDraft(rootGroup: root, meta: KPMeta(), sessionKey: key)
            .creatingEntries(PasskeyImport.preview(of: storedBatch, existing: []).items.map(\.draft), inGroup: root.id)
            .rootGroup
        let session = try await TestDatabaseSupport.makeUnlockedSession(root: stored, key: key, bundle: Bundle(for: Self.self))
        defer { session.lockRequest(force: true) }

        let batch = ExchangedCredentialBatch(sourceName: "Example Passwords", passkeys: [
            passkey("Example Shop", "shop.example.net", "ada"),
            passkey("Example Mail", "mail.example.org", "ada@example.org"),
            passkey("Legacy", "legacy.example.org", "ada", privateKey: P384.Signing.PrivateKey().derRepresentation),
            passkey("Example Notes", "notes.example.com", "ada", carriesExtensionState: true),
        ], items: [
            ExchangedItem(title: "Example Bank", urls: ["https://bank.example.com"],
                          logins: [.init(userName: "ada", password: "correct horse battery staple")],
                          codes: [.init(secret: Data("12345678901234567890".utf8), period: 30, digits: 6, algorithm: .sha1)]),
            ExchangedItem(title: "Travel Card", cards: [.init(number: "4111111111111111", holderName: "Ada Example",
                                                                expiry: "2030-04", verificationNumber: "123")]),
            ExchangedItem(title: "Example", urls: ["https://example.com"], logins: [.init(userName: "ada@example.com", password: "pw")]),
            ExchangedItem(title: "Two Logins", logins: [.init(userName: "a", password: "1"), .init(userName: "b", password: "2")]),
            ExchangedItem(title: "Home Wi-Fi", wifiNetworks: [.init(ssid: "Example Home", securityType: "wpa3-personal",
                                                                    passphrase: "correct horse battery staple")]),
            ExchangedItem(title: "Deploy Key", sshKeys: [.init(privateKey: SSHKeyImportTestKeys.ed25519.pkcs8,
                                                               comment: "deploy@example.com")]),
            ExchangedItem(title: "Old Key", sshKeys: [.init(privateKey: Data([0x30, 0x00]))]),
        ], otherCredentialCount: 4)
        // The view's own read could not resume while the render blocks the main actor.
        let importModel = CredentialImportView.makeModel(session: session, loader: { batch })
        await importModel.load()
        try renderScreens([
            ("Import preview", AnyView(CredentialImportView(session: session, model: importModel, onFinished: {}))),
            ("Export row", AnyView(NavigationStack { Form { Section { CredentialExportRow(session: session) } } })),
        ], named: "passkey-exchange")
    }

    // MARK: Merge from File

    func testFileMerge() async throws {
        let bundle = Bundle(for: Self.self)
        let key = SymmetricKey(size: .bits256)
        let rootID = UUID(), homeID = UUID(), routerID = UUID(), shopID = UUID(), movedID = UUID()
        func tree(name: String, home: [KPEntry], finance: [KPEntry]) -> KPGroup {
            KPGroup(id: KDBXParser.nullUUID, name: "Root", groups: [KPGroup(id: rootID, name: name, groups: [
                KPGroup(id: homeID, name: "Home / Network", entries: home), KPGroup(id: shopID, name: "Finance", entries: finance),
            ])])
        }
        func entry(_ id: UUID = UUID(), _ title: String, _ modified: TimeInterval, moved: TimeInterval = 0) -> KPEntry {
            KPEntry(id: id, title: title, lastModificationTime: Date(timeIntervalSince1970: 1_700_000_000 + modified),
                    locationChanged: Date(timeIntervalSince1970: 1_700_000_000 + moved))
        }
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: tree(name: "Personal", home: [entry(routerID, "Old Router", 0), entry(movedID, "Example Shop", 0)],
                       finance: [entry(shopID, "Example Bank", 0)]), key: key, bundle: bundle)
        defer { session.lockRequest(force: true) }
        let fixture = try KDBXTestFixture.test.parse(in: bundle, sessionKey: key)
        func copy(_ root: KPGroup, password: String) throws -> Data {
            var meta = KPMeta()
            meta.deletedObjects = [KPDeletedObject(uuid: routerID, deletionTime: Date(timeIntervalSince1970: 1_700_000_500))]
            return try KDBXWriter.write(rootGroup: root, meta: meta, compositeKey: KDBXCrypto.compositeKey(password: password, keyFileData: nil),
                                        header: fixture.header, sessionKey: key, kdfPolicy: .mainApp)
        }
        let other = tree(name: "Personal", home: [entry(title: "Example Mail")],
                         finance: [entry(shopID, "Example Bank", 100), entry(movedID, "Example Shop", 0, moved: 100), entry(title: "Travel Card")])
        func entry(title: String) -> KPEntry { entry(UUID(), title, 50) }
        func model(_ data: Data?) async -> FileMergeViewModel {
            let model = FileMergeViewModel(session: session, readFile: { _, _ in data ?? Data() })
            if data != nil { await model.loadFile(at: URL(fileURLWithPath: "/Vault-laptop.kdbx")) }
            return model
        }
        func screen(_ model: FileMergeViewModel) -> AnyView { AnyView(NavigationStack { FileMergeView(session: session, model: model) }) }

        let review = await model(try copy(other, password: KDBXTestFixture.test.password))
        XCTAssertEqual(review.changes?.removed.count, 1)
        var outrun = entry(shopID, "Example Bank", 100)
        outrun.history = (1...10).map { entry(shopID, "Example Bank", 50 + Double($0)) }
        let notKept = await model(try copy(tree(name: "Personal", home: [entry(movedID, "Example Shop", 0)], finance: [outrun]),
                                           password: KDBXTestFixture.test.password))
        XCTAssertEqual(notKept.changes?.notKept.count, 1)
        let needsKey = await model(try copy(other, password: "another password"))
        needsKey.password = "wrong"
        await needsKey.openWithKey()
        let refused = await model(try KDBXTestFixture.test.data(in: bundle))
        try renderScreens([("Choose", screen(await model(nil))), ("Other key", screen(needsKey)),
                           ("Review", screen(review)), ("Refused", screen(refused)),
                           ("Version not kept", screen(notKept))], named: "file-merge")

        // Rendering took the screen down, which drops its review.
        let finished = await model(try copy(other, password: KDBXTestFixture.test.password))
        await finished.merge()
        XCTAssertEqual(finished.outcome, .saved)
        try renderScreens([("Finished", screen(finished))], named: "file-merge-finished")
    }

    // MARK: Entry merge

    func testEntrySelectionBar() async throws {
        let entries = ["Example", "Mail", "Router"].map { KPEntry(title: $0, username: "ada", tags: ["work"]) }
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: KPGroup(name: "Root", entries: entries), key: SymmetricKey(size: .bits256), bundle: Bundle(for: Self.self)
        )
        defer { session.lockRequest(force: true) }
        session.workspace.setEntrySelection([entries[0].id, entries[1].id])
        try renderScreens([("Two selected", AnyView(NavigationStack { TagEntriesView(tag: "work", viewModel: session) }))],
                          named: "entry-selection-bar")
    }

    func testEntryMerge() async throws {
        let key = SymmetricKey(size: .bits256)
        func entry(_ title: String, _ username: String, _ password: String, url: String = "", notes: String = "",
                   fields: [String: String] = [:], isPasskey: Bool = false) throws -> KPEntry {
            var customFields = fields
            if isPasskey {
                customFields[PasskeyCredential.credentialIDKey] = "credential"
                customFields[PasskeyCredential.relyingPartyKey] = "example.com"
                customFields[PasskeyCredential.usernameKey] = "ada"
                customFields[PasskeyCredential.userHandleKey] = "handle"
            }
            return KPEntry(title: title, username: username, password: try EncryptedValue.encrypt(password, using: key), url: url,
                           notes: notes, tags: isPasskey ? ["work"] : [], customFields: customFields,
                           passkeyPrivateKey: isPasskey ? try EncryptedValue.encrypt("pem", using: key) : nil,
                           totpConfig: TOTPConfig(secret: try EncryptedValue.encrypt(isPasskey ? "JBSWY3DPEHPK3PXP" : "GEZDGNBVGY3TQOJQ", using: key)),
                           lastModificationTime: Date(timeIntervalSince1970: 1_700_000_000))
        }
        let source = try entry("Example Passkey", "ada", "correct-Horse-battery-staple-42", url: "https://login.example.com", notes: "Note",
                               fields: ["PIN": "4821"], isPasskey: true)
        let target = try entry("Example", "ada@example.com", "another-Horse-battery", url: "https://example.com")
        let root = KPGroup(name: "Root", groups: [
            KPGroup(name: "Work", entries: [source, target]),
            KPGroup(name: "Personal", entries: [try entry("Example Bank", "ada", "1", url: "https://bank.test"), try entry("", "", "")]),
        ])
        let harness = SecretAccessGateHarness(gracePeriod: .fiveMinutes)
        let session = try await TestDatabaseSupport.makeUnlockedSession(
            root: root, key: key, secretAccess: harness.gate, bundle: Bundle(for: Self.self)
        )
        defer { withExtendedLifetime(harness) { session.lockRequest(force: true) } }
        let concealed = EntryMergeViewModel(sourceID: source.id, session: session)
        concealed.pickedID = target.id
        let revealed = EntryMergeViewModel(sourceID: source.id, session: session)
        revealed.pickedID = target.id
        revealed.choose(.source, for: .password)
        await revealed.toggleProtectedValues()?.value
        XCTAssertTrue(revealed.showsProtectedValues)
        let choosing = EntryMergeViewModel(sourceID: source.id, session: session)
        await choosing.loadTargets()
        try renderScreens([
            ("Choose entry", AnyView(EntryMergeView(model: choosing, onFinished: {}))),
            ("Review", AnyView(NavigationStack { EntryMergeReview(model: concealed) })),
            ("Review, revealed", AnyView(NavigationStack { EntryMergeReview(model: revealed) })),
        ], named: "entry-merge")
    }

    /// Whole screens need a real window: `ImageRenderer` draws Form, Toggle,
    /// Slider and Picker as placeholders.
    private func renderScreens(_ states: [(String, AnyView)], named name: String) throws {
        let columns: [(size: CGSize, type: DynamicTypeSize)] = [
            (CGSize(width: 375, height: 1800), .large),
            (CGSize(width: 440, height: 1800), .large),
            (CGSize(width: 440, height: 2400), .accessibility2),
        ]
        let scene = try XCTUnwrap(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first,
            "The test host has no window scene"
        )
        for (stateIndex, state) in states.enumerated() {
            var shots: [UIImage] = []
            for column in columns {
                let window = UIWindow(windowScene: scene)
                window.frame = CGRect(origin: .zero, size: column.size)
                window.windowLevel = .alert + 1
                window.rootViewController = UIHostingController(
                    rootView: state.1
                        .dynamicTypeSize(column.type)
                        .environment(\.locale, Locale(identifier: language))
                )
                window.isHidden = false
                RunLoop.main.run(until: Date().addingTimeInterval(1.0))
                let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                    window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
                }
                window.isHidden = true
                shots.append(image)
            }
            let gap: CGFloat = 24
            let width = columns.reduce(0) { $0 + $1.size.width } + gap * CGFloat(columns.count - 1)
            let height = columns.map(\.size.height).max() ?? 0
            let format = UIGraphicsImageRendererFormat()
            format.scale = 2
            let sheet = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
                UIColor.darkGray.setFill()
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                var x: CGFloat = 0
                for (index, shot) in shots.enumerated() {
                    shot.draw(at: CGPoint(x: x, y: 0))
                    x += columns[index].size.width + gap
                }
            }
            let data = try XCTUnwrap(sheet.pngData())
            let suffix = states.count > 1 ? "-\(stateIndex + 1)" : ""
            try data.write(to: outputDirectory.appendingPathComponent("\(name)\(suffix).png"))
            print("render \(name)\(suffix): \(state.0)")
        }
    }

    // MARK: Rendering

    private struct RenderedState {
        let caption: String
        var card = true
        let content: AnyView

        init(caption: String, card: Bool = true, @ViewBuilder content: () -> some View) {
            self.caption = caption
            self.card = card
            self.content = AnyView(content())
        }
    }

    /// One column per width and text size, every state stacked in each.
    private func render(_ states: [RenderedState], named name: String) throws {
        let columns: [(width: CGFloat, size: DynamicTypeSize, label: String)] = [
            (375, .large, "375pt · default text"),
            (440, .large, "440pt · default text"),
            (440, .accessibility2, "440pt · AX2 text"),
        ]
        let language: String = language
        let locale = Locale(identifier: language)
        let sheet = HStack(alignment: .top, spacing: 24) {
            ForEach(columns.indices, id: \.self) { index in
                let column = columns[index]
                VStack(alignment: .leading, spacing: 12) {
                    Text(verbatim: "\(language) · \(column.label)")
                        .font(.system(size: 13, weight: .semibold).monospaced())
                        .foregroundStyle(.secondary)
                    ForEach(states.indices, id: \.self) { stateIndex in
                        let state = states[stateIndex]
                        VStack(alignment: .leading, spacing: 4) {
                            Text(verbatim: state.caption)
                                .font(.system(size: 11).monospaced())
                                .foregroundStyle(.secondary)
                            Group {
                                if state.card {
                                    state.content
                                        .padding(.horizontal, Theme.Spacing.side)
                                        .padding(.vertical, 11)
                                        .background(Theme.card, in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                                } else {
                                    state.content
                                }
                            }
                            .dynamicTypeSize(column.size)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .frame(width: column.width, alignment: .topLeading)
            }
        }
        .padding(.vertical, 16)
        .background(Color(.systemGroupedBackground))
        .environment(\.locale, locale)
        .tint(Color.accentColor)

        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.uiImage, "Rendering \(name) produced no image")
        let data = try XCTUnwrap(image.pngData())
        try data.write(to: outputDirectory.appendingPathComponent("\(name).png"))
    }

    // MARK: Fixtures

    private func reference(
        _ name: String,
        isQuickLaunch: Bool = false,
        isReadOnly: Bool = false,
        lastOpenedAt: Date? = nil,
        provider: CloudProviderKind? = nil,
        lastSyncedAt: Date? = nil
    ) -> DatabaseReference {
        let filename = "\(name).kdbx"
        var reference = DatabaseReference(
            id: UUID(),
            nickname: name == "Personal" ? nil : name,
            filename: name == "Personal" ? "Passwords.kdbx" : filename,
            bookmarkData: nil,
            keyFileBookmarkData: nil,
            keyFileFilename: nil,
            isQuickLaunch: isQuickLaunch,
            lastOpenedAt: lastOpenedAt,
            addedAt: Date(timeIntervalSince1970: 0),
            colorTag: nil,
            legacyKeychainFilename: nil,
            source: provider.map {
                .cloud(
                    CloudSyncMetadata(
                        provider: $0.rawValue,
                        accountId: "account",
                        fileId: "/\(filename)",
                        displayPath: "/\(filename)",
                        remoteContentHash: nil,
                        remoteModifiedAt: nil,
                        lastSyncedAt: lastSyncedAt,
                        lastSyncIssue: nil
                    )
                )
            } ?? .local
        )
        reference.isReadOnly = isReadOnly
        return reference
    }

    /// `cloud` is the row's cloud warning; nil for a healthy cloud row.
    private func status(
        pending: Int = 0,
        conflicts: Int = 0,
        accessIssue: Bool = false,
        documentsFileMissing: Bool = false,
        cloud: String?? = .none
    ) -> DatabaseRowStatus {
        DatabaseRowStatus(
            hasStoredKey: false,
            hasAccessIssue: accessIssue,
            cloudState: cloud.map {
                CloudRowState(providerName: "", isConnected: true, warningText: $0, displayPath: "", accountLabel: "")
            },
            pendingUploadCount: pending,
            pendingUploadConflictCount: conflicts,
            isDocumentsFileMissing: documentsFileMissing
        )
    }
}

private extension CloudSyncMetadata {
    /// The real stale-sync wording, from a sync two days old.
    static var staleWarning: String? {
        CloudSyncMetadata(
            provider: CloudProviderKind.dropbox.rawValue,
            accountId: "",
            fileId: "",
            displayPath: "",
            remoteContentHash: nil,
            remoteModifiedAt: nil,
            lastSyncedAt: .now.addingTimeInterval(-2 * 86_400),
            lastSyncIssue: nil
        ).warningText(isAuthenticated: true)
    }
}

private struct RenderCertificateManager: WebDAVClientCertificateManaging, WebDAVConnecting {
    let details: WebDAVClientCertificateDetails?

    func connect(_ configuration: WebDAVConnectionConfiguration) async throws -> CloudAccount {
        throw CloudProviderError.authenticationCancelled
    }

    func clientCertificateDetails(accountId: String) async throws -> WebDAVClientCertificateDetails? { details }
    func setClientCertificate(_ certificate: WebDAVClientCertificate, accountId: String) async throws {}
    func removeClientCertificate(accountId: String) async throws {}
}
#endif
