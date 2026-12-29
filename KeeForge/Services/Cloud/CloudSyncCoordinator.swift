import Foundation
import KDBXKit

struct CloudPendingMergeRequired: Error, LocalizedError {
    let remoteData: Data
    var errorDescription: String? { String(localized: "Merge the pending changes before reloading this cloud database.") }
}

struct CloudSyncResolution: Sendable {
    enum Status: Equatable, Sendable {
        case current
        case downloaded
        /// The reference uses the manual sync policy, so the open used the
        /// cached copy without contacting the provider. Not a failure: it
        /// has no warning banner, and the recorded sync state is untouched.
        case refreshSkipped
        case offlineCached
        case disconnectedCached
        case cachedWithError(String)
    }

    let reference: DatabaseReference
    let localURL: URL
    let data: Data
    let status: Status
    var pendingUploadSources: [PendingUploadQueue.StoredMarker] = []

    /// Shared with tests so banner assertions stay locale-agnostic.
    static let offlineCachedBannerMessage = String(localized: "Using the cached copy offline.")
    /// Shared with tests so banner assertions stay locale-agnostic.
    static let disconnectedCachedBannerMessage = String(localized: "Using the cached copy. Reconnect this cloud account to refresh.")

    var bannerMessage: String? {
        switch status {
        case .current, .downloaded, .refreshSkipped:
            nil
        case .offlineCached:
            Self.offlineCachedBannerMessage
        case .disconnectedCached:
            Self.disconnectedCachedBannerMessage
        case .cachedWithError(let message):
            message
        }
    }
}

enum CloudSyncCoordinator {
    /// How long an open waits for the remote metadata probe when a cached copy
    /// could stand in for it. A black-holed server (firewall, VPN, captive
    /// portal) otherwise costs the full URLSession request timeout before the
    /// cache fallback kicks in, and the unlock sheet is stuck for all of it.
    ///
    /// It applies only to probes whose cost is independent of file size; see
    /// `CloudProvider.metadataProbeTransfersContent`.
    static let openProbeDeadline: TimeInterval = 10

    private static let cacheDownloadLock = CacheDownloadLock()

    /// The metadata probe did not answer within the open deadline. Treated as
    /// an unreachable server, so it wears the offline message.
    struct ProbeTimeout: LocalizedError, CloudSyncIssueConvertible {
        var syncIssue: CloudSyncIssue { .networkUnavailable }

        var errorDescription: String? {
            syncIssue.localizedDescription
        }
    }

