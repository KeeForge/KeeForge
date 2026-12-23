import AuthenticationServices
import Foundation
import XCTest
import KDBXKit
@testable import KeeForge

final class CloudSyncCoordinatorTests: XCTestCase {
    override func setUp() {
        super.setUp()
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
    }

    override func tearDown() {
        DatabaseListStore.clearAll()
        CloudAccountStore.clearAll()
        SharedVaultStore.clearBookmark()
        super.tearDown()
    }

    // MARK: - Download-reported revision (L1)

    func testSyncRecordsRevisionReportedByTheDownloadItself() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(
                modifiedDate: Date(timeIntervalSince1970: 200),
                contentHash: "hash-before-download",
                size: 128,
                rev: "rev-before-download"
            )
        )
        // Someone else writes between the metadata probe and the transfer, so
        // the bytes that arrive belong to a later revision than the one the
        // probe reported. Recording the probe's revision would file these
        // bytes under a revision they never had.
        provider.downloadedMetadata = CloudFileMetadata(
            modifiedDate: Date(timeIntervalSince1970: 300),
            contentHash: "hash-of-downloaded-bytes",
            size: 256,
            rev: "rev-of-downloaded-bytes"
        )
        provider.downloadedData = Data("bytes-from-a-later-revision".utf8)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .downloaded)
        XCTAssertEqual(resolution.reference.cloudSyncMetadata?.remoteRev, "rev-of-downloaded-bytes")
        XCTAssertEqual(resolution.reference.cloudSyncMetadata?.remoteContentHash, "hash-of-downloaded-bytes")
        XCTAssertEqual(
            resolution.reference.cloudSyncMetadata?.remoteModifiedAt,
            Date(timeIntervalSince1970: 300)
        )
    }

    func testSyncKeepsOnlyTheRevisionReadBeforeATransferThatReportsNothing() async throws {
        let provider = MockCloudProvider()
        provider.metadataResult = .success(remoteMetadata(rev: "rev-B", hash: "hash-B"))
        provider.downloadedMetadata = nil
        provider.downloadedData = Data("fresh-cloud-copy".utf8)

        let first = try await sync(makeCloudReference(remoteContentHash: "old-hash", remoteModifiedAt: nil), provider)
        XCTAssertEqual(first.status, .downloaded)
        XCTAssertEqual(first.reference.cloudSyncMetadata?.remoteRev, "rev-B")
        XCTAssertNil(first.reference.cloudSyncMetadata?.remoteContentHash)

        let second = try await sync(first.reference, provider)
        XCTAssertEqual(second.status, .current, "An unchanged file must not be transferred again.")
        XCTAssertEqual(provider.downloadCallCount, 1)
    }

    func testSyncDownloadsAgainAfterAWriteDuringATransferThatReportsNothing() async throws {
        let provider = MockCloudProvider()
        provider.metadataResult = .success(remoteMetadata(rev: "rev-B", hash: "hash-B"))
        provider.downloadedMetadata = nil
        provider.downloadedData = Data("bytes of rev-C".utf8)
        // The other client puts rev-B's content back afterwards, so the hash repeats but the revision does not.
        provider.duringDownload = { provider.metadataResult = .success(self.remoteMetadata(rev: "rev-D", hash: "hash-B")) }

        let first = try await sync(makeCloudReference(remoteContentHash: nil, remoteModifiedAt: nil), provider)
        XCTAssertEqual(first.data, Data("bytes of rev-C".utf8))
        provider.downloadedData = Data("bytes of rev-B".utf8)
        let second = try await sync(first.reference, provider)

        XCTAssertEqual(second.status, .downloaded)
        XCTAssertEqual(second.data, Data("bytes of rev-B".utf8))
    }

    func testSyncClearsValidatorsWhenNeitherTheTransferNorTheRevisionIdentifiesTheBytes() async throws {
        let provider = MockCloudProvider()
        provider.revisionIsContentIdentity = false
        provider.metadataResult = .success(remoteMetadata(rev: #"W/"weak""#, hash: "hash-B"))
        provider.downloadedMetadata = nil

        let resolution = try await sync(makeCloudReference(remoteContentHash: "old-hash", remoteModifiedAt: nil), provider)

        XCTAssertNil(resolution.reference.cloudSyncMetadata?.remoteRev)
        XCTAssertNil(resolution.reference.cloudSyncMetadata?.remoteContentHash)
    }

    /// A save based on bytes newer than the kept revision compares bytes, and never overwrites a later edit.
    func testSaveAfterAWriteDuringTheDownloadComparesBytes() async throws {
        for editedAgain in [false, true] {
            DatabaseListStore.clearAll()
            let context = try makeDeliveryContext(hash: nil, revision: "rev-before-transfer")
            let transport = CloudJournalTransport(remote: editedAgain ? Data("a later edit".utf8) : nil, revision: "rev-after-transfer")
            var environment = context.environment(transport: transport)
            environment.revisionIdentifiesContent = { _, revision in revision != nil }

            let result = try await CloudDatabaseSaver.deliver(context.stored, reference: context.reference, environment: environment)

            XCTAssertEqual(transport.effects.downloads, 1)
            if editedAgain {
                guard case .conflict? = result else { return XCTFail("Expected a conflict") }
                XCTAssertTrue(transport.effects.uploads.isEmpty)
            } else {
                guard case .saved? = result else { return XCTFail("Expected a save") }
                XCTAssertEqual(transport.effects.uploads, [.init(bytes: context.payload, revision: "rev-after-transfer")])
            }
        }
    }

    private func remoteMetadata(rev: String, hash: String) -> CloudFileMetadata {
        CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: hash, size: 16, rev: rev)
    }

    /// Stores what the sync learned, as the app does; the next sync reads the stored reference, not the one passed in.
    private func sync(_ reference: DatabaseReference, _ provider: MockCloudProvider) async throws -> CloudSyncResolution {
        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference, providerResolver: { _ in provider }
        )
        DatabaseListStore.testUpsert(resolution.reference)
        return resolution
    }

    func testSyncDownloadsWhenMatchingRevisionDoesNotIdentifyContent() async throws {
        let weakETag = #"W/"shared""#
        var reference = makeCloudReference(remoteContentHash: nil, remoteModifiedAt: nil)
        reference.updateCloudSyncMetadata { $0.remoteRev = weakETag }
        try DatabaseListStore.cacheDatabaseCopy(Data("stale-cache".utf8), for: reference)
        let provider = MockCloudProvider()
        provider.revisionIsContentIdentity = false
        let observed = CloudFileMetadata(modifiedDate: .now, contentHash: nil, size: 11, rev: weakETag)
        provider.metadataResult = .success(observed)
        provider.downloadedMetadata = observed
        provider.downloadedData = Data("fresh-cache".utf8)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .downloaded)
        XCTAssertEqual(provider.downloadCallCount, 1)
        XCTAssertEqual(try Data(contentsOf: resolution.localURL), provider.downloadedData)
    }

    // MARK: - Cache replacement (M12)

    /// The coordinated replace stages the bytes beside the cache and pins the
    /// superseded copy with a hard link, so both have to be cleaned up. The
    /// crash-window property the replace exists for is structural and not
    /// observable from a test; this pins the parts that are.
    func testSyncReplacingAnExistingCacheLandsNewBytesAndLeavesNoStrayFiles() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("stale-cache".utf8), for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(
                modifiedDate: Date(timeIntervalSince1970: 200),
                contentHash: "new-hash",
                size: 128
            )
        )
        provider.downloadedData = Data("fresh-cloud-copy".utf8)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.data, Data("fresh-cloud-copy".utf8))
        XCTAssertEqual(try Data(contentsOf: cacheURL), Data("fresh-cloud-copy".utf8))
        let strays = try FileManager.default.contentsOfDirectory(
            atPath: cacheURL.deletingLastPathComponent().path
        )
        XCTAssertEqual(strays, [cacheURL.lastPathComponent], "The pin and the staged download must both be cleaned up.")
        XCTAssertEqual(backupContents(for: reference), [])
    }

    /// A save can land in the cache while the download is in flight (an app
    /// save's journal delivery, an AutoFill save). Its bytes are
    /// newer than the ones arriving, so the download must not replace them:
    /// the next sync would then see the save's revision, trust the cache, and
    /// hand back the pre-save bytes.
    func testSyncDownloadDoesNotRevertACacheWrittenDuringTheTransfer() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("opened-bytes".utf8), for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let savedBytes = Data("saved-during-download".utf8)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "new-hash", size: 128)
        )
        provider.downloadedData = Data("pre-save-remote-bytes".utf8)
        provider.duringDownload = {
            try DatabaseListStore.cacheDatabaseCopy(savedBytes, for: reference)
        }

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(try Data(contentsOf: cacheURL), savedBytes, "The saved bytes must survive the download.")
        XCTAssertEqual(resolution.data, savedBytes)
        guard case .cachedWithError = resolution.status else {
            XCTFail("A superseded download must not report the cache as synced; got \(resolution.status)")
            return
        }
        XCTAssertEqual(resolution.reference.cloudSyncMetadata?.remoteContentHash, "old-hash")
        let strays = try FileManager.default.contentsOfDirectory(
            atPath: cacheURL.deletingLastPathComponent().path
        )
        XCTAssertEqual(strays, [cacheURL.lastPathComponent], "The pin and the staged download must both be cleaned up.")
        XCTAssertEqual(backupContents(for: reference), [])
    }

    /// Same window on a first download: a cache that appears while the
    /// transfer runs was written by someone else and is kept. With no cache
    /// at the start there was nothing to fall back to, so the sync fails.
    func testFirstDownloadDoesNotReplaceACacheCreatedDuringTheTransfer() async throws {
        let reference = makeCloudReference(remoteContentHash: nil, remoteModifiedAt: nil)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        // Cloud caches are keyed by remote path, not reference id, so an
        // earlier test's copy would otherwise stand in.
        try? FileManager.default.removeItem(at: cacheURL)
        let savedBytes = Data("saved-during-download".utf8)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "new-hash", size: 128)
        )
        provider.downloadedData = Data("pre-save-remote-bytes".utf8)
        provider.duringDownload = {
            try DatabaseListStore.cacheDatabaseCopy(savedBytes, for: reference)
        }

        do {
            _ = try await CloudSyncCoordinator.syncIfNeededForOpen(
                reference: reference,
                providerResolver: { _ in provider }
            )
            XCTFail("A superseded first download must not report success")
        } catch {
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }

        XCTAssertEqual(try Data(contentsOf: cacheURL), savedBytes)
    }

    /// Returning to the app starts a background refresh while Sync Now or an
    /// unlock syncs the same database. Both download; the second must not
    /// read the first one's publish as a concurrent save and fail.
    func testOverlappingSyncDownsOfOneDatabaseBothSucceed() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("stale-cache".utf8), for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "new-hash", size: 128)
        )
        provider.downloadDelay = .milliseconds(200)
        provider.downloadedData = Data("fresh-cloud-copy".utf8)

        async let first = CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )
        async let second = CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )
        let resolutions = try await [first, second]

        for resolution in resolutions {
            XCTAssertEqual(resolution.status, .downloaded)
            XCTAssertEqual(resolution.data, Data("fresh-cloud-copy".utf8))
            XCTAssertNil(resolution.reference.cloudSyncMetadata?.lastSyncIssue)
        }
        XCTAssertEqual(try Data(contentsOf: cacheURL), Data("fresh-cloud-copy".utf8))
        let strays = try FileManager.default.contentsOfDirectory(
            atPath: cacheURL.deletingLastPathComponent().path
        )
        XCTAssertEqual(strays, [cacheURL.lastPathComponent], "Both syncs' pins and staged downloads must be cleaned up.")
    }

    /// An AutoFill save lands while the first sync downloads and the second
    /// waits for it. The first refuses to revert the save; the second must
    /// not pin the save's bytes after its wait and replace them either.
    func testQueuedSyncDownDoesNotReplaceASaveThatLandedWhileItWaited() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("opened-bytes".utf8), for: reference)
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let savedBytes = Data("autofill-save".utf8)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "new-hash", size: 128)
        )
        provider.downloadDelay = .milliseconds(200)
        provider.downloadedData = Data("remote-bytes".utf8)
        provider.duringDownload = { [provider] in
            if provider.downloadCallCount == 1 {
                try DatabaseListStore.cacheDatabaseCopy(savedBytes, for: reference)
            }
        }

        async let first = CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )
        async let second = CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )
        let resolutions = try await [first, second]

        XCTAssertEqual(try Data(contentsOf: cacheURL), savedBytes, "The save must survive both syncs.")
        for resolution in resolutions {
            XCTAssertEqual(resolution.data, savedBytes)
            guard case .cachedWithError = resolution.status else {
                XCTFail("A sync that kept the save must not report the cache as synced; got \(resolution.status)")
                continue
            }
            XCTAssertEqual(resolution.reference.cloudSyncMetadata?.remoteContentHash, "old-hash")
        }
    }

    /// A queued sync whose task is cancelled, such as an unlock prefetch after
    /// a cancelled biometric prompt, leaves the queue at once and never
    /// downloads; otherwise it would transfer the whole file later while every
    /// newer sync waited behind it.
    func testCancelledQueuedSyncDownLeavesTheQueueWithoutDownloading() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("stale-cache".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "new-hash", size: 128)
        )
        provider.downloadDelay = .milliseconds(600)
        provider.downloadedData = Data("fresh-cloud-copy".utf8)

        let first = Task {
            try await CloudSyncCoordinator.syncIfNeededForOpen(reference: reference, providerResolver: { _ in provider })
        }
        try await Task.sleep(for: .milliseconds(150))
        let queued = Task {
            try await CloudSyncCoordinator.syncIfNeededForOpen(reference: reference, providerResolver: { _ in provider })
        }
        try await Task.sleep(for: .milliseconds(150))

        let clock = ContinuousClock()
        let cancelledAt = clock.now
        queued.cancel()
        let queuedResolution = try? await queued.value
        XCTAssertLessThan(clock.now - cancelledAt, .milliseconds(250), "A cancelled waiter must not wait out the running sync.")
        XCTAssertNotEqual(queuedResolution?.status, .downloaded)

        let firstResolution = try await first.value
        XCTAssertEqual(firstResolution.status, .downloaded)
        XCTAssertEqual(provider.downloadCallCount, 1, "The cancelled sync must not start a transfer.")
    }

    /// Each queued sync-down returns the bytes it downloaded, paired with the
    /// metadata that describes them, even when the next one replaces the
    /// cache right after it.
    func testOverlappingSyncDownsEachReturnTheirOwnDownload() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("stale-cache".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "hash-1", size: 128)
        )
        provider.downloadDelay = .milliseconds(100)
        provider.duringDownload = { [provider] in
            let call = provider.downloadCallCount
            provider.downloadedData = Data("remote-\(call)".utf8)
            provider.downloadedMetadata = CloudFileMetadata(
                modifiedDate: Date(timeIntervalSince1970: TimeInterval(200 + call)),
                contentHash: "hash-\(call)",
                size: 128
            )
        }

        async let first = CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )
        async let second = CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )
        let resolutions = try await [first, second]

        XCTAssertEqual(provider.downloadCallCount, 2)
        for resolution in resolutions {
            XCTAssertEqual(resolution.status, .downloaded)
            let hash = try XCTUnwrap(resolution.reference.cloudSyncMetadata?.remoteContentHash)
            XCTAssertEqual(resolution.data, Data(hash.replacingOccurrences(of: "hash", with: "remote").utf8))
        }
    }

    // MARK: - Coordinated cache replace (M12, direct)

    // `replaceCacheItem` is the conditional swap the whole M12 race defense
    // hangs on: publish the downloaded bytes only if the cache is still the
    // exact file (inode) the caller pinned. These exercise it directly, one
    // per cell of the pinned × destination-state matrix.

    func testReplaceCacheItemSwapsBytesWhenDestinationStillMatchesThePin() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("cache.kdbx", isDirectory: false)
        try Data("superseded-cache".utf8).write(to: destination)
        let pin = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try FileManager.default.linkItem(at: destination, to: pin)
        let replacement = directory.appendingPathComponent("staged-download", isDirectory: false)
        try Data("downloaded-bytes".utf8).write(to: replacement)

        try CloudSyncCoordinator.replaceCacheItem(
            at: destination,
            withItemAt: replacement,
            pinnedFileID: XCTUnwrap(CloudSyncCoordinator.fileID(at: pin))
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("downloaded-bytes".utf8))
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: replacement.path),
            "The swap must consume the staged copy."
        )
        XCTAssertEqual(
            try Data(contentsOf: pin),
            Data("superseded-cache".utf8),
            "The pin must keep holding the superseded bytes it hard-linked."
        )
    }

    func testReplaceCacheItemRefusesWhenDestinationWasSwappedAfterPinning() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("cache.kdbx", isDirectory: false)
        try Data("pinned-cache".utf8).write(to: destination)
        let pin = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try FileManager.default.linkItem(at: destination, to: pin)
        let pinnedFileID = try XCTUnwrap(CloudSyncCoordinator.fileID(at: pin))

        // A concurrent writer (an AutoFill save) replaces the cache between
        // the pin and the publish. The still-live pin keeps the pinned inode
        // allocated, so the new file cannot be assigned its identity.
        try FileManager.default.removeItem(at: destination)
        try Data("concurrent-autofill-save".utf8).write(to: destination)

        let replacement = directory.appendingPathComponent("staged-download", isDirectory: false)
        try Data("downloaded-bytes".utf8).write(to: replacement)

        XCTAssertThrowsError(
            try CloudSyncCoordinator.replaceCacheItem(
                at: destination,
                withItemAt: replacement,
                pinnedFileID: pinnedFileID
            )
        ) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        XCTAssertEqual(
            try Data(contentsOf: destination),
            Data("concurrent-autofill-save".utf8),
            "The concurrent writer's bytes must survive the refused replace."
        )
        XCTAssertEqual(
            try Data(contentsOf: replacement),
            Data("downloaded-bytes".utf8),
            "A refused replace leaves the staged copy for the caller's deferred cleanup."
        )
    }

    func testReplaceCacheItemInstallsIntoMissingDestinationWhenNothingWasPinned() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("cache.kdbx", isDirectory: false)
        let replacement = directory.appendingPathComponent("staged-download", isDirectory: false)
        try Data("first-download".utf8).write(to: replacement)

        try CloudSyncCoordinator.replaceCacheItem(
            at: destination,
            withItemAt: replacement,
            pinnedFileID: nil
        )

        XCTAssertEqual(try Data(contentsOf: destination), Data("first-download".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: replacement.path))
    }

    func testReplaceCacheItemRefusesWhenPinnedDestinationVanished() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("cache.kdbx", isDirectory: false)
        try Data("pinned-cache".utf8).write(to: destination)
        let pin = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try FileManager.default.linkItem(at: destination, to: pin)
        let pinnedFileID = try XCTUnwrap(CloudSyncCoordinator.fileID(at: pin))

        // A concurrent writer deleted the cache outright after the pin.
        try FileManager.default.removeItem(at: destination)

        let replacement = directory.appendingPathComponent("staged-download", isDirectory: false)
        try Data("downloaded-bytes".utf8).write(to: replacement)

        XCTAssertThrowsError(
            try CloudSyncCoordinator.replaceCacheItem(
                at: destination,
                withItemAt: replacement,
                pinnedFileID: pinnedFileID
            )
        ) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileNoSuchFile)
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: destination.path),
            "The refused replace must not install anything at the vanished destination."
        )
        XCTAssertEqual(try Data(contentsOf: replacement), Data("downloaded-bytes".utf8))
    }

    func testReplaceCacheItemRefusesWhenDestinationAppearedAfterPinningFoundNone() throws {
        let directory = try makeScratchDirectory()
        let destination = directory.appendingPathComponent("cache.kdbx", isDirectory: false)
        // The caller found no cache to pin, but a concurrent writer created
        // one before the publish.
        try Data("concurrent-first-write".utf8).write(to: destination)
        let replacement = directory.appendingPathComponent("staged-download", isDirectory: false)
        try Data("downloaded-bytes".utf8).write(to: replacement)

        XCTAssertThrowsError(
            try CloudSyncCoordinator.replaceCacheItem(
                at: destination,
                withItemAt: replacement,
                pinnedFileID: nil
            )
        ) { error in
            XCTAssertEqual((error as? CocoaError)?.code, .fileWriteFileExists)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("concurrent-first-write".utf8))
        XCTAssertEqual(try Data(contentsOf: replacement), Data("downloaded-bytes".utf8))
    }

    // MARK: - Orphaned staging sweep

    func testSweepRemovesParkedStagingFilesAndKeepsCaches() throws {
        let directory = try makeScratchDirectory()
        let orphanedDownload = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try Data("dead-staged-download".utf8).write(to: orphanedDownload)
        let cache = directory.appendingPathComponent("\(UUID().uuidString).kdbx", isDirectory: false)
        try Data("live-cache".utf8).write(to: cache)
        let orphanedPin = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try FileManager.default.linkItem(at: cache, to: orphanedPin)

        // The entries are seconds old; a `now` two hours out ages them past
        // the parked threshold.
        CloudSyncCoordinator.sweepOrphanedStagingFiles(
            in: directory,
            now: Date().addingTimeInterval(7200)
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanedDownload.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanedPin.path))
        XCTAssertEqual(
            try Data(contentsOf: cache),
            Data("live-cache".utf8),
            "Only UUID-named staging entries are swept; the .kdbx caches stay."
        )
    }

    func testSweepLeavesFreshStagingFilesForTheirRunningSync() throws {
        let directory = try makeScratchDirectory()
        let inFlightDownload = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try Data("in-flight-download".utf8).write(to: inFlightDownload)

        CloudSyncCoordinator.sweepOrphanedStagingFiles(in: directory)

        XCTAssertEqual(try Data(contentsOf: inFlightDownload), Data("in-flight-download".utf8))
    }

    func testSweepJudgesPinAgeByDirectoryEntryNotByPinnedInodeDates() throws {
        // A pin is a hard link, so its inode-level creation/modification
        // dates are those of the cache file it pinned — arbitrarily old the
        // moment the link is made. A sweep keyed on those dates would delete
        // a live pin out from under a running sync; the directory entry's own
        // "date added" must decide instead.
        let directory = try makeScratchDirectory()
        let cache = directory.appendingPathComponent("\(UUID().uuidString).kdbx", isDirectory: false)
        try Data("old-cache".utf8).write(to: cache)
        try FileManager.default.setAttributes(
            [
                .creationDate: Date(timeIntervalSince1970: 1_000),
                .modificationDate: Date(timeIntervalSince1970: 1_000),
            ],
            ofItemAtPath: cache.path
        )
        let freshPin = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        try FileManager.default.linkItem(at: cache, to: freshPin)

        CloudSyncCoordinator.sweepOrphanedStagingFiles(in: directory)

        XCTAssertEqual(
            try Data(contentsOf: freshPin),
            Data("old-cache".utf8),
            "A just-made pin to an old cache file must survive the sweep."
        )
    }

    private func makeScratchDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cloud-sync-coordinator-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
        }
        return directory
    }

    func testSyncDownloadsFreshCopyWhenRemoteMetadataChanges() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(
                modifiedDate: Date(timeIntervalSince1970: 200),
                contentHash: "new-hash",
                size: 128
            )
        )
        provider.downloadedData = Data("fresh-cloud-copy".utf8)
        let progressRecorder = ProgressRecorder()

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider },
            progress: { progressRecorder.append($0) }
        )

        XCTAssertEqual(resolution.status, .downloaded)
        XCTAssertEqual(resolution.data, Data("fresh-cloud-copy".utf8))
        XCTAssertEqual(provider.metadataCallCount, 1)
        XCTAssertEqual(provider.downloadCallCount, 1)
        XCTAssertEqual(progressRecorder.values, [1])
        XCTAssertNil(resolution.reference.cloudSyncMetadata?.lastSyncIssue)
        XCTAssertNil(resolution.reference.cloudSyncMetadata?.remoteContentHash)
        XCTAssertNotNil(resolution.reference.cloudSyncMetadata?.lastSyncedAt)
        XCTAssertEqual(
            try Data(contentsOf: XCTUnwrap(DatabaseListStore.cachedDatabaseURL(for: reference))),
            Data("fresh-cloud-copy".utf8)
        )
    }

    func testSyncDownloadRetainsPendingCiphertextWithoutProviderIO() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        let pendingBytes = Data("unuploaded-autofill-bytes".utf8)
        try DatabaseListStore.cacheDatabaseCopy(pendingBytes, for: reference)
        _ = try PendingUploadQueue.enqueue(
            makeMarker(databaseId: reference.id, openTimeSHA512: FileDigest.sha512(pendingBytes))
        )

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(
                modifiedDate: Date(timeIntervalSince1970: 200),
                contentHash: "new-hash",
                size: 128
            )
        )
        provider.downloadedData = Data("fresh-cloud-copy".utf8)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .refreshSkipped)
        XCTAssertEqual(resolution.data, pendingBytes)
        XCTAssertEqual(provider.metadataCallCount, 0)
        XCTAssertEqual(provider.downloadCallCount, 0)
        XCTAssertEqual(PendingUploadQueue.listMarkers(for: reference.id).count, 1)
        XCTAssertEqual(
            try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)),
            pendingBytes
        )
        XCTAssertTrue(backupContents(for: reference).isEmpty)
    }

    func testConfirmedDeliveryRetainsDivergentCacheAndExportableIntendedPayload() async throws {
        let context = try makeDeliveryContext()
        let divergent = Data("interleaved-autofill-ciphertext".utf8)
        let transport = CloudJournalTransport(beforeUpload: {
            try divergent.write(to: context.cacheURL, options: .atomic)
        })
        let environment = context.environment(transport: transport)
        do {
            _ = try await CloudDatabaseSaver.deliver(context.stored, reference: context.reference, environment: environment)
            XCTFail("A response does not authorize replacing unrelated cache bytes")
        } catch { XCTAssertEqual(error as? SaveError, .saveContextUnavailable) }
        let retained = try XCTUnwrap(PendingUploadQueue.readJournal(for: context.reference.id).first)
        XCTAssertNotNil(retained.marker.confirmedAt)
        XCTAssertEqual(retained.id, context.stored.id)
        XCTAssertEqual(try Data(contentsOf: context.cacheURL), divergent)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), context.payload)
        XCTAssertEqual(backupContents(for: context.reference), [])
        do { _ = try await CloudDatabaseSaver.deliver(retained, reference: context.reference, environment: environment) }
        catch { XCTAssertEqual(error as? SaveError, .saveContextUnavailable) }
        XCTAssertEqual(transport.effects.uploads, [.init(bytes: context.payload, revision: "rev-1")])
        XCTAssertEqual(try Data(contentsOf: context.cacheURL), divergent)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(retained), context.payload)
    }

    func testConfirmedRecoveryBacksUpVerifiedPredecessorAndBackupFailurePreservesBothSources() async throws {
        for failBackup in [false, true] {
            let context = try makeDeliveryContext()
            let transport = CloudJournalTransport()
            var firstEnvironment = context.environment(transport: transport)
            firstEnvironment.synchronizeCacheFile = { _ in throw CocoaError(.fileWriteUnknown) }
            guard case .retained? = try await CloudDatabaseSaver.deliver(context.stored, reference: context.reference, environment: firstEnvironment) else {
                return XCTFail("Keep a real acknowledged journal until durability can be reconfirmed")
            }
            let confirmed = try XCTUnwrap(PendingUploadQueue.readJournal(for: context.reference.id).first)
            try context.base.write(to: context.cacheURL, options: .atomic)
            var recovery = context.environment(transport: transport)
            if failBackup { recovery.writeBackup = { _, _ in throw CocoaError(.fileWriteNoPermission) } }
            if failBackup {
                XCTAssertThrowsError(try CloudDatabaseSaver.recoverConfirmed(confirmed, reference: context.reference, environment: recovery))
                XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.base)
                XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(confirmed), context.payload)
                XCTAssertEqual(try PendingUploadQueue.readJournal(for: context.reference.id).first?.marker, confirmed.marker)
                XCTAssertEqual(backupContents(for: context.reference), [])
                guard case .saved? = try CloudDatabaseSaver.recoverConfirmed(confirmed, reference: context.reference,
                    environment: context.environment(transport: transport)) else { return XCTFail("Removing the backup fault must allow supported recovery") }
            } else {
                guard case .saved? = try CloudDatabaseSaver.recoverConfirmed(confirmed, reference: context.reference, environment: recovery) else {
                    return XCTFail("A verified predecessor may be backed up and replaced")
                }
            }
            XCTAssertEqual(backupContents(for: context.reference), [context.base])
            XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.payload)
            XCTAssertTrue(try PendingUploadQueue.readJournal(for: context.reference.id).isEmpty)
            XCTAssertEqual(transport.effects.uploads, [.init(bytes: context.payload, revision: "rev-1")])
            XCTAssertEqual(transport.effects.metadataCalls, 1)
        }
    }

    func testJournalDeliverySkipsBackupWhenCacheAlreadyHoldsUploadedBytes() async throws {
        let context = try makeDeliveryContext()
        let transport = CloudJournalTransport()
        guard case .saved? = try await CloudDatabaseSaver.deliver(context.stored, reference: context.reference,
            environment: context.environment(transport: transport)) else { return XCTFail("Expected delivery") }
        XCTAssertEqual(backupContents(for: context.reference), [])
        XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.payload)
        XCTAssertEqual(transport.effects.uploads, [.init(bytes: context.payload, revision: "rev-1")])
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: context.reference.id).isEmpty)
    }

    func testJournalDeliveryClearsRecordedRevAndHashWhenResponseOmitsThem() async throws {
        let context = try makeDeliveryContext(hash: "hash-A", revision: "rev-A")
        let transport = CloudJournalTransport(revision: "rev-A",
            response: .init(modifiedDate: .now, contentHash: nil, size: 64, rev: nil))
        guard case .saved(let updated)? = try await CloudDatabaseSaver.deliver(context.stored, reference: context.reference,
            environment: context.environment(transport: transport)) else { return XCTFail("Expected delivery") }
        XCTAssertNil(updated.cloudSyncMetadata?.remoteRev)
        XCTAssertNil(updated.cloudSyncMetadata?.remoteContentHash)
        let persisted = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == context.reference.id })
        XCTAssertNil(persisted.cloudSyncMetadata?.remoteRev)
        XCTAssertNil(persisted.cloudSyncMetadata?.remoteContentHash)
        XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.payload)
        XCTAssertEqual(transport.effects.uploads, [.init(bytes: context.payload, revision: "rev-A")])
    }

    func testJournalDeliveryPreservesAutoFillDestinationSelectedDuringUpload() async throws {
        let oldGroup = KPGroup(name: "Old destination")
        let selectedGroup = KPGroup(name: "Selected during upload")
        let root = KPGroup(name: "Root", groups: [KPGroup(name: "Vault", groups: [oldGroup, selectedGroup])])
        let context = try makeDeliveryContext(hash: "hash-before", revision: "rev-before")
        DatabaseListStore.setAutoFillDestinationGroupID(oldGroup.id, for: context.reference)
        let transport = CloudJournalTransport(revision: "rev-before", beforeUpload: {
            DatabaseListStore.setAutoFillDestinationGroupID(selectedGroup.id, for: context.reference)
        })
        guard case .saved(let appliedReference)? = try await CloudDatabaseSaver.deliver(context.stored, reference: context.reference,
            environment: context.environment(transport: transport)) else { return XCTFail("Expected delivery") }
        let storedReference = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == context.reference.id })
        XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.payload)
        XCTAssertEqual(storedReference.cloudSyncMetadata?.remoteRev, "rev-2")
        XCTAssertEqual(storedReference.cloudSyncMetadata?.remoteContentHash, "uploaded-hash")
        XCTAssertEqual(storedReference.autoFillDestinationGroupID, selectedGroup.id)
        XCTAssertEqual(appliedReference.autoFillDestinationGroupID, selectedGroup.id)
        XCTAssertEqual(AutoFillSaveCoordinator.destinationGroup(in: root,
            preferredGroupID: storedReference.autoFillDestinationGroupID).id, selectedGroup.id)
        XCTAssertEqual(transport.effects.uploads, [.init(bytes: context.payload, revision: "rev-before")])
    }

    func testJournalDeliveryRefusesRemovalUntilConfirmedOwnershipHasRetired() async throws {
        let context = try makeDeliveryContext()
        let transport = CloudJournalTransport(beforeUpload: {
            XCTAssertFalse(DatabaseListStore.remove(id: context.reference.id))
            XCTAssertTrue(DatabaseListStore.databases.contains { $0.id == context.reference.id })
            XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(context.stored), context.payload)
        })
        guard case .saved? = try await CloudDatabaseSaver.deliver(context.stored, reference: context.reference,
            environment: context.environment(transport: transport)) else { return XCTFail("Refused removal keeps the current request owned") }
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: context.reference.id).isEmpty)
        XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.payload)
        XCTAssertTrue(DatabaseListStore.remove(id: context.reference.id))
        XCTAssertFalse(DatabaseListStore.databases.contains { $0.id == context.reference.id })
        XCTAssertFalse(FileManager.default.fileExists(atPath: context.cacheURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try context.payloadURL.path))
        do {
            _ = try await CloudDatabaseSaver.deliver(context.stored, reference: context.reference,
                environment: context.environment(transport: transport))
            XCTFail("A stale snapshot cannot reacquire removed ownership")
        } catch { XCTAssertEqual(error as? SaveError, .saveContextUnavailable) }
        XCTAssertEqual(transport.effects.uploads.count, 1)
    }

    private func makeDeliveryContext(hash: String? = nil, revision: String = "rev-1") throws -> CloudJournalTestContext {
        var reference = makeCloudReference(remoteContentHash: hash, remoteModifiedAt: nil)
        reference.updateCloudSyncMetadata { $0.remoteRev = revision }
        DatabaseListStore.testUpsert(reference)
        return try CloudJournalTestContext(reference: reference)
    }

    func testUnregisteredCloudResolutionCannotAdoptReferenceOrStartProviderIO() async throws {
        let reference = makeCloudReference(remoteContentHash: nil, remoteModifiedAt: nil, register: false)
        let provider = MockCloudProvider()
        do {
            _ = try await CloudSyncCoordinator.syncIfNeededForOpen(reference: reference, allowCachedFallback: false,
                providerResolver: { _ in provider })
            XCTFail("An unregistered snapshot cannot create resolution authority")
        } catch { XCTAssertEqual(error as? SaveError, .saveContextUnavailable) }
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: DatabaseListStore.cacheLocation(for: reference).path))
        XCTAssertEqual(provider.metadataCallCount, 0)
        XCTAssertEqual(provider.downloadCallCount, 0)
    }

    func testTestContainerCleanupRemovesCachesWhoseActiveJournalRefusedReferenceRemoval() throws {
        XCTAssertTrue(AppGroupContainer.isRedirectedForTesting)
        guard AppGroupContainer.isRedirectedForTesting else { return XCTFail("Cleanup must never target the live container") }
        let context = try makeDeliveryContext()
        XCTAssertFalse(DatabaseListStore.remove(id: context.reference.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: context.cacheURL.path))
        DatabaseListStore.clearAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: context.cacheURL.path))
        XCTAssertTrue(PendingUploadQueue.listMarkers(for: context.reference.id).isEmpty)
        XCTAssertTrue(DatabaseListStore.databases.isEmpty)
    }

    func testDiscardCannotRetireAConflictedConfirmedDeliveryBeforeLocalReconciliation() async throws {
        let reference = makeCloudReference(remoteContentHash: nil, remoteModifiedAt: nil)
        DatabaseListStore.testUpsert(reference)
        let context = try CloudJournalTestContext(reference: reference)
        let conflicted = try PendingUploadQueue.markConflicted(context.stored)
        let transport = CloudJournalTransport()
        var faulty = context.environment(transport: transport)
        faulty.synchronizeCacheFile = { _ in throw CocoaError(.fileWriteUnknown) }
        guard case .retained? = try await CloudDatabaseSaver.deliver(conflicted, reference: reference, environment: faulty) else {
            return XCTFail("Accepted response with failed local publication must retain confirmation")
        }
        let confirmed = try XCTUnwrap(PendingUploadQueue.readJournal(for: reference.id).first)
        XCTAssertNotNil(confirmed.marker.confirmedAt)
        XCTAssertTrue(confirmed.marker.isConflicted)
        let discarded = await CloudSyncCoordinator.discardConflictedPendingUploads(for: reference)
        XCTAssertEqual(discarded, 0)
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).map(\.id), [confirmed.id])
        XCTAssertEqual(try PendingUploadQueue.readJournal(for: reference.id).first?.marker, confirmed.marker)
        XCTAssertEqual(try PendingUploadQueue.readImmutablePayload(confirmed), context.payload)
        XCTAssertThrowsError(try DatabaseListStore.withCloudKeyPublication(for: reference,
            sha512: FileDigest.sha512(context.payload), permit: .init(actionID: UUID(), lockCycleID: 0)) { XCTFail("Confirmed recovery still owns publication") })
        guard case .saved? = try CloudDatabaseSaver.recoverConfirmed(confirmed, reference: reference,
            environment: context.environment(transport: transport)) else { return XCTFail("Recovery must finish locally") }
        XCTAssertEqual(transport.effects.uploads.count, 1)
        XCTAssertTrue(try PendingUploadQueue.readJournal(for: reference.id).isEmpty)
        XCTAssertEqual(try Data(contentsOf: context.cacheURL), context.payload)
    }

    func testDiscardConflictedPendingUploadsBacksUpLivePayloadAndDropsOnlyConflictedMarkers() async throws {
        // M3 resolution affordance: discarding backs up the marker's payload
        // bytes when they are still the live cache, drops conflicted markers,
        // and leaves un-conflicted ones (which can still drain) untouched.
        let reference = makeCloudReference(remoteContentHash: nil, remoteModifiedAt: nil)
        let strandedBytes = Data("stranded-conflict-bytes".utf8)
        try DatabaseListStore.cacheDatabaseCopy(strandedBytes, for: reference)
        let conflicted = try PendingUploadQueue.enqueue(
            makeMarker(
                databaseId: reference.id,
                openTimeSHA512: FileDigest.sha512(strandedBytes),
                isConflicted: true
            ), notifying: false
        )
        let healthyMarker = try PendingUploadQueue.enqueue(
            makeMarker(databaseId: reference.id, openTimeSHA512: Data("other-sha".utf8)), notifying: false
        )
        let registryBefore = try XCTUnwrap(DatabaseListStore.databases.first { $0.id == reference.id })
        let before = try PendingUploadQueue.readJournal(for: reference.id)
        let discardedCount = await CloudSyncCoordinator.discardConflictedPendingUploads(for: reference)
        let remaining = try PendingUploadQueue.readJournal(for: reference.id)
        let registryAfter = DatabaseListStore.databases.first { $0.id == reference.id }
        XCTAssertEqual(Set(before.map(\.id)), [conflicted.id, healthyMarker.id])
        XCTAssertEqual(discardedCount, 1)
        XCTAssertEqual(backupContents(for: reference), [strandedBytes])
        XCTAssertEqual(remaining.map(\.id), [healthyMarker.id])
        XCTAssertEqual(remaining.first?.marker, healthyMarker.marker)
        XCTAssertEqual(registryAfter, registryBefore)
        XCTAssertEqual(
            try Data(contentsOf: DatabaseListStore.cacheLocation(for: reference)),
            strandedBytes
        )
    }

    func testDiscardConflictedPendingUploadsWithoutLivePayloadRetainsUnresolvedOwnership() async throws {
        let reference = makeCloudReference(remoteContentHash: nil, remoteModifiedAt: nil)
        try DatabaseListStore.cacheDatabaseCopy(Data("current-cache-bytes".utf8), for: reference)
        let retained = try PendingUploadQueue.enqueue(
            makeMarker(
                databaseId: reference.id,
                openTimeSHA512: Data("vanished-payload-sha".utf8),
                isConflicted: true
            )
        )

        let discardedCount = await CloudSyncCoordinator.discardConflictedPendingUploads(for: reference)

        XCTAssertEqual(discardedCount, 0)
        XCTAssertEqual(backupContents(for: reference), [])
        XCTAssertEqual(PendingUploadQueue.listMarkers(for: reference.id).map(\.id), [retained.id])
    }

    private func makeMarker(
        databaseId: UUID,
        openTimeSHA512: Data,
        isConflicted: Bool = false
    ) -> PendingUploadQueue.Marker {
        PendingUploadQueue.Marker(
            databaseId: databaseId,
            encryptedBytesCacheURL: "cloud-cache/\(databaseId.uuidString).kdbx",
            openTimeSHA512: openTimeSHA512,
            expectedRev: "rev-1",
            createdAt: Date(timeIntervalSince1970: 1_000),
            isConflicted: isConflicted,
            baseRev: "rev-1"
        )
    }

    private func backupContents(for reference: DatabaseReference) -> [Data] {
        let backupDirectory = DatabaseListStore.databaseBackupDirectoryURL(for: reference)
        let fileURLs = (try? FileManager.default.contentsOfDirectory(
            at: backupDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []
        return fileURLs
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap { try? Data(contentsOf: $0) }
    }

    func testSyncReturnsCurrentWhenRemoteMetadataMatchesCachedCopy() async throws {
        let modifiedDate = Date(timeIntervalSince1970: 200)
        let reference = makeCloudReference(
            remoteContentHash: "same-hash",
            remoteModifiedAt: modifiedDate
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-current-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(
                modifiedDate: modifiedDate,
                contentHash: "same-hash",
                size: 128
            )
        )

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .current)
        XCTAssertEqual(resolution.data, Data("cached-current-copy".utf8))
        XCTAssertEqual(provider.metadataCallCount, 1)
        XCTAssertEqual(provider.downloadCallCount, 0)
        XCTAssertNil(resolution.reference.cloudSyncMetadata?.lastSyncIssue)
        XCTAssertNotNil(resolution.reference.cloudSyncMetadata?.lastSyncedAt)
    }

    // MARK: - Manual sync policy (#67)

    func testManualPolicyOpensCachedCopyWithoutContactingTheProvider() async throws {
        let lastSyncedAt = Date(timeIntervalSince1970: 300)
        var reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        reference.cloudSyncPolicy = .manual
        DatabaseListStore.testUpsert(reference)
        reference.updateCloudSyncMetadata { metadata in
            metadata.lastSyncedAt = lastSyncedAt
            metadata.lastSyncIssue = .networkUnavailable
        }
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-manual-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "new-hash", size: 128)
        )
        var resolvedProvider = false

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in
                resolvedProvider = true
                return provider
            }
        )

        XCTAssertEqual(resolution.status, .refreshSkipped)
        XCTAssertNil(resolution.bannerMessage, "A deliberate skip is not a warning")
        XCTAssertEqual(resolution.data, Data("cached-manual-copy".utf8))
        XCTAssertFalse(resolvedProvider)
        XCTAssertEqual(provider.metadataCallCount, 0)
        XCTAssertEqual(provider.downloadCallCount, 0)
        // Nothing was learned, so the recorded sync state (and its staleness)
        // stays exactly as it was.
        XCTAssertEqual(resolution.reference, reference)
    }

    func testManualPolicyStillDownloadsWhenNoCachedCopyExists() async throws {
        var reference = makeCloudReference(remoteContentHash: nil, remoteModifiedAt: nil)
        reference.cloudSyncPolicy = .manual
        DatabaseListStore.testUpsert(reference)
        // Cloud caches are keyed by remote path, not reference id, so an
        // earlier test's copy would otherwise stand in.
        try? FileManager.default.removeItem(at: DatabaseListStore.cacheLocation(for: reference))

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "first-hash", size: 128)
        )
        provider.downloadedData = Data("first-download".utf8)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .downloaded)
        XCTAssertEqual(resolution.data, Data("first-download".utf8))
        XCTAssertEqual(provider.downloadCallCount, 1)
        XCTAssertNil(resolution.reference.cloudSyncMetadata?.remoteContentHash)
    }

    func testManualPolicyIsIgnoredForAnExplicitSync() async throws {
        var reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        reference.cloudSyncPolicy = .manual
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-manual-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "new-hash", size: 128)
        )
        provider.downloadedData = Data("newer-remote-copy".utf8)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            honorsManualSyncPolicy: false,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .downloaded)
        XCTAssertEqual(resolution.data, Data("newer-remote-copy".utf8))
        XCTAssertEqual(provider.metadataCallCount, 1)
        XCTAssertNil(resolution.reference.cloudSyncMetadata?.remoteContentHash)
        XCTAssertEqual(resolution.reference.cloudSyncPolicy, .manual)
    }

    func testExplicitSyncOfManualDatabaseStillFallsBackToCacheOffline() async throws {
        var reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        reference.cloudSyncPolicy = .manual
        DatabaseListStore.testUpsert(reference)
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-manual-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .failure(CloudProviderError.networkUnavailable)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            honorsManualSyncPolicy: false,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .offlineCached)
        XCTAssertEqual(resolution.data, Data("cached-manual-copy".utf8))
        XCTAssertEqual(resolution.reference.cloudSyncMetadata?.lastSyncIssue, .networkUnavailable)
    }

    func testSyncFallsBackToCachedCopyWhenOffline() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-offline-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .failure(CloudProviderError.networkUnavailable)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .offlineCached)
        XCTAssertEqual(resolution.data, Data("cached-offline-copy".utf8))
        XCTAssertEqual(resolution.bannerMessage, CloudSyncResolution.offlineCachedBannerMessage)
        XCTAssertEqual(provider.metadataCallCount, 1)
        XCTAssertEqual(provider.downloadCallCount, 0)
        XCTAssertEqual(
            resolution.reference.cloudSyncMetadata?.lastSyncIssue,
            .networkUnavailable
        )
    }

    func testSyncUsesDisconnectedCachedWhenProviderIsUnavailable() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-disconnected-copy".utf8), for: reference)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in nil }
        )

        XCTAssertEqual(resolution.status, .disconnectedCached)
        XCTAssertEqual(resolution.data, Data("cached-disconnected-copy".utf8))
        XCTAssertEqual(resolution.bannerMessage, CloudSyncResolution.disconnectedCachedBannerMessage)
        XCTAssertEqual(
            resolution.reference.cloudSyncMetadata?.lastSyncIssue,
            .notAuthenticated
        )
    }

    func testSyncUsesDisconnectedCachedWhenAccountIsSignedOut() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-signed-out-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.authenticated = false

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .disconnectedCached)
        XCTAssertEqual(resolution.data, Data("cached-signed-out-copy".utf8))
        XCTAssertEqual(provider.metadataCallCount, 0)
        XCTAssertEqual(provider.downloadCallCount, 0)
        XCTAssertEqual(
            resolution.reference.cloudSyncMetadata?.lastSyncIssue,
            .notAuthenticated
        )
    }

    func testSyncUsesCachedCopyWithErrorForNonOfflineFailures() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-error-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .failure(CloudProviderError.fileNotFound)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(
            resolution.status,
            .cachedWithError(CloudProviderError.fileNotFound.localizedDescription)
        )
        XCTAssertEqual(resolution.data, Data("cached-error-copy".utf8))
        XCTAssertEqual(
            resolution.bannerMessage,
            CloudProviderError.fileNotFound.localizedDescription
        )
        XCTAssertEqual(provider.metadataCallCount, 1)
        XCTAssertEqual(provider.downloadCallCount, 0)
        XCTAssertEqual(
            resolution.reference.cloudSyncMetadata?.lastSyncIssue,
            .fileNotFound
        )
    }

    func testSyncThrowsWhenCachedFallbackIsDisabled() async {
        let reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try? DatabaseListStore.cacheDatabaseCopy(Data("cached-but-disabled".utf8), for: reference)
        let provider = MockCloudProvider()
        provider.metadataResult = .failure(CloudProviderError.fileNotFound)

        do {
            _ = try await CloudSyncCoordinator.syncIfNeededForOpen(
                reference: reference,
                allowCachedFallback: false,
                providerResolver: { _ in provider }
            )
            XCTFail("Expected sync to throw when cached fallback is disabled.")
        } catch let error as CloudProviderError {
            XCTAssertEqual(error, .fileNotFound)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    // MARK: - Open-time probe deadline (#95)

    /// A probe that transfers the file takes as long as the file is big. The
    /// fixed deadline would report every database slower than it as offline
    /// and keep opening the stale cache, so it does not apply there.
    func testProbeThatTransfersContentIsNotCutOffByTheDeadline() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataProbeTransfersContent = true
        provider.metadataDelay = .milliseconds(400)
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "newer-hash", size: 128)
        )
        provider.downloadedData = Data("freshly-downloaded".utf8)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            probeDeadline: 0.2,
            providerResolver: { _ in provider }
        )

        XCTAssertFalse(provider.metadataProbeCancelled)
        XCTAssertEqual(resolution.status, .downloaded)
        XCTAssertEqual(resolution.data, Data("freshly-downloaded".utf8))
        XCTAssertEqual(provider.downloadCallCount, 1)
        XCTAssertNil(resolution.reference.cloudSyncMetadata?.lastSyncIssue)
    }

    func testSyncOpensCachedCopyOfflineWhenProbeMissesDeadline() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "cached-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-black-hole-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataDelay = .seconds(60)
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "newer-hash", size: 128)
        )

        let startedAt = Date()
        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            probeDeadline: 0.2,
            providerResolver: { _ in provider }
        )

        XCTAssertLessThan(Date().timeIntervalSince(startedAt), 5)
        XCTAssertEqual(resolution.status, .offlineCached)
        XCTAssertEqual(resolution.data, Data("cached-black-hole-copy".utf8))
        XCTAssertEqual(resolution.bannerMessage, CloudSyncResolution.offlineCachedBannerMessage)
        XCTAssertEqual(provider.metadataCallCount, 1)
        XCTAssertTrue(provider.metadataProbeCancelled)
        XCTAssertEqual(provider.downloadCallCount, 0)
        XCTAssertEqual(
            resolution.reference.cloudSyncMetadata?.lastSyncIssue,
            .networkUnavailable
        )
    }

    func testSyncWaitsOutSlowProbeWhenNoCacheExists() async {
        let reference = makeCloudReference(
            remoteContentHash: nil,
            remoteModifiedAt: nil
        )
        // The cache path depends only on provider/account/fileId, so a copy
        // written by another test would otherwise stand in here.
        try? FileManager.default.removeItem(at: DatabaseListStore.cacheLocation(for: reference))
        let provider = MockCloudProvider()
        provider.metadataDelay = .milliseconds(500)
        provider.metadataResult = .failure(CloudProviderError.fileNotFound)

        do {
            _ = try await CloudSyncCoordinator.syncIfNeededForOpen(
                reference: reference,
                probeDeadline: 0.1,
                providerResolver: { _ in provider }
            )
            XCTFail("Expected sync to throw when there is no cache to fall back to.")
        } catch let error as CloudProviderError {
            XCTAssertEqual(error, .fileNotFound)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(provider.metadataCallCount, 1)
        XCTAssertFalse(provider.metadataProbeCancelled)
    }

    func testSyncWaitsOutSlowProbeWhenCachedFallbackIsDisabled() async throws {
        let modifiedDate = Date(timeIntervalSince1970: 200)
        let reference = makeCloudReference(
            remoteContentHash: "same-hash",
            remoteModifiedAt: modifiedDate
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("cached-current-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataDelay = .milliseconds(500)
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: modifiedDate, contentHash: "same-hash", size: 128)
        )

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            allowCachedFallback: false,
            probeDeadline: 0.1,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .current)
        XCTAssertFalse(provider.metadataProbeCancelled)
    }

    func testSyncDeadlineCoversOnlyTheProbeNotTheDownload() async throws {
        let reference = makeCloudReference(
            remoteContentHash: "old-hash",
            remoteModifiedAt: Date(timeIntervalSince1970: 100)
        )
        try DatabaseListStore.cacheDatabaseCopy(Data("stale-copy".utf8), for: reference)

        let provider = MockCloudProvider()
        provider.metadataResult = .success(
            CloudFileMetadata(modifiedDate: Date(timeIntervalSince1970: 200), contentHash: "new-hash", size: 128)
        )
        provider.downloadDelay = .milliseconds(400)
        provider.downloadedData = Data("fresh-copy".utf8)

        let resolution = try await CloudSyncCoordinator.syncIfNeededForOpen(
            reference: reference,
            probeDeadline: 0.1,
            providerResolver: { _ in provider }
        )

        XCTAssertEqual(resolution.status, .downloaded)
        XCTAssertEqual(resolution.data, Data("fresh-copy".utf8))
        XCTAssertEqual(provider.metadataCallCount, 1)
        XCTAssertEqual(provider.downloadCallCount, 1)
        XCTAssertNil(resolution.reference.cloudSyncMetadata?.lastSyncIssue)
    }

    private func makeCloudReference(
        remoteContentHash: String?,
        remoteModifiedAt: Date?,
        register: Bool = true
    ) -> DatabaseReference {
        let reference = DatabaseReference(
            id: UUID(),
            nickname: nil,
            filename: "vault.kdbx",
            bookmarkData: nil,
            keyFileBookmarkData: nil,
            keyFileFilename: nil,
            isQuickLaunch: false,
            lastOpenedAt: nil,
            addedAt: Date(timeIntervalSince1970: 50),
            colorTag: nil,
            legacyKeychainFilename: nil,
            source: .cloud(
                CloudSyncMetadata(
                    provider: CloudProviderKind.dropbox.rawValue,
                    accountId: "acct-1",
                    fileId: "/Vaults/vault.kdbx",
                    displayPath: "/Vaults/vault.kdbx",
                    remoteContentHash: remoteContentHash,
                    remoteModifiedAt: remoteModifiedAt,
                    lastSyncedAt: nil,
                    lastSyncIssue: nil
                )
            )
        )
        if register { DatabaseListStore.testUpsert(reference) }
        return reference
    }
}

