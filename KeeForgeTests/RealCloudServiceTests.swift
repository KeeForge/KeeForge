#if os(iOS)
import AuthenticationServices
import XCTest
@testable import KeeForge

/// The everyday steps against the real Dropbox and OneDrive, with the account signed in to KeeForge on the
/// simulator `scripts/release-tour/real-services.sh` keeps. Stand-ins cannot show an expired sign-in or a
/// service that changed. Skipped unless that script runs it; the rehearsal always runs.
///
/// It is somebody's own account, so `ReleaseCheckFolder` refuses everything but the one file each run creates,
/// under a new name, in one folder. It never lists, reads or writes anything else.
@MainActor
final class RealCloudServiceTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        await reset()
    }

    override func tearDown() async throws {
        await reset()
        try await super.tearDown()
    }

    /// Only the redirected test container; the signed-in accounts live outside it.
    private func reset() async {
        await resetCredentialIdentityStoreState()
        DatabaseListStore.clearAll()
        await resetCredentialIdentityStoreState()
    }

    // To add a service: one test here, and its name in real-services.sh.
    func testDropbox() async throws { try await checkSignedInAccount(.dropbox, DropboxCloudProvider.shared) }
    func testOneDrive() async throws { try await checkSignedInAccount(.oneDrive, OneDriveCloudProvider.shared) }

    /// The same steps with no account, so a mistake in them shows before a release.
    func testRehearsalOnAStandIn() async throws {
        let empty = WebDAVStandIn(bytes: nil)
        try await everydaySteps(on: .webDAV, account: empty.accountID, empty.provider)
    }

    private func checkSignedInAccount(_ kind: CloudProviderKind, _ provider: CloudProvider) async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["KEEFORGE_REAL_SERVICES"] == "1",
                          "Uses real accounts; run scripts/release-tour/real-services.sh")
        let account = try signedInAccount(kind)
        guard provider.isAuthenticated(accountId: account) else {
            throw SetupError("\(kind.displayName) is signed out: run real-services.sh sign-in")
        }
        try await everydaySteps(on: kind, account: account, provider)
    }

    private func everydaySteps(on kind: CloudProviderKind, account: String, _ provider: CloudProvider) async throws {
        let folder = ReleaseCheckFolder(provider)
        let service = RealService(kind: kind, accountID: account, fileID: folder.path, provider: folder)
        let bytes = try CloudTestDevice.quickToOpenDatabase()

        // Create, and refuse to create over it.
        _ = try await folder.createFile(accountId: account, path: folder.path, data: bytes, progress: { _ in })
        report(kind, "created \(folder.path)")
        do {
            _ = try await folder.createFile(accountId: account, path: folder.path, data: Data("replaced".utf8), progress: { _ in })
            XCTFail("\(kind.displayName) created a file over an existing one")
        } catch { XCTAssertTrue(String(describing: error).contains("conflict"), "creating over a file failed with \(error)") }

        let device = try CloudTestDevice(service: service)
        await device.unlock()
        guard device.session.state == .unlocked else { return }
        XCTAssertEqual(device.session.cloudSyncBannerText, nil)
        report(kind, "added and unlocked")

        try await device.expectASaveReachesTheService("Everyday Edit")
        report(kind, "an edit reached the service")

        device.session.lock()
        try await device.saveOnAnotherDevice("Everyday Elsewhere")
        await device.unlock()
        XCTAssertTrue(device.openTitles.isSuperset(of: ["Everyday Edit", "Everyday Elsewhere"]), "reopening lists \(device.openTitles)")
        report(kind, "another device's change showed after reopening")

        device.session.lock()
        device.transfers.setOffline(true)
        await device.unlock()
        try await device.add("Everyday Offline")
        _ = await device.uploadWaitingChanges()
        XCTAssertFalse(try PendingUploadQueue.readJournal(for: device.id).isEmpty, "the offline save is not queued")
        device.transfers.setOffline(false)
        let sent = await device.uploadWaitingChanges()
        XCTAssertEqual(sent.drainedDatabaseIDs, [device.id], String(describing: sent.userIssue))
        let titles = try await device.serviceTitles()
        XCTAssertTrue(titles.isSuperset(of: ["Everyday Edit", "Everyday Elsewhere", "Everyday Offline"]), "the service has \(titles)")
        report(kind, "opened and saved offline, then uploaded")

        // The service itself has to refuse a stale revision; stand-ins only imitate that.
        device.refreshList()
        try await device.add("Everyday Mine")
        let upload = await device.startHeldUpload()
        try await device.saveOnAnotherDevice("Everyday Theirs")
        let refused = await upload.release()
        XCTAssertTrue(refused.drainedDatabaseIDs.isEmpty, "a refused upload was reported as sent")
        let kept = try await device.serviceTitles()
        XCTAssertTrue(kept.contains("Everyday Theirs"), "the other device's change was overwritten")
        XCTAssertTrue(try device.deviceTitles().contains("Everyday Mine"), "this device's change was lost")
        report(kind, "a change made elsewhere during an upload was not overwritten")
        device.session.lock()
    }

    private func report(_ kind: CloudProviderKind, _ step: String) { print("REAL|\(kind.displayName)|\(step)") }

    /// The app's own account list. The tests' redirected one is empty.
    private func signedInAccount(_ kind: CloudProviderKind) throws -> String {
        let data = UserDefaults(suiteName: AppGroupContainer.identifier)?.data(forKey: "KeeForge.cloudAccounts")
        let accounts = try data.map { try JSONDecoder().decode([CloudAccount].self, from: $0) } ?? []
        let matching = accounts.filter { $0.provider == kind.rawValue }
        guard matching.count == 1 else {
            throw SetupError("\(matching.count) \(kind.displayName) accounts on this simulator; exactly one must be signed in: run real-services.sh sign-in")
        }
        return matching[0].id
    }

    private struct SetupError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }
}