    /// `honorsManualSyncPolicy` is false for requests the user made
    /// explicitly (Sync Now, Reload after a conflict), which always check the
    /// remote copy whatever the reference's `cloudSyncPolicy` says.
    static func syncIfNeededForOpen(
        reference: DatabaseReference,
        honorsManualSyncPolicy: Bool = true,
        allowCachedFallback: Bool = true,
        probeDeadline: TimeInterval = openProbeDeadline,
        providerResolver: (String) -> CloudProvider? = CloudProviderRegistry.provider(for:),
        progress: @escaping @Sendable (Double) -> Void = { _ in }
    ) async throws -> CloudSyncResolution {
        guard reference.cloudSyncMetadata != nil else { throw CocoaError(.fileReadUnsupportedScheme) }
        var reference = reference
        let cacheURL = DatabaseListStore.cacheLocation(for: reference)
        let cacheExists = FileManager.default.fileExists(atPath: cacheURL.path)
        var pending: [PendingUploadQueue.StoredMarker] = []
        do {
            try PendingUploadQueue.withCommitLock(for: reference.id) {
                try PendingUploadQueue.recoverLocalCommits(for: reference.id)
                pending = try PendingUploadQueue.readJournal(for: reference.id)
            }
            guard let current = DatabaseListStore.databases.first(where: { $0.id == reference.id }) else {
                throw SaveError.saveContextUnavailable
            }
            reference = current
            for journal in pending where journal.marker.confirmedAt != nil {
                _ = try CloudDatabaseSaver.recoverConfirmed(journal, reference: reference)
            }
            pending = try PendingUploadQueue.readJournal(for: reference.id)
        } catch {
            return try fallbackResolutionIfPossible(reference: reference, cacheURL: cacheURL,
                cacheExists: cacheExists, allowCachedFallback: allowCachedFallback,
                status: .cachedWithError(error.localizedDescription), error: error)
        }
        guard let metadata = reference.cloudSyncMetadata else { throw CocoaError(.fileReadUnsupportedScheme) }
        var updatedReference = reference
        if !pending.isEmpty && honorsManualSyncPolicy {
            guard cacheExists else { throw SaveError.saveContextUnavailable }
            return CloudSyncResolution(reference: reference, localURL: cacheURL,
                data: try CoordinatedFileReader.readData(from: cacheURL), status: .refreshSkipped)
        }

        // Without a cache there is nothing to open, so a manual database's
        // first open still downloads.
        if honorsManualSyncPolicy, reference.cloudSyncPolicy == .manual, cacheExists {
            let data = try CoordinatedFileReader.readData(from: cacheURL)
            return CloudSyncResolution(reference: reference, localURL: cacheURL, data: data, status: .refreshSkipped)
        }

        guard let provider = providerResolver(metadata.provider) else {
            return try fallbackResolutionIfPossible(
                reference: updatedReference,
                cacheURL: cacheURL,
                cacheExists: cacheExists,
                allowCachedFallback: allowCachedFallback,
                status: .disconnectedCached,
                error: CloudProviderError.notAuthenticated
            )
        }

        guard provider.isAuthenticated(accountId: metadata.accountId) else {
            return try fallbackResolutionIfPossible(
                reference: updatedReference,
                cacheURL: cacheURL,
                cacheExists: cacheExists,
                allowCachedFallback: allowCachedFallback,
                status: .disconnectedCached,
                error: CloudProviderError.notAuthenticated
            )
        }

        if !pending.isEmpty {
            let snapshot = try await CloudDatabaseSaver.downloadRemoteSnapshot(provider: provider, metadata: metadata, progress: progress)
            updatedReference.updateCloudSyncMetadata { learned in
                learned.remoteContentHash = snapshot.metadata?.contentHash
                learned.remoteModifiedAt = snapshot.metadata?.modifiedDate
                learned.remoteRev = snapshot.metadata?.rev
                learned.lastSyncedAt = nil
            }
            return CloudSyncResolution(reference: updatedReference, localURL: cacheURL, data: snapshot.data,
                status: .downloaded, pendingUploadSources: pending)
        }

        do {
            // Only race the probe when a cache can absorb a miss; with nothing
            // to fall back to, waiting out the transport is the right call.
            // A probe that transfers the file scales with its size, so the
            // fixed deadline would report every database slower than it as
            // offline and open the stale cache forever; those providers are
            // bounded by their own transport timeouts instead.
            let boundProbe = allowCachedFallback
                && cacheExists
                && !provider.metadataProbeTransfersContent
            let remoteMetadata = try await probeMetadata(
                provider: provider,
                accountId: metadata.accountId,
                fileId: metadata.fileId,
                deadline: boundProbe ? probeDeadline : nil
            )
            let needsDownload = remoteMetadata.requiresDownload(
                comparedTo: metadata,
                cacheExists: cacheExists,
                revisionIdentifiesContent: provider.revisionIdentifiesContent(remoteMetadata.rev)
            )

            var syncedMetadata: CloudFileMetadata? = remoteMetadata
            var downloadedData: Data?
            if needsDownload {
                // Overlapping sync-downs would pin one inode and fail each other's publish.
                let cacheKey = resolvingSymlinks(cacheURL).path
                let acceptedCacheIDs = try await cacheDownloadLock.acquire(
                    cacheKey,
                    cacheIDBeforeWait: fileID(at: cacheURL)
                )
                let copy: DownloadedCopy
                do {
                    // The key can be handed over just as the task is cancelled.
                    try Task.checkCancellation()
                    copy = try await downloadLatestCopy(
                        provider: provider,
                        metadata: metadata,
                        reference: updatedReference,
                        destinationURL: cacheURL,
                        acceptedCacheIDs: acceptedCacheIDs,
                        progress: progress
                    )
                } catch {
                    await cacheDownloadLock.release(cacheKey, publishedCacheID: nil)
                    throw error
                }
                await cacheDownloadLock.release(cacheKey, publishedCacheID: copy.cacheID)
                syncedMetadata = copy.metadata ?? revisionReadBeforeDownload(remoteMetadata, provider: provider)
                downloadedData = copy.data
            }

            updatedReference.updateCloudSyncMetadata { cloudMetadata in
                cloudMetadata.remoteContentHash = syncedMetadata?.contentHash
                cloudMetadata.remoteModifiedAt = syncedMetadata?.modifiedDate
                cloudMetadata.remoteRev = syncedMetadata?.rev
                cloudMetadata.lastSyncedAt = PendingUploadQueue.listMarkers(for: reference.id).isEmpty ? .now : nil
                cloudMetadata.lastSyncIssue = nil
            }

            let data = try downloadedData ?? CoordinatedFileReader.readData(from: cacheURL)
            return CloudSyncResolution(
                reference: updatedReference,
                localURL: cacheURL,
                data: data,
                status: needsDownload ? .downloaded : .current
            )
        } catch {
            let isOffline = error is ProbeTimeout || CloudProviderError.isLikelyOffline(error)
            return try fallbackResolutionIfPossible(
                reference: updatedReference,
                cacheURL: cacheURL,
                cacheExists: cacheExists,
                allowCachedFallback: allowCachedFallback,
                status: isOffline ? .offlineCached : .cachedWithError(CloudProviderError.message(for: error)),
                error: error
            )
        }
    }

