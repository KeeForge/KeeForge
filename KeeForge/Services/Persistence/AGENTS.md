# Persistence Services

**Scope:** the database list, the App Group container, cached copies and backups, bookmark and file access, local saves, database creation and export. The save-path split and the on-disk compatibility boundary are in `../AGENTS.md`.

## Ownership

- `AppGroupContainer`: the only resolver of the App Group directory and the shared `UserDefaults` suite.
- `DatabaseListStore`: source of truth for known databases and everything derived from a `DatabaseReference`: where its file, cache, and backups are, which database AutoFill uses, and the consequences of removing a database or turning its AutoFill off.
- `DatabaseListStore.locateDatabaseFile(for:)`: the one place a local bookmark is resolved, classified, refreshed, or healed. `DatabaseFileAccess` is the reader built on it (cloud references read the cached copy).
- `LocalDatabaseSaver`: local saves; also declares `SaveBaseline`, `EncryptionSettingsChange`, and `SaveError`, which `../Cloud/CloudDatabaseSaver` shares.
- `SharedVaultStore`: the cache directory paths and the pre-list single-database storage that `DatabaseListStore` migrates from. Its `cacheDatabaseCopy(_:sourceURL:)` is legacy and called only by tests; production cache writes go through `DatabaseListStore.cacheDatabaseCopy(_:for:)`.

## Invariants

### App Group container

- Resolve shared storage through `AppGroupContainer.url` / `.defaults`. Never call `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)` or `UserDefaults(suiteName:)` anywhere else.
- Reason: `KeeForgeMacTests` is hosted by the real signed Mac app, so an unredirected unit test operates on the developer's own container, and `DatabaseListStore.clearAll()` in `setUp` deletes the list, backups, and upload markers. `AppGroupContainer` redirects both when `XCTestConfigurationFilePath` is set (unit-test hosts only; a UI test's app keeps the real container so the extension process can share it).
- Never write key material, master passwords, session keys, or decrypted vault content to the container or the shared suite. Database bytes there are always the encrypted KDBX payload, written `.atomicProtected`.
- Keep the container to what the app and extension actually share. Plaintext metadata only the app needs belongs in the app sandbox; on macOS that already applies to cloud account records (`SharedVaultStore.cloudAccountDefaults`) and the favicon cache.
- `AppGroupGuardrailTests` pins `SharedVaultStore`'s write surface (cache directories under the container, only `.kdbx` payloads cached unchanged, only a bookmark blob and filename in defaults). Extend it when adding a writer to the container.
- `AppGroupContainer.url` absorbs a denied group into a temporary directory. Only `resolvedURL` reports the denial, and only `../AppSupport/MacTransitionNoticeService` should need it.
- Automatic cloud key-file bookmark renewal defers while the upload journal is nonempty, checked under the nonblocking commit lock, so it cannot invalidate a pending marker's binding. The resolved URL remains usable when renewal is deferred.

### Database list