private struct RealService: CloudService {
    let kind: CloudProviderKind
    let accountID: String
    let fileID: String
    let provider: CloudProvider
}

/// The provider, limited to one file this run created. Any other path fails before a request is made.
final class ReleaseCheckFolder: CloudProvider, @unchecked Sendable {
    static let folder = "/KeeForge release check"
    struct OutsideTheFolder: Error { let path: String? }

    let path: String
    private let base: CloudProvider
    private let lock = NSLock()
    private var created = false

    init(_ base: CloudProvider, now: Date = .now) {
        self.base = base
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        path = "\(Self.folder)/check-\(stamp.string(from: now)).kdbx"
    }

    private func requireOwnFile(_ requested: String?) throws {
        guard requested == path, lock.withLock({ created }) else { throw OutsideTheFolder(path: requested) }
    }

    var id: String { base.id }
    var displayName: String { base.displayName }
    var iconName: String { base.iconName }
    var metadataProbeTransfersContent: Bool { base.metadataProbeTransfersContent }

    @MainActor
    func authenticate(from anchor: ASPresentationAnchor) async throws -> CloudAccount { throw CloudProviderError.authenticationCancelled }
    func isAuthenticated(accountId: String) -> Bool { base.isAuthenticated(accountId: accountId) }
    func signOut(accountId: String) {}

    func listFiles(accountId: String, path: String?, query: String?, includesAllFiles: Bool) async throws -> [CloudFile] {
        throw OutsideTheFolder(path: path)
    }

    func createFile(accountId: String, path: String, data: Data,
                    progress: @escaping @Sendable (Double) -> Void) async throws -> CloudCreatedFile {
        guard path == self.path else { throw OutsideTheFolder(path: path) }
        let file = try await base.createFile(accountId: accountId, path: path, data: data, progress: progress)
        lock.withLock { created = true }
        return file
    }

    func download(accountId: String, fileId: String, to localURL: URL,
                  progress: @escaping @Sendable (Double) -> Void) async throws -> CloudFileMetadata? {
        try requireOwnFile(fileId)
        return try await base.download(accountId: accountId, fileId: fileId, to: localURL, progress: progress)
    }

    func getMetadata(accountId: String, fileId: String) async throws -> CloudFileMetadata {
        try requireOwnFile(fileId)
        return try await base.getMetadata(accountId: accountId, fileId: fileId)
    }

    func writeGuarantee(expectedRev: String?, byteCount: Int) -> CloudWriteGuarantee {
        base.writeGuarantee(expectedRev: expectedRev, byteCount: byteCount)
    }
    func revisionIdentifiesContent(_ revision: String?) -> Bool { base.revisionIdentifiesContent(revision) }

    func upload(accountId: String, fileId: String, data: Data, expectedRev: String?,
                progress: @escaping @Sendable (Double) -> Void) async throws -> CloudFileMetadata {
        try requireOwnFile(fileId)
        return try await base.upload(accountId: accountId, fileId: fileId, data: data, expectedRev: expectedRev, progress: progress)
    }
}

/// The limit itself, checked on every run of the unit tests with a stand-in behind it.
final class ReleaseCheckFolderTests: XCTestCase {
    func testOnlyTheFileThisRunCreatedCanBeReached() async throws {
        let bytes = Data("somebody's own file".utf8)
        let standIn = WebDAVStandIn(bytes: bytes)
        let folder = ReleaseCheckFolder(standIn.provider)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // Before creating it, even its own name is somebody else's file.
        for path in ["/vault.kdbx", "/KeeForge release check/other.kdbx", folder.path] {
            await assertRefused { _ = try await folder.getMetadata(accountId: "a", fileId: path) }
            await assertRefused { _ = try await folder.download(accountId: "a", fileId: path, to: destination, progress: { _ in }) }
            await assertRefused { _ = try await folder.upload(accountId: "a", fileId: path, data: Data("x".utf8), expectedRev: nil, progress: { _ in }) }
        }
        await assertRefused { _ = try await folder.createFile(accountId: "a", path: "/vault.kdbx", data: Data("x".utf8), progress: { _ in }) }
        for path in [nil, "/", ReleaseCheckFolder.folder] {
            await assertRefused { _ = try await folder.listFiles(accountId: "a", path: path, query: nil, includesAllFiles: false) }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        _ = try await standIn.provider.download(accountId: "a", fileId: standIn.fileID, to: destination, progress: { _ in })
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
    }

    private func assertRefused(_ operation: () async throws -> Void, line: UInt = #line) async {
        do {
            try await operation()
            XCTFail("reached a file outside this run's own", line: line)
        } catch { XCTAssertTrue(error is ReleaseCheckFolder.OutsideTheFolder, "\(error)", line: line) }
    }
}
#endif