    /// Fetches remote metadata, giving up with `ProbeTimeout` once `deadline`
    /// passes (nil waits for the transport). The losing side is cancelled;
    /// URLSession's async APIs honor that, so no request outlives the race.
    private static func probeMetadata(
        provider: CloudProvider,
        accountId: String,
        fileId: String,
        deadline: TimeInterval?
    ) async throws -> CloudFileMetadata {
        guard let deadline else {
            return try await provider.getMetadata(accountId: accountId, fileId: fileId)
        }

        return try await withThrowingTaskGroup(of: CloudFileMetadata.self) { group in
            group.addTask {
                try await provider.getMetadata(accountId: accountId, fileId: fileId)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(deadline))
                throw ProbeTimeout()
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else {
                throw ProbeTimeout()
            }
            return first
        }
    }

    private static func fallbackResolutionIfPossible(
        reference: DatabaseReference,
        cacheURL: URL,
        cacheExists: Bool,
        allowCachedFallback: Bool,
        status: CloudSyncResolution.Status,
        error: Error
    ) throws -> CloudSyncResolution {
        var updatedReference = reference
        updatedReference.updateCloudSyncMetadata { cloudMetadata in
            cloudMetadata.lastSyncIssue = CloudProviderError.issue(for: error)
        }

        guard allowCachedFallback, cacheExists else {
            throw error
        }

        let data = try CoordinatedFileReader.readData(from: cacheURL)
        return CloudSyncResolution(reference: updatedReference, localURL: cacheURL, data: data, status: status)
    }

    /// Stands in for a transfer that reports nothing (OneDrive). A write in between only makes this revision older
    /// than the bytes, so the next open downloads again. Content can return to an earlier hash, so the hash is dropped.
    private static func revisionReadBeforeDownload(
        _ probe: CloudFileMetadata, provider: CloudProvider
    ) -> CloudFileMetadata? {
        guard provider.revisionIdentifiesContent(probe.rev) else { return nil }
        return CloudFileMetadata(modifiedDate: probe.modifiedDate, contentHash: nil, size: probe.size, rev: probe.rev)
    }

    /// What a sync-down published: the bytes it installed, the metadata
    /// describing them, and the cache file's identity.
    private struct DownloadedCopy {
        let metadata: CloudFileMetadata?
        let data: Data
        let cacheID: UInt64?
    }

