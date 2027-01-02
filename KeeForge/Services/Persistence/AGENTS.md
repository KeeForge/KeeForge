# Persistence Services

**Scope:** the database list, the App Group container, cached copies and backups, bookmark and file access, local saves, database creation and export. The save-path split and the on-disk compatibility boundary are in `../AGENTS.md`.

## Ownership

- `DatabaseListStore.locateDatabaseFile(for:)`: the one place a local bookmark is resolved, classified, refreshed, or healed. `DatabaseFileAccess` is the reader built on it (cloud references read the cached copy).
- `SharedVaultStore`: the cache directory paths and the pre-list single-database storage that `DatabaseListStore` migrates from. Its `cacheDatabaseCopy(_:sourceURL:)` is legacy and called only by tests; production cache writes go through `DatabaseListStore.cacheDatabaseCopy(_:for:)`.

## Invariants

### App Group container

- Resolve shared storage through `AppGroupContainer.url` / `.defaults`. Never call `FileManager.containerURL(forSecurityApplicationGroupIdentifier:)` or `UserDefaults(suiteName:)` anywhere else.
- Reason: `KeeForgeMacTests` is hosted by the real signed Mac app, so an unredirected unit test would delete the developer's own list, backups, and upload markers. `AppGroupContainer` redirects both in unit-test hosts only; a UI test's app keeps the real container so the extension process can share it.
- Never write key material, master passwords, session keys, or decrypted vault content to the container or the shared suite. Database bytes there are always the encrypted KDBX payload, written `.atomicProtected`.
- Keep the container to what the app and extension actually share. Plaintext metadata only the app needs belongs in the app sandbox; on macOS that already applies to cloud account records (`SharedVaultStore.cloudAccountDefaults`) and the favicon cache.
- `AppGroupGuardrailTests` pins `SharedVaultStore`'s write surface (cache directories under the container, only `.kdbx` payloads cached unchanged, only a bookmark blob and filename in defaults). Extend it when adding a writer to the container.
- Automatic cloud key-file bookmark renewal defers while the upload journal is nonempty, checked under the nonblocking commit lock, so it cannot invalidate a pending marker's binding. The resolved URL remains usable when renewal is deferred.

### Database list

