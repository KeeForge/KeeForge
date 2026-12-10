# Cloud Services

**Scope:** the provider abstraction, the cloud-backed open and save pipeline, and the pending-upload queue that carries an AutoFill save to the remote. The shared save sequence and `SaveBaseline` are in `../AGENTS.md`.

## Ownership

- `CloudProvider` is the only boundary the rest of the app talks to; SDK and protocol behavior stays behind it. The WebDAV and FTP protocol clients are the `RemoteFileTransports` package (`../../../Packages/RemoteFileTransports/AGENTS.md`); the two providers own credentials, account ids, conflict handling, and every message. `WebDAVError+CloudProvider.swift` holds the WebDAV messages and must keep `.networkUnavailable` and `.serviceUnavailable` for the failures `isLikelyOffline` treats as offline. `CloudProviderRegistry.provider(for:)` resolves one, including the UI-test doubles.
- `CloudSyncModels`: the persisted shapes. Concurrency uses one opaque `rev`; each provider maps its own validator onto it (Dropbox rev, OneDrive cTag/eTag, WebDAV ETag, FTP `sha256:` of the bytes).
- Pure journal decisions gate delivery and confirmed reconciliation; the saver executes their declared effects against actual storage and provider observations.
- `CloudSyncCoordinator`: when an open contacts the provider, and every replacement of a cloud cache file (`downloadLatestCopy` and confirmed journal recovery).
- `PendingUploadQueue` (compiled into the extensions): marker storage. `PendingUploadDrainer` (app only): the only uploader of markers. Draining goes through `DatabaseListViewModel.drainPendingUploadsOnAppActive()` and `pushPendingChanges(for:)`, which Sync Now calls first; the second instance the app owner holds (`KeeForgeApp` on iOS, `AppDelegate` on Mac) only observes the AutoFill notification. `PendingUploadRecovery`: finds a conflicted marker's bytes for a merge.

## Invariants

### Platform scope

- iOS offers Dropbox, OneDrive, WebDAV, FTP, and Google Drive when `GOOGLE_DRIVE_ENABLED=YES` and its iOS OAuth client and redirect scheme are configured. Google Drive uses the hosted file picker for existing files, and create-only conflict copies target My Drive root. It is not a New Database destination. The Mac app offers WebDAV and FTP only (`CloudProviderKind.isAvailableOnCurrentPlatform`).
- Dropbox and OneDrive are not built into the Mac app: both provider files are excluded from `KeeForgeMac` in `../../../project.yml`, `SwiftyDropbox` and `MSAL` are off that target (MSAL is an embedded framework that ships whole), `provider(for:)` returns nil for them, and `handleOpenURL` returns false. The macOS branches inside those two files are uncompiled and untested.
- Re-enabling either means restoring its source, package, URL scheme and Info.plist keys (`DropboxAppKey`, `OneDriveClientID`, `OneDriveRedirectURI`) together, plus for OneDrive the MSAL keychain group, then regenerating the Developer ID profiles.

### Provider contract

- `createFile` is create-only on every provider and must never replace an existing file; database creation and conflict copies depend on it. It must not filter by extension either: a conflict copy keeps the database's own extension.
- `listFiles` filters through `CloudFile.isListed`. Dropbox's server-side search filter must be dropped when `includesAllFiles` is set. FTP never lists its own scratch files (`isScratchName`): one opened as a database could later be swept.
- `download` returns the metadata of the bytes it wrote, or nil when the transport cannot say. After a download, record only the metadata returned by the transfer. If it cannot identify the bytes, clear the recorded validators. A matching modification date alone cannot skip a download.
- Journal confirmation publishes the rev and hash returned by the provider, clearing either field when the result omits it. If the remaining validators cannot establish the remote baseline, the next upload verifies the remote bytes.
- A provider whose `getMetadata` must transfer the file sets `metadataProbeTransfersContent` (FTP), which exempts it from the open-probe deadline.

### Conflict verification