    /// `acceptedCacheIDs` is nil unless this sync waited for another one; it
    /// then lists the only cache files it may pin (see `CacheDownloadLock`).
    private static func downloadLatestCopy(
        provider: CloudProvider,
        metadata: CloudSyncMetadata,
        reference: DatabaseReference,
        destinationURL: URL,
        acceptedCacheIDs: Set<UInt64>?,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws -> DownloadedCopy {
        let fileManager = FileManager.default
        let directory = destinationURL.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        sweepOrphanedStagingFiles(in: directory)

        let tempURL = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        defer {
            try? fileManager.removeItem(at: tempURL)
        }

        // Pin the cache BEFORE the transfer starts. A save that lands while
        // the download is in flight (an app save,
        // an AutoFill save) writes bytes newer than the ones arriving, and the
        // pin is what makes the publish below refuse to revert them. Pinning
        // after the download would pin the save's bytes and replace them.
        // Hard link rather than rename — a rename leaves the cache path empty
        // for the whole transfer and backup write.
        let pinnedURL: URL?
        if fileManager.fileExists(atPath: destinationURL.path) {
            let pin = directory.appendingPathComponent(UUID().uuidString, isDirectory: false)
            try fileManager.linkItem(at: destinationURL, to: pin)
            pinnedURL = pin
        } else {
            pinnedURL = nil
        }
        defer {
            if let pinnedURL {
                try? fileManager.removeItem(at: pinnedURL)
            }
        }
        // Anything else written while this sync waited is a save it must not revert.
        if let acceptedCacheIDs, let pinnedURL {
            guard let pinnedID = fileID(at: pinnedURL), acceptedCacheIDs.contains(pinnedID) else {
                throw CocoaError(.fileWriteFileExists)
            }
        }

        let downloadedMetadata = try await provider.download(
            accountId: metadata.accountId,
            fileId: metadata.fileId,
            to: tempURL,
            progress: progress
        )

        // Stamped while the bytes are still staged, so the cache path is never
        // briefly unprotected once they land.
        try applyCacheFileProtection(at: tempURL)
        // Read before the publish: once the next queued sync runs, the cache
        // may already hold its download instead.
        let downloadedCopy = DownloadedCopy(
            metadata: downloadedMetadata,
            data: try Data(contentsOf: tempURL),
            cacheID: fileID(at: tempURL)
        )

        guard try PendingUploadQueue.readJournal(for: reference.id).isEmpty else { throw SaveError.saveContextUnavailable }
        guard let pinnedURL else {
            // Nothing was cached when the download started; a cache that
            // appeared since is a concurrent write, and the nil pin makes the
            // publish refuse it.
            try PendingUploadQueue.withCommitLock(for: reference.id) {
                guard try PendingUploadQueue.readJournal(for: reference.id).isEmpty else { throw SaveError.saveContextUnavailable }
                try replaceCacheItem(at: destinationURL, withItemAt: tempURL, pinnedFileID: nil, databaseID: reference.id)
            }
            try applyCacheFileProtection(at: destinationURL)
            return downloadedCopy
        }

        // The shared cache is the only home of an AutoFill save until its
        // pending upload drains, so back the bytes up before the remote copy
        // replaces them. Pin FIRST, then list markers: the AutoFill save writes
        // its marker before the cache, so list-then-pin can supersede fresh
        // bytes marker-unseen.
        if !PendingUploadQueue.listMarkers(for: reference.id).isEmpty {
            // Deliberately not caught: a failed backup must never cost the
            // local bytes, and throwing here leaves the cache exactly as it
            // was — the caller degrades to the cached copy.
            try backUpCacheBeforePendingOverwrite(at: pinnedURL, reference: reference)
        }

        // Publish only if the cache is still the pinned file: a save between
        // the pin and here (during the transfer or the backup) holds bytes
        // newer than the download, or whose marker this pass never examined,
        // so the sync-down fails rather than clobbering them (see
        // `replaceCacheItem`).
        try PendingUploadQueue.withCommitLock(for: reference.id) {
            guard try PendingUploadQueue.readJournal(for: reference.id).isEmpty else { throw SaveError.saveContextUnavailable }
            try replaceCacheItem(at: destinationURL, withItemAt: tempURL, pinnedFileID: fileID(at: pinnedURL), databaseID: reference.id)
        }
        try applyCacheFileProtection(at: destinationURL)
        return downloadedCopy
    }

    /// iOS Data Protection for the shared cache. Applied to the staged copy
    /// before the swap and again after it: `replaceItemAt` carries some
    /// original metadata onto the replacement, but not reliably the protection
    /// class. No-op on macOS, where setting one either fails or leaves the
    /// file unreadable — FileVault covers at-rest encryption there instead.
    private static func applyCacheFileProtection(at url: URL) throws {
        #if os(iOS)
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: url.path
        )
        #endif
    }