- Production mutations use `DatabaseListStore` field intents and their authorization; whole-row setup is restricted to `testUpsert` in DEBUG with a redirected test container. A field-specific setter rereads the stored reference inside its coordinated accessor.
- Plain list edits (nickname, Quick Launch, read-only, sync policy, AutoFill destination group, order) and `markDatabaseOpened` wait for the list lock before coordinating, so a concurrent list writer delays them instead of dropping them.
- Code that learns cloud state across an `await` passes the captured reference and metadata to `updateCloudSyncMetadata`, never `update(_:)` (`../Cloud/AGENTS.md`).
- `remove(observed:)` owns removal: it validates the captured reference under coordinated registry access and revokes the local owner before publishing removal. A failed or unconfirmed registry publication retains keys, cache, sources and identities; a write proven not to land also withdraws the revocation. The system identity index is asynchronous and best effort.
- `databases` and the other read-only accessors reuse the last decode of `database-list.json` (`RegistrySnapshotCache`) only while `stat` reports the same device, inode, size and nanosecond modification and status-change times as the descriptor it was read from. Every registry writer in either process publishes by rename (a new inode), and this process's writes and `clearAll()` also drop the snapshot. A missing or undecodable file is never cached. Mutations and the coordinated readers never use it: they reread the file inside their accessor. A new writer that rewrites the file in place must still change its size or modification time, or invalidate the snapshot.
- Explicit cloud removal may retain independently verified encrypted recovery copies for an unresolved ordinary attempt. A detached journal fences registration of the same remote file.
- A database with AutoFill disabled can never be `activeAutoFillDatabaseID` or `defaultAutoFillDatabase`; the setter refuses it.
- AutoFill participation compares the observed reference before publishing and enqueues identity removal only after a confirmed durable disable; the system index is asynchronous and is not a cross-process registry transaction.
- Legacy keychain-filename cleanup compares the captured preference under registry coordination and a nonblocking pending-local owner lock; an unconfirmed publication does not report success.
- The fallback key-file association writer compares the captured preference and hardware configuration under an idle owner authorization; it reports unconfirmed registry publication separately from rejection.
- Coordinated key-file preference and bookmark publication paths try the list and pending-local owner locks rather than waiting inside the accessor; their receipt and recovery checks still govern publication.
- Hardware-key changes compare the captured preference and hardware setting under an idle owner authorization; any old quick-unlock deletion happens inside that authorization before the registry write and a later failure reports the possible key effect.
- App-only creation coordinates its cache and registry together, holds the nonblocking pending-local owner across both writes, and retains the cache on a registry failure or uncertainty. An existing cache or row is not authority to retry the operation.
- A cloud reference's cache path derives from provider, account, and a hash of the file id (`cacheLocation(for:)`). Local references use `databases/<id>.kdbx`. For a KeeForge-only database (no bookmark, not cloud) that file is the database itself, not a copy.

### Bookmarks and file identity