- Missing or weak revision evidence requires a downloaded SHA match against the recorded remote base before dispatch. An uncertain attempt never gains resend permission from metadata or byte equality.
- The app save rebases instead of conflicting only when the remote bytes hash to a state `SaveBaseline` covers, at the divergence gate and after a provider 412, with exactly one retry. The retry's rev is read before the byte check so an edit in between fails `If-Match`. Bytes that differ always conflict.
- The pending-upload push uses the plain gate; it has no baseline.
- The backup is written before the upload, so a local failure cannot leave the remote advanced and the save reported as failed.
- `CloudDatabaseSaver` reads the cached copy's header through `LocalDatabaseSaver.saveHeader` like the local saver: the session's recorded version skips the full parse, and a merge (`mergeContext` or `reconciledRemoteSHA512`) always parses in full. Only a replaced cache from an ordinary save advances the recorded version, and only while the session's entry still exists (not after a lock); a rekey leaves the cache to delivery and records nothing.
- Known residue, not hidden: WebDAV sends `If-Match` only for strong ETags; a OneDrive upload session (over 4 MiB) checks it at session creation, not commit; FTP has no conditional write. Google Drive requires a readable revision history ending at the observed revision before comparing the journal-approved revision and MD5 immediately before dispatch. New selections require readable revision history. A history failure before dispatch keeps an existing save queued and reports why it could not be sent. After the write, revision history and the current head must confirm delivery. A concurrent revision can be overwritten before detection. Conflicts after dispatch, missing receipts and unverified revision history retain the fenced journal and immutable export; no automatic resend or clean confirmation follows. Read the site comment before attempting a fix.

### Opening and cache replacement

- `syncIfNeededForOpen` under `CloudSyncPolicy.manual` returns the cache without resolving a provider, unless no cache exists. Explicit requests pass `honorsManualSyncPolicy: false`. The policy only gates checking: saves and drains still upload, and the save's gate catches a remote that moved meanwhile.
- The metadata probe races `openProbeDeadline` only when a cache can stand in; a miss is treated as offline. With no cache it waits out the transport.
- `downloadLatestCopy` pins the existing cache with a hard link before the transfer and before listing markers, then publishes with a coordinated replace conditioned on the pinned inode. A save that lands mid-download then makes the sync fall back to the cache instead of reverting it.
- Do not move the pin after the download (it would pin the newer save and replace it), and do not use a rename-aside (the cache path would be empty during the transfer).
- Sync-downs of one cache file run one at a time in the process (`CacheDownloadLock`); overlapping ones would pin the same inode, and the later publish would refuse the earlier one as a concurrent save. App saves and the AutoFill extension stay outside the lock, so the pin still guards against them. A sync that waited may pin only the cache it saw before waiting or the one the previous sync-down published; anything else is a save from the wait, and it falls back to the cache. Each sync-down returns the bytes it staged, read before its publish, so its data and metadata describe the same download. A waiter whose task is cancelled leaves the queue at once and never downloads.
- Cache replacement backs up the superseded bytes before overwrite when pending work needs protection. Confirmed journal recovery only restores a verified predecessor or missing cache; unrelated divergent bytes remain untouched. A failed backup aborts replacement.
- Cloud state learned across an `await` is written with the captured reference and metadata through `DatabaseListStore.updateCloudSyncMetadata`, not `update(_:)`. Its coordinated CAS preserves unrelated fields, rejects a changed target, factors, head or epoch, and reports a visible but unconfirmed publication separately.

### Durable cloud journal