    /// Installs `replacementURL` at `destinationURL` as one atomic swap under
    /// a coordinated `.forReplacing` write — the primitive every other cache
    /// writer uses — so readers never observe a partial or missing file.
    ///
    /// Conditional on the destination still being what the caller inspected:
    /// `pinnedFileID` is the identity it pinned, or nil when it found no
    /// cache. A mismatch means a concurrent writer got there first and the
    /// replace is abandoned. The comparison sits inside the coordination
    /// block, and every cache writer coordinates, so nothing slips between
    /// check and swap. Internal for testing.
    static func replaceCacheItem(
        at destinationURL: URL,
        withItemAt replacementURL: URL,
        pinnedFileID: UInt64?, databaseID: UUID? = nil
    ) throws {
        let fileManager = FileManager.default
        var coordinatorError: NSError?
        var result: Result<Void, Error>?

        let coordinator = NSFileCoordinator()
        coordinator.coordinate(
            writingItemAt: destinationURL,
            options: .forReplacing,
            error: &coordinatorError
        ) { coordinatedURL in
            let replace: () throws -> Void = {
                guard fileManager.fileExists(atPath: coordinatedURL.path) else {
                    guard pinnedFileID == nil else {
                        // The pinned cache vanished under us.
                        throw CocoaError(.fileNoSuchFile)
                    }
                    try fileManager.moveItem(at: replacementURL, to: coordinatedURL)
                    return
                }

                guard let pinnedFileID, fileID(at: coordinatedURL) == pinnedFileID else {
                    throw CocoaError(.fileWriteFileExists)
                }

                _ = try fileManager.replaceItemAt(
                    coordinatedURL,
                    withItemAt: replacementURL,
                    backupItemName: nil,
                    options: []
                )
            }
            result = Result {
                if let databaseID {
                    let sha = FileDigest.sha512(try Data(contentsOf: replacementURL))
                    try PendingLocalSaveStore.withCachePublicationAuthorization(for: databaseID, sha512: sha, replace)
                } else { try replace() }
            }
        }

        if let coordinatorError {
            throw coordinatorError
        }

        guard let result else {
            throw CocoaError(.fileWriteUnknown)
        }

        try result.get()
    }

    /// Best-effort removal of staging leftovers in the shared cache
    /// directory. The staged download and the pin above are UUID-named
    /// siblings of the `<id>.kdbx` caches, normally deleted before the sync
    /// returns; a process death between creating one and its deferred removal
    /// strands it forever. Only entries parked for at least `age` are
    /// removed, so a concurrent sync's live staging files — which exist for
    /// seconds — are never touched. Age comes from the directory entry's
    /// "date added", NOT the inode dates: a pin is a hard link, so its
    /// creation/modification dates belong to the cache file it pinned and can
    /// be arbitrarily old, while the entry's own added date is stamped when
    /// the link is made. Entries with no readable added date are left alone.
    /// Internal for testing.
    static func sweepOrphanedStagingFiles(
        in directory: URL,
        olderThan age: TimeInterval = 3600,
        now: Date = .now
    ) {
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.addedToDirectoryDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for entry in entries {
            guard UUID(uuidString: entry.lastPathComponent) != nil else { continue }
            guard
                let addedAt = try? entry.resourceValues(forKeys: [.addedToDirectoryDateKey]).addedToDirectoryDate,
                now.timeIntervalSince(addedAt) >= age
            else { continue }
            try? fileManager.removeItem(at: entry)
        }
    }