- Bookmarks follow file identity. After a Files-app Delete or Replace the bookmark still resolves, to the old copy in the trash. `locateDatabaseFile(for:)` reports it as `.inTrash`; no path may read, write, cache, or re-bookmark that copy.
- macOS creates and resolves bookmarks with `.withSecurityScope` (a plain bookmark grants no access after relaunch, and fails silently); iOS uses no options. The macOS plain-resolve fallback exists for bookmark data stored without the option.
- A newly generated key file is written to a path the user chose only after `KeyFileOverwriteGuard.check` passes: it refuses a file a listed database's key-file bookmark resolves to, or whose bytes are the key file the session opened with. A rekey that then fails or is cancelled would otherwise leave the database and its backups without their key.
- Key-file bookmarks on macOS are created and refreshed with `.securityScopeAllowOnlyReadAccess`; database bookmarks retain write access. Resolution accepts both read-only and previously stored writable key-file bookmarks.
- `relinkLocalDatabase(observed:to:)` changes only `bookmarkData`, `filename`, `isDocumentsResident`, and `hasUnverifiedRelink`, so the id, key file, Keychain key, AutoFill settings, and backups survive. It checks the observed preference and selected target under coordinated registry/target access and a nonblocking owner, refuses a trashed or already claimed pick, and returns nil for cloud and KeeForge-only references.
- A Documents-resident reference (direct child of the iOS app's Documents, never nested) is identified by `Documents/<filename>`, because a Finder replace is delete plus recopy. Only then may a failed or trashed resolution rebind, and only to a file with the KDBX magic that no other resident reference resolves to.
- `rebindBookmarkData` and `rederiveDocumentsIdentity` mutate only their own fields on the stored copy. Never resolve a non-resident bookmark on those paths; it may be a file provider that blocks.
- Scanner resolution carries only its own durably renewed or rebound reference into identity and cache reconciliation; Documents healing requires the exact observed reference.
- A missing Documents file never removes its reference. `isDocumentsFileMissing(for:)` is a side-effect-free probe; removal is the user's action.
- `DocumentsVaultScanner` claims only top-level regular files with the 8-byte KDBX magic, so key files and notes dropped beside a database are left alone. It runs off the main thread on iOS scene activation.
- Removing a Documents-resident reference never deletes its file. `remove(observed:)` durably writes SHA-256 hashes of the file's name, size, and modification date and of its contents, plus its inode and status-change time, to an app-local file (not the App Group) before revocation and the list write, refuses the removal if that write fails, and takes the record back if the removal is not published. It finds the file through the reference's bookmark, so an unscanned rename is still covered. The scanner registers only through `addDiscoveredDocumentsFile(url:)`, which skips a file that still matches. Vault bytes are hashed only before the registry lock (other mutations fail rather than wait for it), and only when a record shares the metadata but not the inode and status-change time; under the lock a `stat` revalidates, and a file that changed in between waits for the next scan. A changed file or an explicit `add(url:)` lists it again. The explicit add durably clears the record before publishing its row, fails if it cannot, and restores the record if the row is not published, so it stays the recovery path for a record a failed rollback left behind. `clearAll()` forgets them all.

### Saves, backups, creation

- After replacing a local database file, a failed refresh of its separate AutoFill cache does not undo the save. `LocalDatabaseSaver` removes the older copy so AutoFill cannot fill stale credentials; if both refresh and removal fail, the saved file remains authoritative and a later unlock or save can refresh the cache.
- `LocalDatabaseSaver` step order and the `SaveBaseline` gate are in `../AGENTS.md`. Under `-ui-testing` only (`UI_TEST_LOCAL_SAVE_CONFLICT_COUNT`), the saver can rewrite the file with real divergent bytes before the hash check, so UI tests conflict and merge against a real file (`../../../KeeForgeUITests/AGENTS.md`).
- The header a save writes over comes from the bytes the baseline just matched. An ordinary save of the version this process last opened or saved takes it without the key: `KDBXContainer.readHeader` for the outer header, the inner stream ID and unknown inner-header fields from `LocalDatabaseSaver.SessionHeaderStore` (keyed by database and that version's SHA-512), and the binary pool from the draft (`saveHeader(for:currentData:sessionFields:extractHeader:)`). Everything else parses the file in full with the session key, as before: no recorded version or a different one, a draft without a pool, KDBX 3.1, a merge (`reconciledRemoteSHA512`), a pending-save or recovery token, a shared-copy save, and the AutoFill extension, which neither records nor reads the store. The store is memory only, holds no key, inner stream key or attachment. Only an unlock creates an entry and the session's lock forgets it; a save only advances an existing entry (`SessionHeaderStore.advance`, checked under the same lock as `forget`), so a save that finishes after the lock cannot leave fields behind. A rekey or encryption-settings change still reopens the produced bytes with the write key, and every save still rotates the seeds and KDF salt.
- Within one `LocalDatabaseSaver.save`, `SavedDigests` hashes the replaced and the new bytes once each; every later observation (admission, the coordinated baseline and owner checks, the installed-bytes check, completion, cache refresh) still reads the file and reuses a digest only for byte-identical bytes. Remember only bytes the save hashed itself; never skip the read.
- The staged replacement is written outside the picked folder: file-scoped security access may not allow creating a sibling temp file.
- Backups are `yyyyMMdd-HHmmss-uuuuuu.kdbx` in UTC. `recentBackups` and pruning sort by filename, and `DatabaseExportService` parses the date out of it, so any new backup writer must use the same shape. A retained backup appends `DatabaseListStore.retainedBackupSuffix` before the extension; pruning never removes it.
- Export filenames carry a "KeeForge copy" or "backup" suffix with a timestamp, so exporting into the source folder never overwrites the original.
- Database creation registers the reference only after the durable copy exists (file written, or cloud `createFile` returned), and validates for duplicates before writing. Its verification re-parse runs under `KDFExecutionPolicy.autoFillExtension`, so a new database never exceeds what the extension can open.
- A cloud creation's row (its own fresh id, same provider, account and file) proves that operation registered it: Finish completes the record without rewriting that row, even after a master key change. Confirmed removal of a cloud database deletes the confirmed and completed creation records that registered it (`PendingUploadQueue.retireCreations(forDatabase:)`).
- File-provider reads that may never answer go through `CoordinatedFileReader.performBlocking(timeout:)`. The underlying call can still finish later; only the first result is delivered.
- App background tasks for saves, uploads and creation go through `AppBackgroundTaskManager` (via `LocalDatabaseSaver.Environment.live`); extensions get `.invalid`. Its expiry ends the task, since iOS terminates an app whose task outlives its time, and the caller's later end is a no-op. Expiry never cancels the work: it is suspended with the app, and an upload cut off mid-request stays uncertain under the journal rules (`../Cloud/AGENTS.md`).

### Pending-local ownership (`PendingLocalSaveStore`)

- Purpose: retain each Mac AutoFill save to a bookmarked local database under `pending-local-saves/<database UUID>/` until the app merges it into the original file. The extension records the encrypted result before replacing its shared copy; while a source is pending, cache refresh must not replace the copy AutoFill serves.
- Sources are immutable (unique UUID directory, timestamp `.kdbx` name; legacy flat files stay readable). Receipts bind path, inode and SHA-512. Merge, export and cleanup use captured receipts, never the mutable cache; discard touches only its captured snapshot and needs separate confirmation.
- Owner state lives under `pending-local-save-owners/<database UUID>/` (stable `.lock` flock, versioned nonsecret `owner.json`, removal `.tombstone`), outside the payload tree.
- Lock order: list lock → file coordination → owner flock. Owner code never takes the list lock, awaits, parses KDBX or runs a KDF under the flock. Code inside a coordinated accessor may take the list lock only with `try`, never a blocking wait.
- Main-actor code never takes the owner flock synchronously (`hasSaves`, `recovery`, `requiresConflictRecovery` run detached): a writer holds it across file-provider IO and fsyncs.
- Every ordinary local save is admitted (empty receipts) before encryption and released only by observed completion or proof of no replacement. A known committed outcome may be superseded by the next ordinary save of exactly that installed target and SHA; unknown outcomes keep recovery and block later automatic saves.
- Routine platform limits are not uncertainty: a user-picked file's refused or unsupported folder sync is best effort (`synchronizeUserFileDirectory`), and a denied App Group moves all state to `AppGroupContainer.url`'s fallback.
- Removal (`DatabaseListStore.remove(observed:)`) checks for unresolved work under the flock before writing the tombstone; a registry write proven not to land withdraws the revocation (`withdrawRemoval`), so a still-listed database stays writable. Only confirmed registry removal permits cleanup.
- Merge admission, master-key evidence, read-key and cache publication each recheck the captured reference, epoch, installed target identity and exact ciphertext under the owner lock before their effect; a timeout or closed permit never proves an effect did not happen.
- Durable writes are bounded by an existing accessible anchor and never fsync the anchor's external parent. Payloads and owner files use mode 0600 and, on iOS, complete file protection. Durable helpers live in `CoordinatedFileReader.swift`.
- Compare, bound or record a file path only through `resolvingSymlinks(_:)` (`CoordinatedFileReader.swift`), never `resolvingSymlinksInPath()`. A device's container is `/private/var/...`, and Foundation drops `/private` only from a path that exists, so a folder about to be created would not lie inside its own container. For an existing path both spell it the same, which recorded `TargetIdentity` paths rely on. `standardizedFileURL` drops `/private` the same way, so take a lexical spelling from `standardized`. Pending-source observation also compares `/var` and `/private/var` as aliases because directory enumeration on macOS can return either spelling. The unit-test container is reached through a symlink, which does not reproduce the `/private` split; `PendingLocalSaveTests` sets `AppGroupContainer.containerOverrideForTesting` to a `/private`-spelled container for that.

## Tests

- `DatabaseListStoreTests`, `LocalDatabaseSaverTests`, `PendingLocalSaveTests`, `SharedVaultStoreTests`, `SecurityScopedBookmarkManagerTests`, `DocumentsVaultScannerTests`, `DatabaseCreationServiceTests`, `DatabaseExportServiceTests`.
- `AppGroupGuardrailTests` (write surface) and `AppGroupIsolationTests` (fails if the unit-test redirect stops applying).
- Migration from the single-database storage, including the legacy Keychain filename: `KeychainMigrationTests`.

## See also

- `../AGENTS.md`: save paths, compatibility boundary, allow-list rules
- `../Cloud/AGENTS.md`: cloud cache replacement and upload markers
- `../../../AutoFillExtension/AGENTS.md`: which file the extension opens a database from
- `../../../KeeForgeMac/SECURITY.md`: Mac sandbox and bookmark entitlements