- App saves publish an immutable encrypted payload and durable intent before replacing the shared cache. A successful local save means cached and queued, not remote delivery. Local/AutoFill replacement truth and revocation remain owned by the local saver.
- Explicit creation discard accepts only the exact prepared or attempting snapshot the user saw, under target and operation locks, and never an attempt this process is still sending (`CloudFileCreationCoordinator` tracks live attempts). It durably removes the record before cleaning its ciphertext; changed records remain untouched. Recovery asks for export before discarding an attempt, which may exist remotely.
- A creation conflict is proven (`CloudUploadFailure` `.rejected`) only where no write of ours can have committed: FTP's destination checks before the rename, a WebDAV PROPFIND that finds the name before any PUT, a Dropbox `add` conflict on the first send (a POST URLSession does not resend), and a OneDrive conflict at upload-session creation. A WebDAV 412, a Dropbox conflict after a retried server error, a OneDrive chunk conflict and errors once an FTP rename starts remain uncertain: the conflicting file may be our own resent write. A proven conflict deletes a new database's record (its form still holds everything); a conflict copy keeps its prepared record as the durable copy until a numbered sibling completes.
- FTP creation keeps its record prepared on session setup or other failures before the target rename.
- `CloudJournalDecision` is the extension-safe pure admission/transition policy, including delivery eligibility and confirmed head/epoch/descendant reconciliation. Adapters supply storage observations and execute declared dispatch/acknowledgement/retirement effects. Adapters own filesystem/provider effects. Dispatch requires a durable attempt UUID; only an actual response confirms delivery. Generic errors, remote equality, changed revisions and missing files never settle an uncertain attempt or authorize retransmission.
- Marker generations are CAS protected. Confirmed delivery verifies the exact cache/head/epoch, reconfirms cache and registry durability, transfers predecessor ancestry and durably removes the marker before deleting its payload. Failure retains recovery evidence; confirmed reconciliation never uploads again.
- An `.attempting` marker blocks mutation, except that an ordinary app save chains onto an attempt this process is still sending. `CloudDatabaseSaver.LiveUploads` registers each attempt before the attempting write and ends it after the delivery's last journal effect; admission reads it after the journal, and once more if an attempt ended in between, so a listed attempt was live when its marker was read. The new commit must descend from every attempt it chains onto through `predecessorOperationID`. Delivery retains it while any sibling is attempting, and the parent's confirmation hands it the confirmed revision. An ordinary attempt that ends without proof (`CloudUploadFailure.provesNoCommit` false, any non-preflight `CloudUploadRecovery`, a generic error), or one delivery finds that `LiveUploads` does not list, becomes `.unresolved` (`attemptOutcomeUnknown`) and marks the journal conflicted. It and its descendants are never sent again and block the next ordinary save. Only an explicit merge (a source like any other, retired by the source handoff) or `discardConflictedPendingUploads` (retained backup first, then the marker and every journal descendant) retires one; both drop it through `dropIfUnchanged(retiringUnresolved:)`. Discard skips an attempt still `.attempting`. Rekey attempts stay `.attempting` and keep export as their only recovery. Rekey, re-encryption and merge saves never chain, and neither does AutoFill, which cannot see the registry.
- Cache reads and credential filling remain available when recovery fails. Mutations use strict journal reads; unknown formats and unreadable owners fail closed. A pending journal prevents sync-down from overwriting the shared copy.
- Cloud cache/key publication validates captured reference epoch/date and current ciphertext under cache coordination, immediate try-list, immediate try-commit and local revocation ownership. No provider calls or awaits occur under those locks. Keychain callbacks are keychain-only; legacy reference cleanup runs after release. App and AutoFill run coordination, full cache hashing and keychain-only publication off the main actor through the shared bounded worker and per-action permit. Cancellation/timeout closes an unclaimed permit; a claimed effect retains authority until completion and cannot be described as no-effect.
- Resolve an owned payload’s relative path before retiring its marker. Legacy markers have no owned payload to resolve. App Group path comparisons treat the iOS sandbox path aliases as the same location.
- Stable commit leases live outside the payload directory. Owner code never waits for a list lock while another path holds it and waits for the lease: reverse acquisition must be immediate try and release on contention.
- Shipped marker decoding remains supported. Legacy finalized payloads are snapshotted before overwrite. `preserveLegacyPayloads` also identifies a legacy marker with no recorded payload hash from the cache: a false-phase (1.23 AutoFill, killed before its cache replacement) marker whose cache still holds its base is retired, any other becomes a conflicted legacy finalized payload of the cache's bytes. Only an unreadable cache leaves one unidentified, and discard can still clear it. There are no migrations for intermediate unshipped journal schemas.
- Metadata can avoid a byte download only through a content-identifying revision declared by the adapter or a matching recorded content digest. WebDAV weak/Last-Modified validators do not identify bytes; FTP’s hash revision does and avoids a second probe transfer. Write guarantees remain separate from this metadata evidence.
- Dropbox and OneDrive replacement content uploads have no application-level retry or uncertain range fallback; shipped create-only behavior is unchanged. OneDrive session setup and reads retain their separate retry policies. URLSession or an intermediary may retry PUT after a lost response, so a later WebDAV or OneDrive rejection cannot prove an earlier write did not commit. FTP preflight mismatch proves no target install, while post-rename failures remain uncertain. Effective write guarantees describe provider limits, including weak WebDAV validators, large OneDrive uploads and FTP preflight-only writes.

### Journal binding

- New cloud markers capture their operation and original database, provider/account/file identity, factor-preference fingerprint and head/epoch/date before any upload. Confirmed rekey reconciliation coordinates cache and registry together, then immediately tries the list, commit and local-owner locks; it rechecks the exact marker and original or already-installed binding before key or cache effects. A failed or unconfirmed publication retains its journal and known ciphertext. Legacy and unknown bindings do not grant automatic delivery authority; authenticated legacy merge and export remain separately verified recovery paths.
- Explicit key-file selection may rebind only ready ordinary markers under the commit lock. Persist authority for both the current and selected preference before publishing the registry, then retire the old authority after confirmed publication. A partial transition blocks delivery until the current registry is durably reconfirmed and its matching authority retained. Uncertain, rekey and legacy records require recovery instead.