- Production mutations use `DatabaseListStore` field intents and their authorization; whole-row setup is restricted to `testUpsert` in DEBUG with a redirected test container. A field-specific setter rereads the stored reference inside its coordinated accessor.
- Plain list edits (nickname, Quick Launch, read-only, sync policy, AutoFill destination group, order) and `markDatabaseOpened` wait for the list lock before coordinating, so a concurrent list writer delays them instead of dropping them.
- `remove(observed:)` owns removal: it validates the captured reference under coordinated registry access and revokes the local owner before publishing removal. A failed or unconfirmed registry publication retains keys, cache, sources and identities; a write proven not to land also withdraws the revocation. The system identity index is asynchronous and best effort.
- `databases` and the other read-only accessors reuse the last decode of `database-list.json` (`RegistrySnapshotCache`) only while `stat` reports the same file, size and times. Mutations and the coordinated readers never use it: they reread the file inside their accessor. Every registry writer publishes by rename; one that rewrote the file in place must still change its size or modification time, or invalidate the snapshot.
- Explicit cloud removal may retain independently verified encrypted recovery copies for an unresolved ordinary attempt. A detached journal fences registration of the same remote file until its copies are discarded; an undecodable record fences nothing.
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
- Write a newly generated key file to a path the user chose only after `KeyFileOverwriteGuard.check` passes. A rekey that then fails or is cancelled would otherwise leave a database and its backups without their key.
- Key-file bookmarks on macOS are created and refreshed with `.securityScopeAllowOnlyReadAccess`; database bookmarks retain write access. Resolution accepts both read-only and previously stored writable key-file bookmarks.
- `AutoFillKeyFileAccess` (Mac) hands the AutoFill extension plain key-file bookmarks, which any process that has them can use until the Mac restarts and which carry the access their creator holds. Keep them only in the Keychain group shared with AutoFill, never in the App Group and with no fallback when the Keychain refuses. Make them only at launch, from a read-only bookmark, and never when this process can write to the file: after the user picks a file, the app can write to it until it quits, so a new key file reaches AutoFill at the next launch. A grant counts only for the exact key-file bookmark it was made from. Removing a database, turning its AutoFill off or choosing another key file calls `removeOutdated()`; `refresh` calls it too, because the list can change while it runs.
- `relinkLocalDatabase(observed:to:)` changes only the file-identity fields, so the id, key file, Keychain key, AutoFill settings, and backups survive. It checks the observed preference and selected target under coordinated registry/target access and a nonblocking owner, refuses a trashed or already claimed pick, and returns nil for cloud and KeeForge-only references.
- A Documents-resident reference (direct child of the iOS app's Documents, never nested) is identified by `Documents/<filename>`, because a Finder replace is delete plus recopy. Only then may a failed or trashed resolution rebind, and only to a file with the KDBX magic that no other resident reference resolves to.
- `rebindBookmarkData` and `rederiveDocumentsIdentity` mutate only their own fields on the stored copy. Never resolve a non-resident bookmark on those paths; it may be a file provider that blocks.
- Scanner resolution carries only its own durably renewed or rebound reference into identity and cache reconciliation; Documents healing requires the exact observed reference.
- A missing Documents file never removes its reference. `isDocumentsFileMissing(for:)` is a side-effect-free probe; removal is the user's action.
- Removing a Documents-resident reference never deletes its file. `remove(observed:)` first durably records hashes of the file's metadata and contents in an app-local file (not the App Group), refuses the removal if that write fails, and takes the record back if the removal is not published. The scanner registers only through `addDiscoveredDocumentsFile(url:)`, which skips a file that still matches. An explicit `add(url:)` durably clears the record before publishing its row and restores it if the row is not published, so it stays the recovery path. Vault bytes are hashed only before the registry lock, because other mutations fail rather than wait for it; under the lock a `stat` revalidates.

### Saves, backups, creation

- After replacing a local database file, a failed refresh of its separate AutoFill cache does not undo the save. `LocalDatabaseSaver` removes the older copy so AutoFill cannot fill stale credentials; if both refresh and removal fail, the saved file remains authoritative and a later unlock or save can refresh the cache. The list can renew the bookmark between the replacement and that refresh; both steps follow it only to the file the save installed (`installedTarget`).
- `LocalDatabaseSaver` step order and the `SaveBaseline` gate are in `../AGENTS.md`. Under `-ui-testing` only (`UI_TEST_LOCAL_SAVE_CONFLICT_COUNT`), the saver can rewrite the file with real divergent bytes before the hash check, so UI tests conflict and merge against a real file (`../../../KeeForgeUITests/AGENTS.md`).
- The header a save writes over comes from the bytes the baseline just matched (`LocalDatabaseSaver.saveHeader`). Only an ordinary save of the exact version this process last opened or saved skips the KDF, taking the inner fields from `SessionHeaderStore` and the binary pool from the draft; merges, recovery, shared-copy saves, KDBX 3.1 and the AutoFill extension parse the file in full. The store is memory only and holds no key, inner stream key or attachment. Only an unlock creates an entry, the session's lock forgets it, and a save only advances an existing one, so a save that finishes after the lock leaves nothing behind. Every save still rotates the seeds and KDF salt.
- `SavedDigests` may reuse a digest only for bytes identical to ones the save hashed itself. Every later observation still reads the file; never skip the read.
- The staged replacement is written outside the picked folder: file-scoped security access may not allow creating a sibling temp file.
- `recentBackups` and pruning sort by filename, and `DatabaseExportService` parses the date out of it, so any new backup writer must use the shape in `../AGENTS.md`. A retained backup appends `DatabaseListStore.retainedBackupSuffix` before the extension; pruning never removes it.
- Export filenames carry a "KeeForge copy" or "backup" suffix with a timestamp, so exporting into the source folder never overwrites the original.
- Database creation registers the reference only after the durable copy exists (file written, or cloud `createFile` returned), and validates for duplicates before writing. Its verification re-parse runs under `KDFExecutionPolicy.autoFillExtension`, so a new database never exceeds what the extension can open.
- File-provider reads that may never answer go through `CoordinatedFileReader.performBlocking(timeout:)`. The underlying call can still finish later; only the first result is delivered.
- App background tasks for saves, uploads and creation go through `AppBackgroundTaskManager` (via `LocalDatabaseSaver.Environment.live`); extensions get `.invalid`. Its expiry ends the task, since iOS terminates an app whose task outlives its time, but never cancels the work: an upload cut off mid-request stays uncertain under the journal rules (`../Cloud/AGENTS.md`).

### Pending-local ownership (`PendingLocalSaveStore`)

- Each Mac AutoFill save to a bookmarked local database is retained until the app merges it into the original file. The extension records the encrypted result before replacing its shared copy; while a source is pending, cache refresh must not replace the copy AutoFill serves.
- Sources are immutable (unique UUID directory, timestamp `.kdbx` name; legacy flat files stay readable). Receipts bind path, inode and SHA-512. Merge, export and cleanup use captured receipts, never the mutable cache; discard touches only its captured snapshot and needs separate confirmation.
- Owner state lives under `pending-local-save-owners/<database UUID>/` (stable `.lock` flock, versioned nonsecret `owner.json`, removal `.tombstone`), outside the payload tree.
- Lock order: list lock → file coordination → owner flock. Owner code never takes the list lock, awaits, parses KDBX or runs a KDF under the flock. Code inside a coordinated accessor may take the list lock only with `try`, never a blocking wait.
- Main-actor code never takes the owner flock synchronously (`hasSaves`, `recovery`, `requiresConflictRecovery` run detached): a writer holds it across file-provider IO and fsyncs.
- Every ordinary local save is admitted (empty receipts) before encryption and released only by observed completion or proof of no replacement. A known committed outcome may be superseded by the next ordinary save of exactly that installed target and SHA; unknown outcomes keep recovery and block later automatic saves.
- Routine platform limits are not uncertainty: a user-picked file's refused or unsupported folder sync is best effort (`synchronizeUserFileDirectory`), and a denied App Group moves all state to `AppGroupContainer.url`'s fallback.
- Removal (`DatabaseListStore.remove(observed:)`) checks for unresolved work under the flock before writing the tombstone; a registry write proven not to land withdraws the revocation (`withdrawRemoval`), so a still-listed database stays writable. Only confirmed registry removal permits cleanup.
- Merge admission, master-key evidence, read-key and cache publication each recheck the captured reference, epoch, installed target identity and exact ciphertext under the owner lock before their effect; a timeout or closed permit never proves an effect did not happen.
- Durable writes are bounded by an existing accessible anchor and never fsync the anchor's external parent. Payloads and owner files use mode 0600 and, on iOS, complete file protection. Durable helpers live in `CoordinatedFileReader.swift`.
- Compare, bound or record a file path only through `resolvingSymlinks(_:)` (`CoordinatedFileReader.swift`), never `resolvingSymlinksInPath()`. A device's container is `/private/var/...`, and Foundation drops `/private` only from a path that exists, so a folder about to be created would not lie inside its own container. Both spell an existing path the same, which recorded `TargetIdentity` paths rely on. `standardizedFileURL` drops `/private` the same way, so take a lexical spelling from `standardized`. Pending-source observation also compares `/var` and `/private/var` as aliases because directory enumeration on macOS can return either spelling. The unit-test container does not reproduce the `/private` split; `PendingLocalSaveTests` sets `AppGroupContainer.containerOverrideForTesting` for that.

## Tests

- `KeychainMigrationTests` also covers migration from the single-database storage.
- `AppGroupIsolationTests` fails if the unit-test redirect stops applying.

## See also

- `../AGENTS.md`: save paths, compatibility boundary, allow-list rules
- `../Cloud/AGENTS.md`: cloud cache replacement and upload markers
- `../../../AutoFillExtension/AGENTS.md`: which file the extension opens a database from
- `../../../KeeForgeMac/SECURITY.md`: Mac sandbox and bookmark entitlements
