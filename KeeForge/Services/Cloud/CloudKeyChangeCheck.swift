import CryptoKit
import Foundation
import KDBXKit

/// Settles a master-key change whose upload ended without an answer, by reading the cloud file.
/// Reading decides nothing by itself: each outcome is applied only after the user picks it.
enum CloudKeyChangeCheck {
    struct CloudCopy: Sendable {
        let data: Data
        let sha512: Data
        /// Read before the bytes, and only when it identifies content.
        let revision: String?
    }

    enum Finding: Equatable, Sendable {
        /// The exact bytes the change sent.
        case arrived
        /// The exact bytes from before the change.
        case notArrived
        /// Neither, so only a key can tell.
        case savedSince
    }

    /// The change that waits for a check. Nil while its upload is still running, before its first attempt, and once confirmed.
    static func pendingChange(for databaseID: UUID, queue: PendingUploadQueue.Environment = .live) -> PendingUploadQueue.StoredMarker? {
        guard let stored = try? PendingUploadQueue.readJournal(for: databaseID, environment: queue).first(where: {
            $0.marker.keyChange != nil && $0.marker.uploadAttemptID != nil
                && [.attempting, .ready].contains(CloudJournalDecision.state(of: $0.marker))
        }), hasEnded(stored, queue: queue) else { return nil }
        return stored
    }

    static func download(for reference: DatabaseReference, environment: CloudDatabaseSaver.Environment = .live) async throws -> CloudCopy {
        let observed = try await environment.getMetadata(reference)
        let data = try await environment.downloadRemoteData(reference)
        return CloudCopy(data: data, sha512: FileDigest.sha512(data),
                         revision: environment.revisionIdentifiesContent(reference, observed.rev) ? observed.rev : nil)
    }

    static func finding(_ copy: CloudCopy, for change: PendingUploadQueue.StoredMarker) -> Finding {
        if copy.sha512 == change.marker.intendedPayloadSHA512 { return .arrived }
        if copy.sha512 == change.marker.remoteBaseSHA512 || copy.sha512 == change.marker.predecessorSHA512 { return .notArrived }
        return .savedSince
    }

    /// False only for a wrong key; a file that cannot be read at all throws.
    static func opens(_ data: Data, with key: SymmetricKey) throws -> Bool {
        do {
            _ = try KDBXContainer.read(data: data, compositeKey: key, kdfPolicy: .mainApp)
            return true
        } catch let error as KDBXCrypto.CryptoError {
            switch error {
            case .hmacMismatch, .invalidKey, .decryptionFailed: return false
            default: throw error
            }
        } catch KDBXContainer.ParseError.invalidStreamStartBytes {
            return false
        }
    }

    /// The cloud file proved the new key: records the delivery and installs the change on this device.
    static func finish(_ change: PendingUploadQueue.StoredMarker, reference: DatabaseReference, copy: CloudCopy,
                       environment: CloudDatabaseSaver.Environment = .live) throws {
        // Confirming a change this device can no longer install would trade one dead end for another.
        guard hasEnded(change, queue: environment.queue),
              change.marker.binding?.matchesOriginal(reference: reference, operationID: change.id) == true else {
            throw CloudSaveRecoveryWarning()
        }
        var confirmed = change
        // A copy saved since is not what was sent. No validator is recorded for it, so the next sync downloads it.
        confirmed.marker.confirmedRemoteRev = finding(copy, for: change) == .arrived ? copy.revision : nil
        confirmed.marker.confirmedRemoteHash = nil
        confirmed.marker.confirmedAt = environment.now()
        confirmed.marker.isConflicted = false
        confirmed.marker.uploadRecoveryIssue = nil
        confirmed = try PendingUploadQueue.update(confirmed, environment: environment.queue)
        _ = try CloudDatabaseSaver.recoverConfirmed(confirmed, reference: reference, environment: environment)
    }

    /// Sends the same encrypted bytes again, only over the file that was just checked.
    /// The lost request may still land, but it carries these same bytes.
    static func sendAgain(_ change: PendingUploadQueue.StoredMarker, reference: DatabaseReference, copy: CloudCopy,
                          environment: CloudDatabaseSaver.Environment = .live) async throws -> CloudDatabaseSaver.PendingUploadPushResult? {
        guard hasEnded(change, queue: environment.queue), finding(copy, for: change) == .notArrived else {
            throw SaveError.saveContextUnavailable
        }
        let background = await environment.beginBackgroundTask("CloudKeyChangeRetry")
        var ready = change
        ready.marker.attemptIsFenced = true
        ready.marker.isConflicted = false
        ready.marker.uploadRecoveryIssue = nil
        ready.marker.expectedRev = copy.revision
        ready.marker.baseRev = copy.revision
        ready.marker.remoteBaseSHA512 = copy.sha512
        do {
            ready = try PendingUploadQueue.update(ready, environment: environment.queue)
            let result = try await CloudDatabaseSaver.deliver(ready, reference: reference, environment: environment)
            await environment.endBackgroundTask(background)
            return result
        } catch {
            await environment.endBackgroundTask(background)
            throw error
        }
    }

    /// Gives up the change after keeping its bytes as a backup. The file on this device still opens with the old key.
    static func discard(_ change: PendingUploadQueue.StoredMarker, reference: DatabaseReference, keepingCacheBackup: Bool = false,
                        environment: CloudDatabaseSaver.Environment = .live) throws {
        try PendingUploadQueue.withCommitLock(for: reference.id, environment: environment.queue) {
            guard hasEnded(change, queue: environment.queue) else { throw PendingUploadQueue.UpdateError.markerChanged }
            // The change holds no edits of its own, so a payload that is already gone must not block the way out.
            if let payload = try? PendingUploadQueue.readImmutablePayload(change, environment: environment.queue) {
                try CloudSyncCoordinator.retainBackup(of: payload, for: reference)
            }
            if keepingCacheBackup {
                try CloudSyncCoordinator.retainBackup(of: environment.readData(environment.cacheURL(reference)), for: reference)
            }
            guard try PendingUploadQueue.dropIfUnchanged(change, retiringUnresolved: true, environment: environment.queue) else {
                throw PendingUploadQueue.UpdateError.markerChanged
            }
        }
    }

    private static func hasEnded(_ change: PendingUploadQueue.StoredMarker, queue: PendingUploadQueue.Environment) -> Bool {
        guard let attempt = change.marker.uploadAttemptID else { return false }
        return !CloudDatabaseSaver.LiveUploads.shared.attempts(database: change.marker.databaseId).contains(attempt)
            && PendingUploadQueue.leasedAttempts([attempt], environment: queue).isEmpty
    }
}