### Persisted shapes

- Never persist a rendered sentence. A sync failure is stored as a `CloudSyncIssue` code and localized at display time; new error types conform to `CloudSyncIssueConvertible`. Only `.unknown` carries text.
- `CloudSyncIssue`, `CloudSyncPolicy`, and `PendingUploadQueue.Marker` decode by hand and must keep tolerating older and unknown values (reason in `../AGENTS.md`).

### Credentials and transport

- `CloudTokenStore` holds the Dropbox refresh token, Google Drive’s per-account AppAuth state, and WebDAV/FTP credentials as Keychain items in the group named by `CloudKeychainAccessGroup` in the app `Info.plist`, `AfterFirstUnlockThisDeviceOnly`, with no biometric gate. It is not compiled into the extensions.
- Drive callers can stop waiting independently of the shared token refresh. Refresh results remain bound to the credential generation and account lifetime.
- OneDrive tokens live in MSAL's own cache: keychain group `com.microsoft.adalcache` on iOS (second in `KeeForge.entitlements`), `com.microsoft.identity.universalstorage` on macOS (not declared today).
- WebDAV requires `https` unless the user set `allowsUnencryptedHTTP`; FTP always requires `allowsUnencryptedFTP`, because the password travels in the clear. Keep both opt-ins explicit. ATS allows arbitrary loads for user-entered hosts, so this code is the only enforcement.
- WebDAV refuses cross-origin redirects and never forwards credentials.
- FTP command arguments containing CR, LF, or NUL are rejected (checked per Unicode scalar), and passive data connections go to the control host, never an address the server advertises.
- Both rules above, and the response size caps, are enforced inside `RemoteFileTransports`; keep them there.
- WebDAV file ids and folder paths are decoded, server-relative strings. Never percent-decode them again; encode each segment once when building a URL. OneDrive's `graphURL(path:queryItems:)` takes an already-encoded path for the same reason.
- FTP never writes the database in place or deletes it first: upload to a hidden temporary name, re-check the target's hash, rename over it. A server that refuses to rename onto an existing file gets the database set aside as `.keeforge-backup` and restored on any failure. The stale-upload sweep never touches those backups, since one may be a database's only copy.
- `OAuth2Error.unknown` maps to `.networkUnavailable` on purpose: only the Dropbox refresh token is stored, so an offline call fails at the OAuth stage. Replacement uploads do not retry a lost response, even with `strictConflict`; shipped create-only behavior is unchanged.
- OneDrive errors map by Graph error `code` before HTTP status, never by message text. `createFile` always uses an upload session, because the simple `PUT` has no create-only mode.

## Tests

- `CloudDatabaseSaverTests`, `CloudSyncCoordinatorTests`, `CloudSyncModelsTests`, `CloudProviderRegistryTests`, `CloudTokenStoreTests`, `CloudAccountStoreTests`.
- Markers: `PendingUploadQueueTests`, `PendingUploadDrainerTests` (also the rekey cutoff), `PendingUploadRecoveryTests`; the AutoFill side in `CredentialProviderSaveTests`.
- Providers: `WebDAVCloudProviderTests`, `WebDAVErrorMessageTests`, `FTPCloudProviderTests`. The WebDAV and FTP clients, their parsers, and the address rules are tested in `../../../Packages/RemoteFileTransports`. `DropboxCloudProviderTests` and `OneDriveCloudProviderTests` import the SDKs and are excluded from `KeeForgeMacTests`; run them on iOS.
- Session-side sync and merge: `DatabaseViewModelCloudSyncTests`.
- Google Drive authorization/transport and durable delivery: `GoogleDrivePickerSelectionTests`, `GoogleDriveCloudProviderTests`, and the Google Drive AutoFill case in `KDBXCompatibilityTests`.

## See also

- `../AGENTS.md`, `../Persistence/AGENTS.md`, `../Security/AGENTS.md`
- `../../ViewModels/AGENTS.md`: merge, rekey, Sync Now, and when markers are merged or refused
- `../../Views/Cloud/AGENTS.md`, `../../../KeeForgeMac/SECURITY.md`, `../../../docs/threat-model.md`

- SDK transport tests use a real client with a unique intercepted host. Replacement upload failure retains its actual journal attempt even when a response was lost or a conflict was returned.

