# Cloud Views

**Scope:** the cloud file and folder browser, the manual WebDAV and FTP connect forms, and Cloud Recovery. Folder-wide UI rules are in `../AGENTS.md`.

## Ownership

- `CloudFileBrowserView` is iOS only; the Mac connects and browses through `MacConnectServerSheet` and `MacRemoteBrowserViewController`. It picks the manual form from the provider's connect seam (`WebDAVConnecting` or `FTPConnecting`); other providers use hosted sign-in.

## Invariants

### Browsing and connecting

- Google Drive uses the OAuth Picker on iOS and returns directly into the existing database selection callback. It has no folder browser.
- Each browser `NavigationStack` is `.id(session.selectedAccountID)`, so switching accounts drops pushed folder IDs that belong to the old account.
- A selection callback captures the listing's account ID and resolves it through `CloudFileBrowserSession.selectionAccount(matching:)`. A pick from a superseded account's listing must not be attributed to the current one.
- Nextcloud is not a provider: its Add Database entry (iOS) and Connect to Server segment (Mac) open the WebDAV form with `isNextcloud`, which builds the `remote.php/dav/files/<user>/` address (`NextcloudAddress`) and then applies the same HTTPS checks. The saved database is a WebDAV database. On iOS the chosen `CloudImportSource` is the browser sheet's item, so the Nextcloud mode cannot go stale in separate view state.
- The client-certificate file importer is attached to the form, not to a row that appears conditionally, and the chosen file and passphrase are cleared whenever the form or sheet ends.
- Both connect forms block Cancel and interactive dismissal while connecting, and on disappearance invalidate the form and clear the password. A late provider result cannot call back into a dismissed form; credentials a provider already persisted stay.

### Cloud Recovery

- Cloud Recovery works without a session or a registered database: it opens from the cloud account settings, from Database Details or Settings for a cloud reference, and on Mac from File ▸ Cloud Recovery. A failed export never clears a pending request.
- Export verifies retained ciphertext without restoring secrets or granting deletion consent. Before listing, recovery preserves byte-verified finalized legacy payloads under the journal commit lock so the existing export action can read them.
- An unconfirmed key change replaces the open database with `CloudKeyCheckScreen` until it is checked; the prompts live only there. Open Read-Only appears only after a check that did not settle the change. Read-only then shows `CloudKeyCheckBanner` (`MacDatabaseStatus` on the Mac) instead of the merge and pending-upload notices, which cannot settle it. The unlock form says to use the old key. A first refused key only asks again; “neither key” needs a second refusal.
- Uploads of a removed database offer export and confirmed discard. Uploads of a listed one offer only export here; Merge and Discard stay with the database.
- Creation entries expose retry only for prepared records, confirmed discard for prepared and attempting records, local completion only for confirmed receipts, and exact encrypted export for all unfinished phases. An unknown attempt is never retried. Discard compares the displayed snapshot under the creation locks before removing it; an attempt's confirmation says the file may already exist and asks for export first.
- Completed records stay hidden. An unreadable record gets its own entry, with export of any encrypted copy and confirmed discard, and never blocks the readable ones.
- A recovery view owns one creation lifetime for its whole presentation. Native sheet teardown cancels it synchronously, before any delayed view disappearance; a dismissed recovery cannot dispatch another creation or finish local registration.
- Opening Cloud Recovery completes confirmed creations whose database is already registered and retries cleanup of redundant ciphertext for durably completed creations; cleanup failure does not prevent listing the remaining records.

## Tests

- UI classes are in `CloudSyncUITests.swift` and `WebDAVSyncUITests.swift`; `WebDAVAddFlowUITests` also checks that the Nextcloud row reaches Connect Nextcloud. `CloudImportSource` order is in `DatabaseListViewModelTests`.

## See also

- `../AGENTS.md`, `../../Services/Cloud/AGENTS.md`
