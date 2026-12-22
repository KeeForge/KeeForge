# Services

**Scope:** the integration layer between app logic and the outside world: App Group storage, files and bookmarks, cloud providers, Keychain, system APIs, AutoFill helpers. This file holds the rules that span subfolders; read the subfolder's `AGENTS.md` before changing it.

## Ownership

- `Persistence/DatabaseListStore`: the persisted database list (`DatabaseReference`), cache and backup locations, and the AutoFill database selection. Nothing else writes `database-list.json`.
- `Persistence/LocalDatabaseSaver`: every save whose target is a file on this device, including the AutoFill extension's save into a cloud database's cached copy.
- `Cloud/CloudDatabaseSaver`: the app's save of a cloud-backed database. `Cloud/CloudSyncCoordinator`: download-before-open and every replacement of a cloud cache file.
- `AutoFill/AutoFillSaveCoordinator`: the extension-safe save of a new entry; the local saver owns the cloud journal that covers its cache replacement.

## Invariants

### Targets and platforms

- The AutoFill extensions compile only an explicit list of service and view files, held twice in `../../project.yml` between the `SHARED AUTOFILL ALLOW-LIST` markers under `KeeForgeAutoFill` and `KeeForgeMacAutoFill`. Edit both together, same paths in the same order, or one platform's extension silently diverges; `../../ci_scripts/validate_architecture.py` checks that they are identical.
- A file on that list, and everything it references, must be extension-safe on both platforms: no app-only types or APIs, no dependency on a file that is not also listed, and it must compile for iOS and macOS.
- Every other service compiles into both apps, so it must build on iOS and macOS. The exceptions are the `Services` excludes of the `KeeForge` and `KeeForgeMac` targets in `../../project.yml`: macOS-only files left out of the iOS app, and the Dropbox and OneDrive providers left out of the Mac app. A new platform-only file needs an exclude there or a file-wide `#if os()`.

### Compatibility with shipped installs

- These are read by installs already on devices; do not rename or reshape them: the App Group `group.com.keevault.shared`, the Keychain group `com.keevault.sharedkeychain` (first in every target's `keychain-access-groups`, see `Security/AGENTS.md`) and its item naming, stored bookmark data, `database-list.json`, the cache directories (`databases/`, `cloud-cache/`), the backup layout (`Library/Application Support/backups/<database id>/yyyyMMdd-HHmmss-uuuuuu.kdbx`, UTC, plus the retained `yyyyMMdd-HHmmss-uuuuuu-autofill.kdbx` backups that pruning skips), `pending-uploads/<database id>/`, and `pending-local-saves/<database UUID>/`.
- All App Group access goes through `Persistence/AppGroupContainer`. What may be written there is in `Persistence/AGENTS.md`.
- A persisted type that gains a non-optional field needs a hand-written decoder default. The database list decodes all-or-nothing (a throw shows an empty list) and an undecodable upload marker is skipped, leaving its save uncovered.

### Save paths

- Both savers share one sequence: read the stored bytes, gate on `SaveBaseline`, encrypt, write a timestamped backup of the bytes being replaced, replace, refresh the App Group cached copy, prune backups to the 5 newest (`DatabaseListStore.pruneBackups`). Keep the backup ahead of the replace.
- `SaveBaseline` is the content overwrite gate: stored bytes must hash (SHA-512) to what the session opened, or to the diverged copy a merge already folded into the draft. Anything else returns `.conflict` with the stored bytes; never widen it. `LocalDatabaseSaver` checks the hash again inside its coordinated replace, so a coordinated write that landed while it encrypted conflicts too.
- A local save checks the file itself. A cloud save checks the cached copy the same way, then retains a journal whose delivery verifies the remote baseline before uploading; the provider's conditional write is the last gate. Details in `Cloud/AGENTS.md`.
- A rekey or encryption-settings change must reopen the produced bytes with the write key before anything is replaced or uploaded (`SaveError.reencryptionVerificationFailed`). After a rekey upload, a failed local apply is `SaveError.rekeyAppliedRemotely`, because the remote already needs the new key.
- The extension never uploads. Its save of a cloud database goes through `LocalDatabaseSaver` into the cache and leaves a pending-upload marker for the app to drain. Until then the cache is the only copy of that save, so every path that replaces a cloud cache must back it up first when a marker is queued. Marker rules are in `Cloud/AGENTS.md`.
- Mac AutoFill cannot open a bookmarked local file. It saves passkey registrations to the encrypted shared copy and `Persistence/PendingLocalSaveStore`; after the app unlocks the database, `DatabaseViewModel.mergePendingLocalSaves` merges and writes that change to the original file. Pending local saves are separate from cloud upload markers.
- `PendingLocalSaveStore` alone owns pending-local state: provisional publication, durable admission, exact encrypted-source exports, key epochs and permanent write revocation. A local coordinated accessor holds its owner lock across the last revocation/receipt check and replacement. Removing a database does not authorize destroying unresolved AutoFill changes.
- Local commit truth is observed inside the coordinated accessor. Apply the known installed SHA and key state even after a final sync or coordination error; an unknown effect never proves a pre-replacement failure. Stop automatic resends and expose explicit local recovery, without changing cloud upload semantics.
- `CloudSyncCoordinator` is the third backup writer: it backs up the cache before a sync-down or a finished upload replaces not-yet-uploaded bytes, in the same directory and filename shape so the restore list sorts all of them together.
- A save that lands where the cache already is (cloud reference, or a database with no bookmark) must not rewrite the cache a second time; that reopens the window where the cache and its marker disagree.

### Egress

- The root `AGENTS.md` lists all allowed network egress; add none without updating it. The extensions make no network requests.

## See also

- `AppSupport/AGENTS.md`, `AutoFill/AGENTS.md`, `BrowserBridge/AGENTS.md`, `Cloud/AGENTS.md`, `Persistence/AGENTS.md`, `Security/AGENTS.md`, `SSHAgent/AGENTS.md`
- `../../AutoFillExtension/AGENTS.md`: the extension target and its platform limits
- `../ViewModels/AGENTS.md`: session-side save, conflict, merge, and rekey rules
- `../../KeeForgeMac/SECURITY.md`, `../../docs/threat-model.md`