private final class MockCloudProvider: CloudProvider, @unchecked Sendable {
    let id = CloudProviderKind.dropbox.rawValue
    let displayName = CloudProviderKind.dropbox.displayName
    let iconName = CloudProviderKind.dropbox.iconName

    var authenticated = true
    var metadataResult: Result<CloudFileMetadata, Error> = .failure(CloudProviderError.fileNotFound)
    /// How long `getMetadata` sleeps before answering; models a slow or
    /// black-holed server. Cancellation cuts the sleep short.
    var metadataDelay: Duration = .zero
    /// Models a provider whose probe is a transfer (FTP), which the open
    /// deadline must not cut off.
    var metadataProbeTransfersContent = false
    var downloadDelay: Duration = .zero
    /// Runs while the transfer is in flight, before its bytes are written:
    /// the window a concurrent save can land in.
    var duringDownload: (() throws -> Void)?
    var downloadedData = Data()
    /// Metadata reported by the download. OneDrive returns nil.
    var revisionIsContentIdentity = true

    func revisionIdentifiesContent(_ revision: String?) -> Bool {
        revisionIsContentIdentity && revision?.isEmpty == false
    }
    var downloadedMetadata: CloudFileMetadata?
    private(set) var metadataCallCount = 0
    private(set) var metadataProbeCancelled = false
    private(set) var downloadCallCount = 0
    private(set) var uploadCallCount = 0