    /// The inode number backing `url`. A hard link reports the same value as
    /// the file it was made from, which is what lets the pin above recognize
    /// its own bytes. Internal for testing.
    static func fileID(at url: URL) -> UInt64? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.systemFileNumber] as? NSNumber)?.uint64Value
    }

    /// Copies the soon-to-be-overwritten cache bytes (`cacheURL` may be a
    /// pinned hard link) into the database's timestamped backup directory so a
    /// not-yet-uploaded AutoFill save stays recoverable through the restore
    /// UI. Deliberately fallible: callers must NOT overwrite when this throws
    /// — losing the only copy of unuploaded bytes is worse than failing the
    /// cache refresh. The drainer's SHA-512 guard is the second line of
    /// defense against pushing the wrong bytes.
    private static func backUpCacheBeforePendingOverwrite(
        at cacheURL: URL,
        reference: DatabaseReference
    ) throws {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: cacheURL.path) else { return }

        let backupDirectory = DatabaseListStore.databaseBackupDirectoryURL(for: reference)
        try fileManager.createDirectory(at: backupDirectory, withIntermediateDirectories: true, attributes: nil)

        let filename = pendingOverwriteBackupFilename(for: .now)
        let retainsLegacyPayload = PendingUploadQueue.listMarkers(for: reference.id).contains { $0.marker.intendedPayloadPath == nil }
        let retainedFilename = retainsLegacyPayload ? String(filename.dropLast(5)) + DatabaseListStore.retainedBackupSuffix + ".kdbx" : filename
        let backupURL = backupDirectory.appendingPathComponent(retainedFilename, isDirectory: false)
        if fileManager.fileExists(atPath: backupURL.path) {
            try fileManager.removeItem(at: backupURL)
        }
        try writeAtomicallyAndDurably(try Data(contentsOf: cacheURL), to: backupURL)
    }

    /// Matches the `yyyyMMdd-HHmmss-uuuuuu.kdbx` shape used by the local and
    /// cloud savers so these backups sort correctly alongside them in the
    /// restore list.
    private static func pendingOverwriteBackupFilename(for date: Date) -> String {
        let utcCalendar = Calendar(identifier: .gregorian)
        let utcTimeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let components = utcCalendar.dateComponents(in: utcTimeZone, from: date)
        let microseconds = (components.nanosecond ?? 0) / 1_000

        return String(
            format: "%04d%02d%02d-%02d%02d%02d-%06d.kdbx",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0,
            microseconds
        )
    }

    /// Keeps `bytes` in the database's backups, where pruning leaves them alone.
    static func retainBackup(of bytes: Data, for reference: DatabaseReference) throws {
        let filename = String(pendingOverwriteBackupFilename(for: .now).dropLast(5)) + DatabaseListStore.retainedBackupSuffix + ".kdbx"
        try writeAtomicallyAndDurably(bytes, to: DatabaseListStore.databaseBackupDirectoryURL(for: reference).appendingPathComponent(filename),
                                      directoryAnchor: AppGroupContainer.url)
    }

    /// User-invoked resolution for a conflicted pending upload (the orange
    /// badge in the database list): retains the exact payload in a non-prunable
    /// backup, then drops the marker. A conflicted commit's journal descendants
    /// go with it, since each was encrypted from a cache that held its change.
    /// An unresolved attempt is discarded like any other; one still being sent
    /// is skipped. Returns only markers actually removed.
    static func discardConflictedPendingUploads(for reference: DatabaseReference) async -> Int {
        await Task.detached(priority: .utility) {
            let journal = PendingUploadQueue.listMarkers(for: reference.id)
            var discarding = Set(journal.filter { $0.marker.isConflicted && $0.marker.confirmedAt == nil }.map(\.id))
            guard discarding.isEmpty == false else { return 0 }
            var grew = true
            while grew {
                let children = journal.filter {
                    !discarding.contains($0.id) && $0.marker.confirmedAt == nil
                        && ($0.marker.predecessorOperationID.map(discarding.contains) == true
                            || $0.marker.absorbedOperationIDs?.contains(where: discarding.contains) == true)
                }
                grew = !children.isEmpty
                discarding.formUnion(children.map(\.id))
            }

            var discardedCount = 0
            for stored in journal where discarding.contains(stored.id) {
                let marker = stored.marker
                let state = CloudJournalDecision.state(of: marker)
                guard state != .attempting, marker.confirmedAt == nil else { continue }
                let hasKnownIntendedPayload = marker.intendedPayloadSHA512 != nil && marker.intendedPayloadPath != nil
                let isLegacyUnidentified = marker.journalVersion == nil && marker.binding == nil && marker.isPayloadFinalized != true
                guard marker.isPayloadFinalized == true || isLegacyUnidentified
                    || (hasKnownIntendedPayload && (marker.requiresLocalRecovery == true || marker.keyChange != nil)) else { continue }
                let payloadSHA = marker.intendedPayloadSHA512 ?? marker.openTimeSHA512
                let candidates = [marker.intendedPayloadPath.map { PendingUploadQueue.resolveAppGroupURL(for: $0) },
                    PendingUploadQueue.resolveAppGroupURL(for: marker.encryptedBytesCacheURL), DatabaseListStore.cacheLocation(for: reference)]
                    .compactMap { $0 } + DatabaseListStore.recentBackups(for: reference)
                // An unidentified legacy marker's hash may be its base; the cache is the copy sure to hold its change.
                let payload = isLegacyUnidentified
                    ? [PendingUploadQueue.resolveAppGroupURL(for: marker.encryptedBytesCacheURL), DatabaseListStore.cacheLocation(for: reference)]
                        .lazy.compactMap({ try? CoordinatedFileReader.readData(from: $0) }).first
                    : candidates.lazy.compactMap({ try? CoordinatedFileReader.readData(from: $0) })
                        .first(where: { FileDigest.sha512($0) == payloadSHA })
                guard payload != nil || isLegacyUnidentified else { continue }
                do {
                    if let payload {
                        try retainBackup(of: payload, for: reference)
                    }
                    if try PendingUploadQueue.dropIfUnchanged(stored, retiringUnresolved: true) { discardedCount += 1 }
                } catch { continue }
            }
            return discardedCount
        }.value
    }

}

