# Cloud Views

**Scope:** the cloud file and folder browser and the manual WebDAV and FTP connect forms. Folder-wide UI rules are in `../AGENTS.md`.

## Ownership

- `CloudFileBrowserView` (iOS only; the Mac connects and browses through `MacConnectServerSheet` and `MacRemoteBrowserViewController`) picks the manual form from the provider's connect seam (`WebDAVConnecting` or `FTPConnecting`); other providers use hosted sign-in. Connection logic is in `WebDAVConnectViewModel` / `FTPConnectViewModel`, listing and selection in `CloudFileBrowserSession` and `CloudFolderBrowserViewModel`.

## Invariants

- Google Drive uses the OAuth Picker on iOS and returns directly into the existing database selection callback. It has no folder browser. Cloud Recovery exposes a verified encrypted export for unconfirmed writes.

- Each browser `NavigationStack` is `.id(session.selectedAccountID)`, so switching accounts drops pushed folder IDs that belong to the old account.
- A selection callback captures the listing's account ID and resolves it through `CloudFileBrowserSession.selectionAccount(matching:)`. A pick from a superseded account's listing must not be attributed to the current one.
- Nextcloud is not a provider: its Add Database entry (iOS) and Connect to Server segment (Mac), each listed just before WebDAV, open the WebDAV form with `isNextcloud`, which builds the `remote.php/dav/files/<user>/` address (`NextcloudAddress`) and then applies the same HTTPS checks. The saved database is a WebDAV database. On iOS the chosen `CloudImportSource` is the browser sheet's item, so the Nextcloud mode cannot go stale in separate view state.
- `WebDAVClientCertificateView` manages a connected account's client certificate from Cloud account settings; its rows are shared with both WebDAV connect forms. The file importer is attached to the form, not to a row that appears conditionally. The chosen file and passphrase are cleared whenever the form or sheet ends.
- Both connect forms block Cancel and interactive dismissal while connecting, and on disappearance invalidate the form and clear the password. A late provider result cannot call back into a dismissed form; credentials a provider already persisted stay.

## Tests

- `WebDAVConnectViewModelTests`, `WebDAVClientCertificateViewModelTests` (in `WebDAVClientCertificateTests.swift`), `FTPConnectViewModelTests`, `CloudFileBrowserViewModelTests`. UI classes are in `CloudSyncUITests.swift` and `WebDAVSyncUITests.swift` (`CloudBrowserSmokeUITests`, `WebDAVAddFlowUITests`, `WebDAVConnectErrorUITests`); `WebDAVAddFlowUITests` also checks that the Nextcloud row reaches Connect Nextcloud. `CloudImportSource` order is in `DatabaseListViewModelTests`.

## See also

- `../AGENTS.md`, `../../Services/Cloud/AGENTS.md`

- Cloud Recovery is accessible from Cloud account settings even while databases are locked. Export verifies retained ciphertext without restoring secrets or granting deletion consent. Before listing, it preserves byte-verified finalized legacy payloads under the journal commit lock so the existing export action can read them. Creation entries expose retry only for prepared records, confirmed discard for prepared and attempting records, local completion only for confirmed receipts, and exact encrypted export for all unfinished phases. Discard compares the displayed snapshot under the creation locks before removing it; an attempt's confirmation says the file may already exist and asks for export first. Unknown attempts are never retried, completed records stay hidden, and unreadable records get their own entry with export of any encrypted copy and confirmed discard, while readable records stay exportable or eligible for confirmed local completion.

- The native Mac File → Cloud Recovery command exposes the Databases window’s recovery sheet independently of database registration; Database Settings also exposes it for an existing cloud reference. The launcher sheet owner handles its presentation and teardown.

- A recovery view owns one creation lifetime for its whole presentation. Native sheet teardown cancels it synchronously, before any delayed view disappearance; a dismissed recovery cannot dispatch another creation or finish local registration.

- Opening Cloud Recovery completes confirmed creations whose database is already registered and retries cleanup of redundant ciphertext for durably completed creations; cleanup failure does not prevent listing remaining recovery records.