    @MainActor
    func authenticate(from anchor: ASPresentationAnchor) async throws -> CloudAccount {
        XCTFail("authenticate(from:) should not be called in CloudSyncCoordinatorTests")
        throw CloudProviderError.authenticationCancelled
    }

    func isAuthenticated(accountId: String) -> Bool {
        authenticated
    }

    func signOut(accountId: String) {}

    func listFiles(accountId: String, path: String?, query: String?, includesAllFiles: Bool) async throws -> [CloudFile] {
        XCTFail("listFiles(accountId:path:query:includesAllFiles:) should not be called in CloudSyncCoordinatorTests")
        return []
    }

    @discardableResult
    func download(
        accountId: String,
        fileId: String,
        to localURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CloudFileMetadata? {
        downloadCallCount += 1
        if downloadDelay > .zero {
            try await Task.sleep(for: downloadDelay)
        }
        try duringDownload?()
        try downloadedData.write(to: localURL)
        progress(1)
        return downloadedMetadata
    }

    func getMetadata(accountId: String, fileId: String) async throws -> CloudFileMetadata {
        metadataCallCount += 1
        if metadataDelay > .zero {
            do {
                try await Task.sleep(for: metadataDelay)
            } catch is CancellationError {
                metadataProbeCancelled = true
                throw CancellationError()
            }
        }
        return try metadataResult.get()
    }

    func upload(
        accountId: String,
        fileId: String,
        data: Data,
        expectedRev: String?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CloudFileMetadata {
        uploadCallCount += 1
        progress(1)
        return CloudFileMetadata(
            modifiedDate: Date(),
            contentHash: nil,
            size: Int64(data.count),
            rev: expectedRev
        )
    }
}

/// Lets a test hold a save at the point where it has started but not landed —
/// the window the macOS ⌘S command and a lock can both fall into.
actor SaveGate {
    private var hasStarted = false
    private var isOpen = false
    private var startWaiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func signalStarted() {
        hasStarted = true
        let waiters = startWaiters.values
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Fails the test instead of hanging when the gated operation never starts.
    func waitUntilStarted(timeout: Duration = .seconds(15), file: StaticString = #filePath, line: UInt = #line) async {
        guard hasStarted == false else { return }
        let id = UUID()
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            expireStartWaiter(id, file: file, line: line)
        }
        await withCheckedContinuation { startWaiters[id] = $0 }
        deadline.cancel()
    }

    private func expireStartWaiter(_ id: UUID, file: StaticString, line: UInt) {
        guard let waiter = startWaiters.removeValue(forKey: id) else { return }
        XCTFail("The gated operation never started", file: file, line: line)
        waiter.resume()
    }

    func open() {
        isOpen = true
        let waiters = openWaiters
        openWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitUntilOpen() async {
        guard isOpen == false else { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }
}

actor SaveCallCounter {
    private(set) var value = 0

    /// Returns the ordinal of this call, so a caller can behave differently on
    /// the first one.
    @discardableResult
    func increment() -> Int {
        value += 1
        return value
    }
}

/// Records how a conflict copy reaches the provider. `upload` is the overwrite
/// route the copy must never take, so it fails the test outright.
final class ConflictCopyCloudProvider: CloudProvider, @unchecked Sendable {
    let id = CloudProviderKind.dropbox.rawValue
    let displayName = CloudProviderKind.dropbox.displayName
    let iconName = CloudProviderKind.dropbox.iconName

    /// Paths a prior conflict copy already occupies; create-only rejects them.
    var pathsRejectedAsExisting: Set<String> = []
    var createFailure: CloudProviderError?
    private(set) var createdPaths: [String] = []
    private(set) var uploadCallCount = 0

    @MainActor
    func authenticate(from anchor: ASPresentationAnchor) async throws -> CloudAccount {
        XCTFail("authenticate(from:) should not be called for a conflict copy")
        throw CloudProviderError.authenticationCancelled
    }

    func isAuthenticated(accountId: String) -> Bool { true }

    func signOut(accountId: String) {}

    func listFiles(accountId: String, path: String?, query: String?, includesAllFiles: Bool) async throws -> [CloudFile] { [] }

    @discardableResult
    func download(
        accountId: String,
        fileId: String,
        to localURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CloudFileMetadata? { nil }

    func getMetadata(accountId: String, fileId: String) async throws -> CloudFileMetadata {
        CloudFileMetadata(modifiedDate: Date(), contentHash: nil, size: 0)
    }

    func upload(
        accountId: String,
        fileId: String,
        data: Data,
        expectedRev: String?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CloudFileMetadata {
        uploadCallCount += 1
        XCTFail("A conflict copy must never take the overwriting upload route.")
        return CloudFileMetadata(modifiedDate: Date(), contentHash: nil, size: Int64(data.count))
    }

    func createFile(
        accountId: String,
        path: String,
        data: Data,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> CloudCreatedFile {
        createdPaths.append(path)

        if let createFailure {
            throw createFailure
        }
        if pathsRejectedAsExisting.contains(path) {
            throw CloudProviderError.conflict(remoteRev: nil)
        }

        progress(1)
        return CloudCreatedFile(
            file: CloudFile(
                id: path,
                name: (path as NSString).lastPathComponent,
                path: path,
                isFolder: false,
                modifiedDate: Date(),
                size: Int64(data.count)
            ),
            metadata: CloudFileMetadata(modifiedDate: Date(), contentHash: nil, size: Int64(data.count))
        )
    }
}

private final class ProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [Double] = []

    var values: [Double] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }

    func append(_ value: Double) {
        lock.lock()
        storage.append(value)
        lock.unlock()
    }
}