/// One sync-down per cache file at a time within this process. Other writers
/// (app saves, the AutoFill extension) stay outside it on purpose: the
/// coordinator's pin is what keeps a download from reverting their bytes.
///
/// A sync that had to wait may pin only the cache it saw before waiting or
/// the one the sync before it published; any other file was written by a
/// save during the wait.
private actor CacheDownloadLock {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private var heldKeys: Set<String> = []
    private var waiters: [String: [Waiter]] = [:]
    private var publishedCacheIDs: [String: UInt64] = [:]

    /// Returns nil when the key was free, else the cache identities the
    /// caller may pin. A waiter whose task is cancelled leaves the queue at
    /// once and throws `CancellationError`.
    func acquire(_ key: String, cacheIDBeforeWait: UInt64?) async throws -> Set<UInt64>? {
        guard heldKeys.contains(key) else {
            heldKeys.insert(key)
            return nil
        }
        let id = UUID()
        // `release` hands the key straight to this waiter.
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enqueue(Waiter(id: id, continuation: continuation), for: key)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, for: key) }
        }
        return Set([cacheIDBeforeWait, publishedCacheIDs[key]].compactMap { $0 })
    }

    func release(_ key: String, publishedCacheID: UInt64?) {
        if let publishedCacheID {
            publishedCacheIDs[key] = publishedCacheID
        }
        guard var queue = waiters[key], queue.isEmpty == false else {
            heldKeys.remove(key)
            publishedCacheIDs[key] = nil
            return
        }
        let next = queue.removeFirst()
        waiters[key] = queue.isEmpty ? nil : queue
        next.continuation.resume()
    }

    private func enqueue(_ waiter: Waiter, for key: String) {
        // Cancelled before it was queued: the cancellation handler found nothing to remove.
        guard Task.isCancelled == false else {
            waiter.continuation.resume(throwing: CancellationError())
            return
        }
        waiters[key, default: []].append(waiter)
    }

    private func cancelWaiter(_ id: UUID, for key: String) {
        guard var queue = waiters[key], let index = queue.firstIndex(where: { $0.id == id }) else { return }
        let waiter = queue.remove(at: index)
        waiters[key] = queue.isEmpty ? nil : queue
        waiter.continuation.resume(throwing: CancellationError())
    }
}