- A conflicted confirmed delivery remains owned by confirmation recovery; discard cannot retire it. Only verified local reconciliation may durably retire its journal and payload.

- Explicit sync/reload can read a remote snapshot while retaining the pending cache and immutable sources. Resolution carries captured source identities in RAM only; it is not installed-cache or key-publication authority. A merge records the exact remote byte baseline and consumes only captured unchanged sources after durable output. Modern missing/corrupt payloads block mutation while valid cached reads remain available.

- An explicit cloud merge authenticates every captured immutable source and the remote snapshot before obtaining a single-invocation RAM context. The context binds the original reference, actual cache head/inode/SHA, source generations and owner epoch; the remote baseline stays separate. It rechecks under cache coordination, immediate try-list, commit lease and local owner before replacement and exact source handoff. Cancellation before claim revokes it; a claimed replacement is not described as no-effect. New sources, changed authority or uncertainty retain ownership. It grants neither Keychain publication nor generic adoption of the current cache.

- Cloud-open authentication distinguishes published metadata from a CAS mismatch. The mismatch's current reference is diagnostic state, never authority for ciphertext read before it; the final key fence still validates the original authenticated tuple. Fresh reads after full settlement remain independent of that obsolete invocation.

- A merge defers only its own enqueue notification until its source handoff has exited coordination/list/commit/owner locks; final action cleanup emits an unconsumed notification if handoff was skipped. The RAM context consumes that callback once. Ordinary saves retain their existing notification timing. Independent preclaim lease contention remains recovery, without waiting in reverse lock order, retries or re-encryption; postclaim failures retain ownership. Stage/errno observers are memory-only diagnostics and never reenter owners or authorize effects.

- Clearing a reconciled marker's expected/base revision also removes permission to use the reference's old content hash as a shortcut. Equality between the reconciled baseline and predecessor/cache SHA does not bind that hash to those bytes; delivery downloads and checks the reconciled SHA. Existing content-identifying revision or bound-hash shortcuts remain available when marker validators have not been cleared.

- A confirmed rekey reconciliation signals only its weak, operation-scoped live ticket after journal retirement. The ticket carries no secret and does not authorize key publication.

- App-owned ordinary cloud saves carry a nonsecret operation ticket through encryption and preparation so later key effects can identify their own installed head.
- Delivery of an already-bound ordinary journal tolerates enabling read-only while retaining its other identity, factor and epoch checks. Rekey authority remains strict; legacy markers surface as conflicts once identified, and none authorizes delivery.

- Creation intents use a separate journal and immutable ciphertext. Exact destination and operation locks serialize preparation and byte-for-byte CAS transitions; prepared, attempting, confirmed and completed are the only phases. The attempting write must be durable before dispatch, and only the live response can supply a receipt. An exact CAS can restore prepared only on this invocation's affirmative pre-dispatch proof from the app-owned provider-resolution guards or a provider's credential/client resolution before dispatch; later response errors never grant that proof. No network operation runs under these locks. The creation coordinator records the response before cancellation; new database receipts resume through local registration, while conflict-copy receipts complete without a registry write. Recovery lists unfinished creations, offers only prepared retry and confirmed local completion, and preserves attempted records without blind resend.

- A durably completed creation retains its receipt as an idempotency record but removes its redundant encrypted copies. Cloud Recovery reconfirms the completed record before retrying interrupted cleanup; unfinished creations retain both copies.

- Production code lists creation records through `listCreationsForRecovery`, which returns readable records and unreadable ones separately; one bad record never blocks unrelated work. An unreadable record reserves only the provider/account/target it still names, or its own operation ID; one that names nothing can never be retried or completed. Recovery lists it with its encrypted copy and discards it only while its bytes match what the user saw. Export, retry and confirmed local completion read the selected operation directly; exact record locks and CAS still govern completion.
- A confirmed new-database record whose row (its own fresh id, same provider/account/file) exists was registered by that operation: Finish and the Recovery sweep complete it without re-registering, even after the row changed. Confirmed removal of that database deletes its confirmed and completed creation records. Prepared and attempting payloads, including conflict copies, leave only through explicit discard or batch cleanup.

- Cancellation after recording an attempt but before dispatch restores that exact attempt to prepared; if restoration is not confirmed, it stays uncertain and retains its payload.

- Numbered conflict-copy attempts share an operation batch ID. A durably completed receipt permits cleanup only of unchanged prepared siblings in that batch with the same provider, account and payload digest; uncertain attempts and unrelated batches remain owned. Recovery retries interrupted cleanup.
