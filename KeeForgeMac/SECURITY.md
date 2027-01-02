# macOS Security Model

Maintained security boundaries and limitations for the native Mac app and its
AutoFill extension. Update this document when the implementation changes.
Vulnerability reporting belongs in the [root security policy](../SECURITY.md);
release verification belongs in [the direct-distribution release reference](../.agents/skills/prepare-release/references/direct-distribution.md).

## Secrets in memory

The Mac app uses the shared [EncryptedValue](../KeeForge/Models/EncryptedValue.swift)
model: passwords, TOTP secrets, and passkey private keys are sealed with a
per-session AES-GCM key. [DatabaseSessionStore](../KeeForge/ViewModels/DatabaseSessionStore.swift)
owns sessions by database UUID, each with its own key and authentication grant.
This is logical isolation within one process; each open database has its own
window and session. The passkey PEM is removed from ordinary custom
fields and decrypted when needed for signing. Lock clears only the owning
session's key, composite key, parsed tree, draft, attachment pool, and retained
key-file data from the [database session](../KeeForge/ViewModels/DatabaseViewModel.swift).

While a database window shows its unlock form, the
[form](../KeeForge/ViewModels/MacUnlockFormModel.swift) clears the typed master
password before each attempt runs, by password or Touch ID, and drops it whenever
the window shows a page that can neither show nor clear it (opening, recovery,
unavailable). It keeps a chosen key file's bytes across failed attempts so the
user need not pick it again. Unlocking, Clear (also of the database's associated
key file, for that attempt), a new pick, a cleared or changed key-file
association, every lock of that session (including Cancel while opening) and
closing the window wipe them with `SecureWipe`. Once a key file picked in the
form has itself unlocked the database, the form saves it as the database's key
file the way Set Key File does: a read-only bookmark and the file's name in the
database list, never its bytes. It saves only while the list still holds the
key file and master-key change the attempt started from, so a Change Master
Key or a newer key-file choice, finished or still running, is never
overwritten. A failed or superseded
attempt, a Touch ID unlock, or Clear for that attempt saves nothing.

Reconnect for a WebDAV or FTP database (recovery page, status card, notice,
including a cached copy opened while the saved sign-in is rejected) shows the Connect to Server form as a sheet on that window, prefilled with the
stored server address and username but never the password. It accepts only the
reference's own account, so a mistyped address cannot attach another account's
credential, and a successful connect replaces that account's Keychain item. The
sheet closes, and its password is dropped, on lock and window close. The unlock password field never copies, cuts,
drags or serves its text to Services, and neither field offers completion or a
content type that Passwords would fill.

Discarding a conflicted AutoFill upload has two entry points: the Databases
window's row and Database ▸ Discard Pending Upload… in an unlocked database
window. Both go through `CloudSyncCoordinator.discardConflictedPendingUploads`,
which backs up the cached copy before dropping a marker it protects and keeps
the marker if the backup fails. The window's command is refused while the draft
is unsaved, a save runs, the editor or a sheet is open; its alert defaults to
Cancel, ends on lock and close, and drops an answer once any of those holds.
It is also refused in a read-only window, while an earlier discard runs (which
also holds Merge Changes and Push), and when the session opened the conflicted
AutoFill save itself from the cached copy, whose next save would upload it again.

The Databases window owns its native New Database, Connect to Server and remote
browser sheets through [MacDatabasesSheets](App/MacDatabasesSheets.swift).
New master passwords stay in `DatabaseCreationViewModel` until creation succeeds
or the sheet ends; cancel and window close clear them and reject late results.
Local creation writes the prepared encrypted bytes directly to the save-panel
URL, then registers the database and its encrypted shared cache. Key-file creation
writes only to the chosen URL, wipes the generated buffer, then reads and bookmarks
that file; cancelling database creation leaves the user-saved key file in place.

[MacConnectServerSheet](App/MacConnectServerSheet.swift) also serves Reconnect
through [MacServerReconnectSheet](App/MacServerReconnectSheet.swift), retaining the
same account-ID check. Server passwords live only in the shared connect models;
end and late results clear them, and Cancel/Escape are blocked while connecting.
The launcher prefills the latest connected account's address and username, never
its password; only the account ID is remembered outside the existing account and
token stores. WebDAV requires HTTPS unless Allow Unencrypted HTTP is enabled,
and always with a client certificate, whose file and passphrase are cleared like the
password.
Both FTP plaintext and concurrent-save warnings appear while unencrypted FTP is
allowed. The browser binds listings and selections to its account and drops stale
loads on account replacement or end; it has no account menu. Provider credentials
use `CloudTokenStore` with AfterFirstUnlockThisDeviceOnly protection.

Biometric unlock stores composite keys in the Keychain, not raw master passwords.
[KeychainService](../KeeForge/Services/Security/KeychainService.swift) uses the
Data Protection Keychain with `WhenUnlockedThisDeviceOnly` and
`biometryCurrentSet` access control, or on the Mac
`[.biometryCurrentSet, .or, .companion]`, which also admits an authorized Apple
Watch (see "Lock and unlock lifecycle"). The app and extension share the
team-prefixed `com.keevault.sharedkeychain` group. It must remain the first
keychain access group: items written without an explicit `kSecAttrAccessGroup`
land there.

The model has the same residual limitations on iOS and macOS:

- Other user-defined protected custom fields remain plaintext strings in
  `customFields`.
- Protected values inside unrecognized XML are retained as plaintext in opaque
  fragments for round-tripping.
- Decrypted Swift `String` and `Data` copies cannot all be reliably zeroized.
  [SecureWipe](../Packages/KDBXKit/Sources/KDBXKit/SecureWipe.swift) wipes app-owned key-derivation
  and encryption intermediates, but does not control framework-owned copies,
  raw key-file data, or every parser/signing temporary.

Session-key encryption does not protect any unlocked vault from an attacker who
can inspect the process's memory: process compromise exposes every unlocked
database. Clearing session references is not a promise that every earlier
plaintext copy has been overwritten.

## Shared storage

The App Group `group.com.keevault.shared` carries encrypted database caches,
bookmarks, database references, shared settings, and synchronization metadata
needed by the app and extension. It must never hold master passwords, composite
or session keys, or decrypted vault contents. Shared metadata is not encrypted
by the KDBX password; filenames and database references remain sensitive.

Keep app-only plaintext metadata in the Mac app's own sandbox:

- [FaviconService](../KeeForge/Services/AppSupport/FaviconService.swift) puts its
  per-domain disk cache in Application Support on macOS, with a temporary-directory
  fallback. iOS shares that cache with AutoFill through the App Group. The Mac
  extension has no network entitlement and cannot re-fetch missing icons.
- [CloudAccountStore](../KeeForge/Services/Cloud/CloudAccountStore.swift) uses
  app-local defaults on macOS. Account display names and server paths do not
  belong in shared defaults; the extension does not need these account records.

[MacWindowRestorationStore](../KeeForge/Services/AppSupport/MacWindowRestorationStore.swift)
defines versionless JSON storage under `MacWindowRestoration` in injected app-local
UserDefaults, outside the App Group suite. It stores ordered database UUIDs and
window frames, Databases-window visibility and frame, and an optional frontmost
database UUID. It has no fields for sessions, unlocked state, keys, authentication
grants, passwords, search text, selected entries/groups/tags, editor drafts,
enrollment URIs, database titles, paths, or bookmarks. UUIDs are resolved against
the database list and planned windows are always locked.

`MacWindowCoordinator` is its only writer and the only owner of top-level frames:
database windows and the Databases window have no AppKit frame autosave and are
not restorable through AppKit state restoration. It records the topology when a
database window opens, closes for good, moves, resizes (once, at the end of a live
resize), is minimized or comes to the front, and when the Databases window is
shown, moved or closed. Nothing is recorded until launch has restored the previous
topology, so a launch presentation or an early quit cannot overwrite it.

On launch, after the transition notice and What's New, each recorded database that
is still in the list and supported comes back as a new, locked session in its own
window, with its frame fitted to the current screens; the recorded frontmost one is
fronted. Missing, removed and unsupported databases are skipped silently.
Restoration only shows the unlock screen: it never authenticates, reads no stored
key, and registers each window as restoring, so the automatic Touch ID prompt stays
off until the user turns to that window with a click or key press in it, or opens
that database again explicitly (Databases window, Open, Quick Access or a file).
That first deliberate interaction itself asks for one automatic attempt, even in a
window that is already key.
Restoration takes precedence over Quick Launch, which runs only when no window was
restored and no file arrived. A file that arrives at launch for a restored database
fronts that window instead of opening a second one.

On quit, including logout and restart, the coordinator first waits out every
write in flight, locked sessions included, then asks about each window's
unsaved write in turn, front window first, with the close prompt, collecting every
answer before writing anything. A session it asks about holds a pending lock, as a
window-close prompt does, until the quit ends. A window whose editor still holds fields is asked
first, fronted, through the editor's own lock prompt (Save and Lock, Discard and
Lock, Keep Editing), and the quit goes on once that window has locked. Keep
Editing, Cancel, or a failed save or key or settings change cancels the quit with
every window, session and draft as it was. Only when every
window has settled does the store keep the pre-quit topology and stop recording,
so the closes that termination brings never save an empty set. Don't Save leaves
the unsaved draft as it was answered for to end with the process; work added to
that window while a later prompt is up stops the quit. Removing a database from
the list also removes its split geometry and its entry in the record.

The Databases window, or that database's own locked window on its recovery
page, refuses to remove a database whose session has unsaved work (a dirty
draft, an editor holding fields, or a write in flight) and says to save or close
its window first, because removal retires the session unconditionally. Both ask
before removing, check again after the confirmation (the database window also
checks that the same window still owns the database), and run the same cleanup.
The alerts are native sheets queued per window: a refusal raised as the
confirmation ends waits for it and is never dropped, and closing the window ends
them unanswered.
A reference that vanishes outside the app still force-retires its session.

[DatabaseListStore](../KeeForge/Services/Persistence/DatabaseListStore.swift)
owns production cache writes, scoped by database UUID for local caches and by
provider, account, and file ID for cloud caches. Backups, pending uploads, and
saved unlock keys are also scoped per database; sessions retain their own save
baselines and cloud revisions. [AppGroupGuardrailTests](../KeeForgeTests/AppGroupGuardrailTests.swift)
cover the narrower legacy `SharedVaultStore` cache/bookmark surface; they are not
an exhaustive audit of every App Group writer.
[AppGroupIsolationTests](../KeeForgeTests/AppGroupIsolationTests.swift) protect
unit tests from reaching the user's real shared container.

## Group and icon sheets

The window's [MacWorkspaceSheets](App/MacWorkspaceSheets.swift) owns the group
form, its nested parent/icon pickers, and the entry icon sheet. A parent pick
changes only the form. Save stages the fields and validated move in one draft
before one save; self, descendant and Recycle Bin destinations are refused in
[DatabaseViewModel](../KeeForge/ViewModels/DatabaseViewModel.swift). Cancelling the group form or an unconfirmed icon selection writes
nothing. The separate custom-icon manager saves immediately. Lock ends and clears the forms and nested sheets and cancels pending
favicon downloads through [MacIconPickerModel](../KeeForge/ViewModels/MacIconPickerModel.swift).
A favicon explicitly downloaded by the user still sends only the website domain
to DuckDuckGo through the existing service, independently of automatic-icon
settings. Once an icon is staged, its save continues even if the sheet closes.

## Import and export

`MacPasswordImportSheet` reads the Apple Passwords CSV once, in place, from the
`NSOpenPanel` URL through `PasswordImportViewModel`'s size-limited off-main loader.
It never copies the CSV. The plaintext preview is discarded after import, when
the sheet closes, and on lock or invalidation; a late read cannot restore it.
Import is refused while locked, read-only, saving, or the workspace is frozen by
an inline editor. The source CSV stays where the user picked it; the form and
result remind the user to delete it after checking the imported entries.

`MacDatabaseExporter` reads only encrypted KDBX bytes from the current local file,
server cache, or a backup through `DatabaseExportService`, and writes directly to
the `NSSavePanel` destination without staging a temporary file. All Mac export
entry points use this exporter. File ▸ Export remains available from a locked
database window when its encrypted copy is readable; it needs no unlock key.
The export error alert shows the system's reason.

Passkeys move out through the system's credential exchange on macOS 26 and
later. Passkeys, passwords, verification codes, notes, custom fields, credit
cards, Wi-Fi networks and SSH keys come in on macOS 26.4 and later, the first to report a passkey's FIDO2
extension state; on earlier versions the import asks for an update and reads
nothing. An import arrives as an `ASCredentialExchangeActivity` in
`AppDelegate`; `MacWindowCoordinator` binds it to the targeted database window,
or to the first window unlocked within five minutes, and that window's sheet
reads the export once, off the main actor, into a preview. Only P-256 passkeys
are imported, as new entries in the group the user picks; passkeys the database
already holds, unsupported keys, passkeys with extension state such as a PRF
secret, which KeeForge can neither store nor use, and field references are
skipped and listed. Each other item becomes one new entry of ordinary, protected
where sensitive, KeePass fields; a custom field never takes a built-in name, and
items that hold field references, unstorable text, unsupported codes or several
passwords are skipped and listed. An SSH key becomes an unencrypted OpenSSH key
attachment only if it is one the SSH agent below can sign with; others are
skipped and listed. Likely duplicates (same website and user name, Wi-Fi network
name, or SSH public key) are skipped unless the user keeps them, and other kinds
such as addresses are only counted. The
preview, with its private keys and passwords, is discarded on import, close,
lock, or a change of database. File ▸
Export to Another App… is enabled only for an unlocked window with something to
export and no sheet or inline editor. Database Settings of an open database offers
the same command under the same rules: the sheet closes first, then the menu's
confirmation opens on the window. On macOS 26.4 it exports every entry
outside the recycle bin, never history or attachments: user name, password,
websites, verification code, notes, card, Wi-Fi network, custom fields
(concealed where KeeForge protects them) and its passkey; before 26.4 only
passkeys. SSH keys are attachments and never leave. A protected
URL leaves as a concealed field, never as a website. Card numbers, CVVs, PINs and
passphrases always leave concealed; a protected user name, notes, card holder,
card type or date, or network name or security type leaves as a plain value,
because the format fixes the type of those fields. Entries
with a field reference are skipped and counted rather than resolved, so nothing
from another entry or the recycle bin leaves with them. It confirms in a window
alert that names what leaves, then asks for Touch ID or the Mac password on
every export, whatever the grace period, and decrypts passwords, codes and
private keys only after the user picks the receiving app in the system sheet; a
lock or database change before then hands nothing over. Apart from this export,
whose plaintext the system hands to the app the user picks, there is no
plaintext export.

## Lock and unlock lifecycle

[AppDelegate](App/AppDelegate.swift) owns the session store, lock services, and
AppKit main menu. [MacWindowCoordinator](App/MacWindowCoordinator.swift) keeps one
window per open database, keyed by the database UUID; each
[DatabaseWindowController](App/DatabaseWindowController.swift) holds its session
directly for its whole life, so its content, commands, close, enrollment and
automatic unlock can never act on another database's session. Opening a database
never locks or retires another. Database commands resolve, at validation and at
dispatch, to the key database window or the window a key sheet belongs to; with
Settings key, to the main database window; with the Databases window key, to
nothing. A password copy re-checks after authentication that the same controller
still owns that session. Each database window keeps its root host mounted across
lock and unlock. A completed lock drops the native split controller and toolbar;
the window-owned sheet and alert presenters end attached presentations top-down
on lock, close and invalidation. Callbacks are bound to the originating lock
cycle; a delayed Keep Editing authentication or Save and Lock completion cannot
change a later cycle’s lock state. The shell synchronously cancels registered pending authentication/import
work and clears hosted content, without cancelling an in-flight database write.
Presentation state resets and the window controller closes the inline editor, which
drops its form, imports and reveals. Split-view autosave retains only column geometry and collapse
state in defaults, one name per database UUID.

[Database Settings](App/MacDatabaseSettingsSheet.swift) is attached to its originating
database window and ends with that window's lock cycle, including its group picker
and its master-key and encryption sheets, which never cancel a write already running. Launcher settings hold only a reference: no destination
group or key-changing action is available there. The session records only whether
a password and key file were supplied at typed unlock or rekey; these non-secret
composition flags are cleared on lock and are unavailable for a composite-key-only
or hardware-key unlock and after a rekey that reached only the remote. A rekey
replaces the session's key-file bytes, so a removed key file is never carried into
the next change. They are never persisted or inferred from a key-file association. AutoFill
participation still writes through the list model and its matching-session refresh
bridge. KDBX 3.1 and hardware-key databases stay read-only in either settings context.
The sheet does not edit key-file associations; the unlock page, launcher row and
master-key change keep their own association paths. Backups remain encrypted
copies exported through the existing exporter, without restore or plaintext export.

The Databases window lists and manages database references and never shows a
database's contents or holds a session. A verification-code link binds to the
database window targeted when it arrives; without one, the Databases window asks
which database to use, and a later focus change never moves it.

[SettingsWindowController](App/SettingsWindowController.swift) retains a separate
Settings window. It reads no window's session; the SSH Agent tab shows the
database picked in its menu, or the first unlocked one until the user picks.
Closing and reopening it preserves the selected tab within the process.


[MacLockMonitor](../KeeForge/Services/AppSupport/MacLockMonitor.swift) requests a
lock on screen lock, screensaver start, system sleep, fast-user-switch session
resign. App deactivation also requests
a lock under the strict `SettingsService.macLockPolicy` option. These app-global
requests reach every retained session through DatabaseSessionStore, subject to
each session's unsaved-work deferral. A session-specific lock leaves other
sessions unlocked. These requests do not depend on the iOS-only
`lockOnBackground` setting.

The strict policy's app-background delay defaults to Immediately, including for
existing installs. Users can opt into 1, 5 or 15 minutes while KeeForge stays
inactive. Activation within the delay, a completed lock of the last open session, stopping the
monitor, or changing the delay invalidates its pending deadline; activation after
the delay has passed on the wall clock (a napped timer that has not fired) locks
instead. A lock of one
session never cancels the deadline protecting others. Screen lock, screensaver,
sleep and fast user switching bypass the delay, invalidate the deadline and
request locks immediately. The system-authentication hold below is unchanged
and settles independently of the background delay.

Under the strict option, one deactivation is held: the one caused
by KeeForge's own Touch ID, Apple Watch, or login-password prompt. macOS shows
that prompt from a separate process, which takes the foreground from the app, so
locking there would lock the vault the prompt was asked for (#203). The exemption
is tied to that process, not to a prompt having been requested: the application
in front must be the system's authentication UI, recognized by its bundle
identifier (`com.apple.LocalAuthentication.UIAgent`) in a bundle on the signed
system volume. A deactivation with any other application in front follows the configured
background delay, also while a request is pending and its prompt has not
appeared yet. An existing authentication hold still locks immediately if
another application comes forward.

While the deactivation is held, retained sessions stay open behind the prompt.
Any other application coming forward requests locks for all of them. When the
request ends, however it ends, KeeForge must be the active app again within two
seconds, or all sessions receive lock requests; the reply can arrive just before
the reactivation, so it does not lock by itself. The other lock requests above
are not held back by a prompt.

This leaves those sessions open for as long as the prompt stays unanswered with
nothing else brought forward, the same exposure as leaving KeeForge itself in
front. Auto-Lock Timeout and the other lock requests still apply then.

The separate Auto-Lock Timeout controls inactivity. Deliberate keyboard, click,
and scroll activity resets only the receiving database window's session timer,
throttled per database. Sheets and child windows resolve to their database parent.
Settings, panels, unregistered windows, mouse movement, and other apps do not
extend database deadlines. App activation evaluates existing timed deadlines
without renewing them; AutoFill cache refresh and pending-upload draining remain global.

**The default inactivity lock is 5 minutes.** On Mac, Auto-Lock Timeout offers
30 seconds, 1 minute, 5 minutes and Never, and defaults to 5 minutes. Immediately
is iOS-only: a Mac install that stored it, or stored nothing, reads as 5 minutes
([AutoLockTimeout](../KeeForge/Services/AppSupport/SettingsService.swift)). The
strict policy's background delay covers locking as soon as KeeForge is left.
Never starts no inactivity timer; with it and the default lock policy, which
locks only on screen lock, screensaver, sleep or a user switch, unlocked
databases stay open while the user stays logged in with the screen unlocked,
until one of those events or a window close.

**Unsaved work can defer a lock indefinitely.** An open editor or dirty draft
keeps the session and decrypted tree available while the Save / Discard / Keep
Editing decision is pending. This applies even to sleep or screen-lock requests.
Continuing to edit after an automatic lock request requires device-owner
authentication; unavailable or failed authentication forces a lock and discards
unsaved work. That authentication does not remove the memory exposure while the
prompt remains unanswered.

[MacWindowCloseGuard](../KeeForge/Services/AppSupport/MacWindowCloseGuard.swift)
resolves unsaved work independently for each registered database window. Repeated
close requests share its pending prompt; cancel and failed save retain the window
and session. A close waits out a write in flight on that session, locked or not,
including a master-key or encryption-settings change on a clean database, then asks
again; if a key or settings change failed, the window stays with its error. A
committed close locks exactly that session, regardless of other open
windows; an opening or unlock still in flight is superseded, so its late result
cannot open the database. Cancel on the opening page supersedes the attempt the
same way, as a manual lock: the key check finishes in the background and its
result is dropped, and no automatic prompt follows until the next activation. The committed close then retires that session from the
store and releases the window's controller. The app stays running with zero
windows; the Databases window reopens a database in a new, locked window.

[MacDatabaseWindowRegistry](../KeeForge/Services/AppSupport/MacDatabaseWindowRegistry.swift),
owned by AppDelegate, maps window object identity to database UUIDs. The
coordinator registers each database window once, before showing it, and
unregisters it on committed close. Unregistering invalidates pending close
callbacks; sessions hold no AppKit objects. The Databases window, Settings and
panels are not registered database hosts.

Revealing or copying a password or protected field asks for device-owner
authentication through the session's
[SecretAccessGate](../KeeForge/Services/Security/SecretAccessGate.swift). The
same holds for a field whose KeePass `{REF:…}` reference reaches a password or
protected field, directly or through other references: the entry list and quick
search show it as the concealed mask, the detail view shows it as a protected
field, and Copy Username or Copy URL waits on the same prompt and rechecks as
Copy Password. Ungated paths resolve only unprotected targets
([FieldReferenceResolver](../KeeForge/Models/FieldReferenceResolver.swift)).
A protected `KP2A_URL` or `KP2A_URL_*` field is a protected custom field, not a website: the
live detail, a History version and its comparison show it concealed with gated
reveal and copy, and it is never opened, listed as a website, used for AutoFill
matching or published as a suggestion ([KPEntry.additionalURLFields](../KeeForge/Models/Entry.swift)). With
the Authentication Grace Period setting at Always Ask, every such action
prompts. A bounded setting (30 seconds to five minutes) skips the prompt for
that long after an unlock or a successful authentication. Never Ask, the Mac
default while no value is stored, skips it until the grant ends, so after an
unlock anyone at the Mac can reveal and copy every protected value of that
database until it locks. An unreadable stored value reads as Always Ask. The
grant is held in memory only and belongs to its session; invalidating it leaves
other sessions' grants intact. It ends on every lock request above, including
one that unsaved work defers, and on a failed or cancelled prompt, and is not
extended by using it. Under the default lock policy, switching to another app
does not lock and therefore does not end the period either; the strict policy
ends it with the lock.

A website field opens only an `http` or `https` URL with a host, or a bare host
read as `https://<value>`, the reading AutoFill matching uses; any other value
(`file:`, `javascript:`, custom app schemes) is shown as text to copy, with no
link or open button ([SiteHost.openableURL](../Packages/SiteMatching/Sources/SiteMatching/SiteHost.swift)).

The opt-in Auto-Unlock with Touch ID setting prompts when a database opens in
its foreground key window or the user returns to that window: app or window
activation, or the screen unlocking or login session returning while KeeForge
stays the active app. Those events, rather than scene phase or a new lock cycle,
drive this flow. It needs Touch ID itself; an Apple Watch alone never prompts on
its own, matching the setting, which appears only with Touch ID.
Automatic attempts share one prompt gate across windows. The queued attempt
rechecks the registered key window's session, visibility, attached sheets (the
locked window's open panels, Remove from List alert and Send Feedback are
sheets), restoration suppression, eligibility, and lock cycle;
a screen-lock, sleep, or other lock arriving first invalidates it. A manual lock
stays locked until a later activation or an explicit unlock. Each lock cycle has
at most one presented automatic prompt, so cancellation or password fallback does
not immediately prompt again; either returns to the unlock form, not an error. The password form and explicit retry remain available.
AutoFill continues to use the same preference for its own foreground flow.

Quick unlock (#66) keeps one Keychain item per database. On the Mac its access
control is `[.biometryCurrentSet, .or, .companion]`: Touch ID with the currently
enrolled fingerprints, or an authorized Apple Watch. It carries no
`.userPresence` or `.devicePasscode` flag, so the Mac login password cannot
release it. It stays `WhenUnlockedThisDeviceOnly` in the data-protection
keychain and the shared access group; iPhone and iPad keep `.biometryCurrentSet`
alone. The unlock screen's button evaluates
`.deviceOwnerAuthenticationWithBiometricsOrCompanion`; automatic foreground
unlock uses that same policy and saved key.

The item permits either mechanism, but AutoFill asks only for biometrics. It
offers quick unlock only while Touch ID is available, evaluates
`.deviceOwnerAuthenticationWithBiometrics`, and reads the item with a
non-interactive context. So the Keychain cannot raise a Watch prompt of its
own. When the Touch ID context cannot release the item, AutoFill falls back to
the master password. The main app reads it the same way, so its single prompt is
the one it evaluated.

A successful unlock writes the item while Touch ID or the watch can evaluate
the policy. It rewrites an existing item even while neither can, because the
master key may have changed on another device. A master-key change rewrites an
existing item without checking either mechanism, and deletes it if that fails.
If the item can no longer be read after authentication succeeds, for example
because the enrolled fingerprints changed, the unlock screen reports
"Saved Unlock Key Unavailable" with the password form below it, and Try Again
does not repeat the quick unlock. The next password unlock writes a fresh item. Items written by earlier versions carry
`.biometryCurrentSet` alone. Touch ID still opens them, and the next unlock
rewrites them with the combined policy.

Beside that item sits an express-unlock item: the KDF output of the database
version last opened by the app or AutoFill, or saved by the app, bound to that
version's KDF parameters and the composite key. It has the same access control
and protection class. The app and the AutoFill extension read it with the
context that released the quick-unlock item, so it never prompts, and both
write it back right after the quick-unlock item, whose every write or removal
deletes it first. A hardware-key database never gets one. Quick unlock of an
unchanged file then skips the KDF, in the app and in AutoFill; a key that does
not open the file only costs the KDF.
Every save rotates the KDF salt: an app save stores the saved version's key in
its place, but only while the quick-unlock item holds the session's composite
key. A save anywhere else leaves the item unmatched, so the next unlock runs the
KDF and replaces it.

Both items expire with Settings → Security → Require Master Password (14 days,
30 days, or never, the default). Always keeps neither item: a password unlock
stores nothing, and choosing it deletes every saved key. The date of the last master-key entry per
database lives in the App Group defaults; a quick unlock never moves it. Once
it is older than the interval, or a clock set back past it, the app and
AutoFill delete both items before they would read them and ask for the
password. The date bounds how long a saved key lives, not an attacker who can
already write the App Group container.

## Screen and clipboard privacy

Password reveal and copy actions recheck their originating session, lock cycle,
and content revision after device-owner authentication. Detail and editor actions
also reject changed navigation, selection, or inputs; changing the selected entry
conceals its fields. A successful prompt does not authorize a later session.

Large Type (the detail's Show in Large Type button and View ▸ Show in Large
Type) shows the selected entry's password in a floating panel, one numbered tile
per character. It takes the same device-owner gate and rechecks as reveal
(`DatabaseCommands.showEntryPasswordInLargeType`, reason "View password"), and
the panel ([MacLargeTypePanelController](App/MacLargeTypePanelController.swift))
receives the plaintext only after them. The app has one such panel; opening
another replaces it. It holds the password only while open and drops it, with
its hosted view, when it closes: on any key, key equivalent or click, Escape, on
losing key status, and on lock, a content change, another or a multiple
selection, its database window closing, or the app resigning active. Because it
closes on resign active, the blur cover, which skips this untitled panel, never
has to cover it. It applies Block Screen Capture to itself when it is created,
before it is first shown, since the key-window sweep would only reach it once
it is key; the same best-effort limits apply.

With Settings ▸ General ▸ Show Password Strength on (off by default), each
entry-list row shows its password's rating as four segments, with the level in
its tooltip and VoiceOver label, and no reveal gate. A row decrypts its password
once per database change, the session keeps nothing but the level until the
next change or lock, and a row never shows the password or the estimated bits;
a password holding a field reference gets no rating, so a row never resolves a
protected value
([DatabaseViewModel.listPasswordStrength](../KeeForge/ViewModels/DatabaseViewModel.swift)).
Anyone who can see the screen sees the levels, which tell an onlooker which
entries have weak passwords.

The History sheet ([MacEntryHistorySession](../KeeForge/ViewModels/MacEntryHistorySession.swift))
compares the selected stored version with the current entry. Protected values
(and values reached through a protected field reference) are decrypted in memory
only to compare; the sheet shows only that such a value differs ("Different
from the current password"), never its current value, and the version's own
protected values stay masked until the same gated reveal as the detail. That
"differs" mark does disclose, without the gate, whether two stored values are
equal. Copies from a version take the same gate and clipboard path, with copy
ticks of the sheet's own. The sheet closes and drops its reveals on lock, on a
content change (the version list may have changed), when the selected entry
changes, and when the window resets.

The Password Generator panel ([MacPasswordGeneratorPanelController](App/MacPasswordGeneratorPanelController.swift),
Database ▸ Password Generator) holds no vault data: its suggestion lives in the
panel's model until regenerated or the panel closes, and closing drops it. It
opens only while the command-target database is unlocked and closes when no
database is unlocked. Copy goes through `ClipboardService` (concealed marker,
clear timer, clear on lock). It applies Block Screen Capture to itself when it
is created, like the Large Type panel.

The Verification Codes list, and a group's rows outside the recycle bin, show
each entry's live code; only the codes on screen are kept, and that cache is
cleared when the list stops showing or the database locks.

Custom-field drag reordering uses a native list of field names. Field values
are not displayed in that list or its drag previews.

Dragging entries onto a sidebar group puts only entry UUIDs on the drag
pasteboard, under a private type tagged with the database and window UUIDs; no
title, username or secret is written, the general pasteboard is not touched,
and drags outside the app are offered no operation. The drag image is the row
as drawn on screen, nothing more.

[ScreenProtectionService](../KeeForge/Services/Security/ScreenProtectionService.swift)
places a blur cover over all app windows, including Settings, when the app
resigns active and removes it on activation. The SSH Agent tab also removes
the listed database's vault-derived entry titles and key fingerprints from its
view while the app is inactive
([MacSSHAgentController](../KeeForge/Services/SSHAgent/MacSSHAgentController.swift)
`concealsKeyList`). This cover is independent of the capture-blocking toggle.

Turning off Hide content when another app is in front (Settings ▸ Privacy, on by
default) leaves every window except Settings and its sheets readable while another
app is active, including a password the user has revealed or is typing with the
field shown. Anyone who sees the screen, and any recorder that bypasses Block Screen
Capture, can then read an open database until it locks. Lock triggers and timeouts
do not change, so with Auto-Lock set to Never that lasts until the screen locks, the
Mac sleeps or another lock trigger fires. The setting is app-local and needs no
authentication, like Block Screen Capture. Large Type, quick search and the password
generator still close or hide on their own when KeeForge loses focus.

The default-on Block Screen Capture setting applies `NSWindow.sharingType = .none`
to existing and newly observed windows, including Settings. Treat this as
best-effort: ScreenCaptureKit capture on macOS 15+ can bypass it. It is not a
security boundary against software with Screen Recording or Accessibility access.
Unlike iOS's recording shield, the Mac implementation has no equivalent capture
signal on which to base a guarantee.

[ClipboardService](../KeeForge/Services/AppSupport/ClipboardService.swift) marks
copies with `org.nspasteboard.ConcealedType`, a convention for cooperating clipboard
managers rather than an access restriction. Clipboard ownership is app-global:
a timer and a completed lock of any database clear the copy only when the
pasteboard's `changeCount` still matches KeeForge's write, preserving anything
copied subsequently. With the clear timeout set to Never there is no timer, so
only a lock or a later copy removes the value.

macOS has no equivalent of the iOS `.localOnly` and `.expirationDate` copy options.
Copied secrets can follow the user's Universal Clipboard setting. The clear timer
lives in the process, so a quit that goes ahead clears a still-owned copy itself,
with the same `changeCount` guard (`MacWindowCoordinator`); it locks no session.
Quit, logout, restart and every other `NSApplication.terminate` reach
`applicationShouldTerminate`, and the app does not opt into sudden termination. A
force quit, crash or kill skips that clear and leaves the copy on the pasteboard
until something replaces it. Mac locks do not use the iOS
backgrounding exemption that keeps a copy available for pasting. A deferred lock
has not yet performed that clear.

## Menu bar quick search

The optional menu bar item and its global shortcut
([MacQuickAccessController](../KeeForge/Services/AppSupport/MacQuickAccessController.swift))
are off by default and add no lock rule, network access, or storage. Both
settings live in the app's own defaults. The shortcut is registered through
Carbon's `RegisterEventHotKey`, which needs no Accessibility permission and fails
rather than taking over a combination another app holds.

The panel searches exactly one database: the one whose window the user last
focused, which the app reports by database ID. It names that database, reads
its session on every render, and holds no entry data or session reference
itself. It shows entry titles, user names, and folder paths only while that
session is unlocked. When it is locked or closed the panel shows its locked or
no-database state and sends the user to KeeForge; it never falls back to
another unlocked database. Locking that database therefore empties it. Closing
a database window locks its session, so quick search needs that window open or
minimized.

Closing the panel on a search keeps the query and the selected result's ID for
60 seconds, so the next field of the same entry is one shortcut away. The next
opening shows them only while the same session of the same database has stayed
focused and unlocked since; a switch to another database ends them even if the
focus comes back before the panel reopens. Otherwise, and after a close on an
empty search or a locked database, the field starts empty. To check this the
panel keeps that session's identity and lock cycle, never a reference to it. A kept
search lists its results as soon as the panel opens, which shows anyone at the
Mac what typing the query again would show them.

Each result carries the ID of the database it came from. A copy is refused
unless that database is still the focused one and unlocked. Open in KeeForge
asks the app to front that database's window and selects the entry only there,
so an entry UUID that also exists in another open database (a copy of the same
file) is never selected in the wrong one.

Copying follows the database window's rules: the password takes the same
device-owner gate as ⇧⌘C. It prompts only outside the session's Authentication
Grace Period, so under Never Ask, the Mac default, a copy goes through without
a prompt until the database locks. The database, session, lock cycle and
content are re-checked either way,
while the user name and verification code copy without a prompt, unless the
user name's field references reach a protected value. Copies go
through `ClipboardService`, with its concealed marker, clear timer, and
clear-on-lock.

A new panel presentation invalidates an earlier pending password copy. Losing
focus to the authentication prompt may hide the panel without invalidating that
copy; the focused database, its session, lock cycle, and
content must still match, so a focus change while the prompt is up cancels it.

The panel is a non-activating, borderless `NSPanel`. It cannot become a main
window and is not registered as a database host. It is
not titled, so the resign-active blur cover skips it. Because a search usually
starts while another app is active, the panel closes when it loses key status
and does not rely on that cover. It applies the Block Screen Capture setting to
itself when shown, with the same best-effort limits as the other windows.

## SSH agent

The optional SSH agent
([MacSSHAgentController](../KeeForge/Services/SSHAgent/MacSSHAgentController.swift))
is off by default. While it is on, it listens on `ssh-agent.sock` in the app's
container home, or on `ssh.sock` in the browser group container (below) when the
container-home path does not fit the 103 bytes of a socket address, as with a
UUID-named container and a long account name. The socket is created mode 0600 inside a container directory only
the user can enter, and every connection is checked with `getpeereid` against the
app's own user. At most 64 connections are open at once, since each one costs the
app a thread; a further one takes the place of the connection that has gone longest
without a complete request, so clients that connect and then stall, stop inside a
message, or never read their answer cannot keep new ones out. No connection has a
time limit of its own: below 64, an idle one stays open. It needs no extra
entitlement and adds no network access. Turning
the agent off or quitting removes the socket, unless another agent has replaced
it since; a file left by a crash is replaced on the next start. A socket another
agent listens on, such as a second copy of the app, and anything at that path that
is not a socket are left alone and reported.

The agent writes no keys anywhere. Which entries it serves is a per-database list of entry
UUIDs in the app's own defaults, chosen in Settings ▸ SSH Agent. Every request
reads those entries from every open session at that moment and offers the union.
A session offers nothing while it is locked, closed, or has a lock pending: one
waiting on unsaved work, a window-close prompt, or a quit prompt that has asked
about it, or Retry Save and Lock writing before it locks. Locking or closing one database never withdraws keys another
unlocked database offers, and which window has focus plays no part. A key chosen
in two databases is listed once, and a sign request uses the first session that
offers it when the request arrives.
The private key is read from the decrypted attachment pool for each request and
parsed off the main thread. A key file over 64 KiB, several times the largest
supported key, is refused before it is decoded, a `KeeAgent.settings` over the same
size is not parsed, and the list of identities is cut to the 256 KiB message limit,
so what an attachment can make one request do is bounded. A parsed key is kept in
memory only for the same entry, the same lock cycle of the same session, and
byte-identical key file content, so an unchanged key is not parsed for every
request. Keys are held per session: a session's parsed keys are dropped the moment
it locks or a lock becomes pending, when its selection changes, and at the next
request once it is no longer open; everything is dropped when the agent is turned
off. A key parsed from a read that such an event for its session has overtaken is
not kept. After signing, the agent reads the sessions again and withholds the
signature unless the same entry of the same session is still offered under the
same lock cycle with the same key attachment, even when another session offers the
same key. No key file is written to disk and no key is exported. A key imported
through the credential exchange is stored the same way, as an OpenSSH attachment
in the vault, and is offered only once its entry is chosen in Settings.

Supported keys are unencrypted OpenSSH private keys (`openssh-key-v1`) for Ed25519,
ECDSA P-256/P-384/P-521, and RSA. RSA signs only with `rsa-sha2-256` or
`rsa-sha2-512`; SHA-1 `ssh-rsa` requests fail. RSA keys outside OpenSSH's own
1024 to 16384 bit range are rejected when parsed, which also bounds the arithmetic a
crafted attachment can make a request do. Passphrase-protected keys, PEM and
PKCS #8 files, and PuTTY keys are listed as unsupported and never served. The agent
answers only identity listing and signing; requests to add, remove, or lock keys,
and protocol extensions, fail.

Like `ssh-agent`, the agent cannot tell one local process from another. Any process
running as the user that can reach the socket can list the chosen public keys and
obtain signatures while a database that offers them is unlocked, and there is no
per-signature confirmation. That also holds for an entry whose `KeeAgent.settings` asks for a
confirmation or a lifetime in KeeAgent or KeePassXC: KeeForge reads only the key's
attachment name from that file, and choosing the entry in Settings is the consent. Forwarding the agent to a remote host extends the same ability to that
host for the length of the connection. A signature is not bound to a destination
either: `session-bind@openssh.com` is refused like every other extension.

Not validated on a signed, sandboxed build: whether a client outside the container
reaches the socket without a prompt, how the covered Settings window and capture
block behave in Mission Control and under ScreenCaptureKit, and `ssh`, `git`, and
a forwarded agent end to end. Not measured: lock latency while many clients send
requests (each one reads the session on the main thread), and the time a
16384-bit RSA signature takes. The same-user peer check has no test with a peer of
another user.

## Browser bridge

The browser bridge
([MacBrowserBridgeController](../KeeForge/Services/BrowserBridge/MacBrowserBridgeController.swift))
lets the KeeForge extension for Chrome-family browsers and Firefox
([BrowserExtension](../BrowserExtension/README.md)) fill one login at a time from
an unlocked database, from a key button in a login field or from the
extension's toolbar popup. In a sign-up form it can also fill a password the app
generates, and the extension can propose a new login, which the app saves only
after the user confirms in its own alert. It is off by default (Settings ▸ Browsers). The wire
contract is [browser-bridge-protocol.md](../docs/browser-bridge-protocol.md).

The browser starts the native-messaging host `keeforge-browser-host`, which ships
inside the app at `Contents/MacOS/` ([BrowserHost](../BrowserHost/AGENTS.md)). It
is sandboxed with only the team-prefixed `com.keevault.app` App Group, no
network or file access, and relays complete frames between the browser's pipes and
`b.sock` in that group's container. It reads each frame only to find its own
`host` control frames, logs nothing, and can ask LaunchServices to open the app
that contains it. The host is untrusted: sharing the group container proves
nothing about a peer, and the app decides every pairing and release.

While the bridge is on, the app listens on `b.sock`, created mode 0600, and checks
every connection with `getpeereid` against its own user. At most 64 connections
are open; a further one is refused rather than replacing one. A connection must
send `hello` or `pair-commit` within 10 seconds, a peer that stops reading is
closed after a 5-second send timeout or 64 queued blocks, and frames are capped at
64 KiB toward the app and 1 MiB toward the extension. Turning the bridge off or
quitting cancels every request, removes the socket, and tells each connection
`disabled`; a credential waiting on the device-owner prompt is not sent. A socket
another listener serves, such as a second copy of the app, is left alone and
reported in Settings. The bridge adds no network access.

Pairing registers a browser profile's X25519 public key after the user compares a
six-digit code shown in the extension's pairing tab and in the app's alert, which
comes up as a sheet on the Databases window. The exchange is commit-then-reveal,
so neither side can pick its keys after seeing the other's, and the code covers
both static and both ephemeral keys. The alert shows the browser-supplied name in
quotation marks as plain text: control, format and line or paragraph separator
characters are removed, whitespace is collapsed, combining marks are limited to 2
per character, and the name is cut to 64 characters and 256 scalars. Don't Allow
holds Return and Escape; Allow has no key equivalent, does not take the initial
keyboard focus, and is disabled for 1.5 seconds after the alert appears. When
macOS refuses to activate KeeForge, the Dock icon bounces until the user switches
to it. One pairing slot is taken at `pair-commit`, before the app sends its keys:
at most 5 attempts are admitted a minute, a pairing that ends without being
allowed starts a 10-second cooldown, a commit must be revealed within 10 seconds,
and an alert not answered within 120 seconds declines. A process that relays or
impersonates the extension can compute the code of each attempt before revealing
it, so these limits are what hold it to 5 silent guesses a minute, each a
one-in-a-million chance. The code says nothing about which browser or extension
is on the other end, and the name is unverified.

The installation's X25519 private key is in the Keychain in the app's own
application-identifier access group, not the group AutoFill shares,
`WhenUnlockedThisDeviceOnly` and not synchronizable. A Keychain error leaves the
bridge unavailable and never replaces the key. Paired browsers (client ID, public
key, name, paired and last-used dates) are in the app's own defaults, never the
App Group ([BrowserPairingStore](../KeeForge/Services/BrowserBridge/BrowserPairingStore.swift)).
Removing a browser in Settings closes its connections; Remove All also deletes
the key, so every browser must pair again.

Each connection's session derives its keys from both static keys and fresh
ephemeral keys and encrypts every request and reply with AES-256-GCM.
[BrowserBridgeRequestHandler](../KeeForge/Services/BrowserBridge/BrowserBridgeRequestHandler.swift)
then applies these rules:

- `matches` takes an `https` origin, or `http` for `localhost`, `127.0.0.1`,
  `[::1]` and local network hosts (private and link-local addresses, and names
  under `.local`, `.home.arpa` and `.internal`), and returns, without a prompt,
  the title, resolved user name, database name and whether a code exists for
  each entry the shared site matcher offers for it: exact matches, then possible
  matches on related hosts of the same site. It reads every open session that is
  unlocked, has no lock pending and takes part in AutoFill, skips the Recycle
  Bin, expired entries and entries with neither a password nor a code, and
  returns at most 50 rows. No password, code or other field is in the reply. For
  an `http` local network host it offers only exact matches, and none by a URL
  stored with `https://`. `generate` and `save` refuse such a host. Filling
  there is not encrypted, so the extension does it only from its toolbar popup
  and asks before each fill until the user ticks Don't ask again for local
  devices there; the app itself shows nothing more than its usual prompt, and
  nothing inside the grace period.
- `credential` is answered only for an entry and database that a `matches` reply
  on the same connection offered for the same origin. It takes that session's
  device-owner gate: it releases inside the session's grace period, which a
  successful unlock or device-owner authentication starts and which under the
  Mac default, Never Ask, lasts until the session locks, or after the user
  passes a prompt that names the entry and the site (Fill “Title” on
  example.com in your browser). The title is sanitized
  like a browser name and cut to 64 characters; the host is the site matcher's
  (lowercased, without port or a leading `www.`), in punycode because the origin
  must be printable ASCII, and a host longer than 64 characters keeps its end.
  Unlike Copy Password, the bridge fails closed: on a Mac that cannot
  authenticate its owner (no login password, Touch ID or Apple Watch), a request
  outside the grace period is `denied` without a prompt, and Settings ▸ Browsers
  says that filling works only within the grace period. Before and after the
  prompt, and again after decrypting off the main actor, the handler checks that
  the session is the same one, unlocked, in the same lock cycle, unchanged, and
  that the entry still matches the origin. The reply holds the user name and
  password, or, for a code-only request, the current code alone; the password
  is not decrypted for a code-only request.
- `reveal` and `unlock` bring a database window or the Databases window forward,
  and `reveal` selects an entry this connection was offered. Neither unlocks a
  database or shows a secret, and a window brought forward this way does not
  count as the user's deliberate focus on a window restored at launch.
- `generate` returns a password made with the generator settings the user chose
  in the app, and only while an unlocked database could take the new login (as
  for `save`), because a password nobody can save would lock the user out of the
  new account. The app keeps nothing of it.
- `save` proposes a new login: a site, a user name (possibly empty) and a
  password, each field at most 1,024 characters. It never changes or deletes an
  entry. When an unlocked database already offers a login for the site with that
  user name, ignoring case and surrounding spaces (any login for the site when
  the user name is empty), the reply is `exists` and nothing is shown. Otherwise
  the app shows one alert at a time, whichever browser asks, as a sheet on the
  Databases window: “Save this login in KeeForge?” with the host, the user name,
  the new entry's title (the host) and a pop-up of the databases and groups that
  can take it. Those are the unlocked, writable sessions that take part in
  AutoFill and have no unsaved changes, open editor or save in progress, most
  recently opened first, each with the group new AutoFill entries go to. Every
  name in the alert is sanitized like a browser name. Don't Save holds Return
  and Escape and takes the initial focus; Save has no key equivalent and is
  disabled for 1.5 seconds. An alert nobody answers within 120 seconds, or whose
  connection closes, is withdrawn and declines. After Save the session's
  device-owner gate runs as for `credential`, with a prompt naming the host
  (Save a login for example.com from your browser); then the handler checks
  the session, its lock cycle, its state and the existing logins again. The
  entry gets the host as title, the origin as URL and the user name exactly as
  the site received it, and is added and saved like an import, through the
  session's normal save with its sync, conflict and backup handling. Closing the
  connection after the gate does not interrupt the write. A failed write leaves
  the entry as an unsaved change, with the usual unsaved-changes recovery, and
  answers `save-failed`.
- Per connection: 16 requests in flight, `matches` a burst of 10 then 5 a
  second, one credential in flight and 30 a minute, one `reveal` or `unlock` a
  second with a burst of 3, `generate` a burst of 3 then one a second, and one
  `save` in flight with a burst of 3 then one per 12 seconds; more is
  `rate-limited`. The in-field
  menu polls `matches` once a second while it is visible.

Nothing the bridge does is logged. The app cannot see the browser's page, so it
trusts the origin the extension names. A compromised paired browser or extension,
or a same-user process holding that browser's key, can list the offered logins
for any site it names and obtain a password after the user confirms the prompt,
or without a prompt inside the grace period, which under the default Never Ask
is the whole unlocked session. The prompt names the entry and the
host so the user can refuse a request for a site they are not filling. The same
browser can propose new logins, for any site it names: an unwanted entry, such as
a lookalike site or a password the attacker knows, is written only if the user
picks Save and passes the gate, which inside the grace period asks nothing more. The extension keeps its key
non-extractable in IndexedDB, which binds WebCrypto callers only; assume a
process that can read the browser profile can recover it.

The extension holds host access to every `https` page and to `http` on
`localhost` and `127.0.0.1` (`[::1]` only through the toolbar popup, because a
CSP cannot name an IPv6 literal), and runs an isolated-world content script
in every such frame from `document_start`. It draws a key button, in its own
colours, at the end of user-name, password and verification-code fields and of
a lone e-mail or user-name step; documents without inputs get nothing, and
sandboxed frames and frames smaller than 256×196 px get no buttons (the toolbar
popup still works there). `activeTab` is kept so the popup works where the user
limits site access to "on click" or, in Firefox, has not granted host access. A
compromised extension can read and change all of those pages, not only the ones
the user fills. Until the user clicks a key button with a real (trusted) click,
presses Option+Down in the field, or chooses KeeForge ▸ Fill username, Fill
password or Fill verification code from the browser's own context menu on a
field (`contextMenus`), the content script sends nothing to the
extension's background or to the app, and the button looks the same on every
site whatever the vault holds. The one exception is a trusted `submit` of a
form with a filled password within a second of the user's own click on one of
its buttons or Enter in one of its fields (page script can raise a trusted
`submit` itself): the content script then reads that form's password
and user name, never those of another form or frame and never a form with both a
current and a new password (a change of password, which would update an entry),
and hands them to the background. The background keeps them in memory only, at
most 15 seconds, does nothing more if the profile is not paired, and asks the app
to `save` only once the page shows the sign-in went through: it navigates, or the
password field goes away within 10 seconds. A typed password whose field is still
shown after 10 seconds is dropped; a generated one is proposed anyway, so it is
not lost. A sign-in that fails after a page load still prompts, which is why the
alert asks the user to save only after signing up or in. The click opens a menu: `inline.html`, the
extension's only web-accessible page, in an iframe inside a closed shadow root.
The background builds the menu's session for that tab from the browser's own
sender data (tab, frame, document, origin) with an unpredictable token and a
new per-document pin, and asks the app for `matches` only then, for that
frame's own origin. It accepts menu requests only from its own `inline.html` in
the same tab while the session is current; the first menu document owns the
session, and a second load of the menu frame closes it. Opening the toolbar
popup closes an open menu in that tab. The context-menu item gives the
background a single-use grant, for 10 seconds, for that tab, frame, frame origin
and kind; the menu then opens at the field the user right-clicked with that
kind forced and writes only that one value into that one field. Because the
point is a field the button's detection missed, that field is checked only for
its own state (type, enabled, not hidden or transparent itself, in the
viewport), not for clipping or transparency of its ancestors.

The menu frame sends the page nothing. It is a fixed 320×264 px card, smaller
only when the viewport is, and it closes through the background to the
recorded frame, so the page learns neither the extension's origin nor a handle
to the frame. The page can see, remove or restyle the button's host element;
it can find the buttons and the card by hit-testing, though the card's box
depends only on the field's position and the viewport; it can tell from focus
when the menu opens and closes; and it can read what is filled. It cannot read
the closed root, the menu's URL or token, or the logins. A lone user-name step
gets only the user name, but the app still releases the password to the
extension, because the protocol has no user-name-only request. A new-password
field (hinted `new-password`, or one of the last two password fields of a form
with two or three) gets a Suggest a strong password action; it fills the
generated password into that field and its confirmation, never a current
password, and the extension keeps nothing of it after filling.

Against clickjacking, every control in the menu acts only on a trusted event
once the menu has been fully visible without a break for 300 ms, 300 ms after
it opened and 300 ms after its rows last changed. In Chrome it also requires
IntersectionObserver v2's `isVisible`, so an overlay or opacity on the button
host or the page makes it refuse; a site with full-viewport overlays can make
it unusable. Firefox has no such detection, yet one click fills there too, so
that both browsers behave alike: a page that covers or fades the menu can
trick a click into a fill in Firefox (an accepted risk, see the threat model). The menu closes if it or its field moves more than 1 px (scrolling
included), its host is restyled, or the viewport or URL changes. What remains
is a page script moving the menu in the same animation frame as the user's
click; the page gets no mouse-down for clicks inside the menu, so it must guess
the timing. To let the menu load, the extension's pages allow `https` and
loopback framing; `popup.html` and `pair.html` are not web accessible, so pages
cannot frame or fetch them, and Chrome gives pages no usable URL for
`inline.html`. Whatever the page does, a fill still needs an entry the app
offered for that origin and the device-owner check above. An adversarial
review of this surface found no way to have a credential requested for one
origin and injected into another; the issues it did find (state leaking
through frame messages, frame replacement, clickjacking by moving the menu, an
invisible button, a close a page could block, and tests that passed with checks
removed) are fixed.

Setting up a browser writes `com.keevault.browser.json`, naming the host's
absolute path and the allowed extension IDs, into that browser's
`NativeMessagingHosts` folder after the user grants it in an open panel
([BrowserHostInstaller](../KeeForge/Services/BrowserBridge/BrowserHostInstaller.swift)).
Brave reads Chrome's folder, so setting up either one also lets the other start
the host. If that folder is missing, macOS stops KeeForge from creating it, so the
user creates it in the open panel; Firefox's `Mozilla` folder works the same way. Pairing and the device-owner check still apply to each. Removing one
keeps the shared manifest while the other is set up.
A grant of the browser's own folder is used once to create `NativeMessagingHosts`
and never bookmarked; the bookmark of `NativeMessagingHosts` itself stays in the
app's defaults. The installer refuses a symlinked folder or manifest, never
replaces a manifest with another `name`, and removes only one whose `path` is
inside a `KeeForge.app`. Once per launch, the first time the bridge listens, a
manifest that no longer matches is rewritten from the stored grant without a
prompt, only when the app runs from `/Applications` or `~/Applications` and is
not translocated. Release
builds allow only store extension IDs; the development Chromium ID is in debug
builds only. The manifest's allowed-extension list is a filter the browser
applies, not a security boundary: any same-user process can rewrite the file or
connect to the socket directly, and nothing verifies the browser binary.

`MacBrowserBridgeUITests` passes on a development-signed, sandboxed build with
the real embedded host, started outside the test runner's sandbox: the
Browsers switch, the pairing alert with a matching code, Return declining and
Allow pairing, status, matches and a credential with real fixture values,
Remove, switching off, a locked database and its unlock, and Remove All.
`MacBrowserExtensionUITests` passes with the shipped extension in real headless
Chrome, which launches the embedded host itself: pairing, the key button's
menu, a fill, the locked menu and Unlock, the toolbar popup and removal. Both
classes run only on the owner's test Mac and launch with a five-minute
authentication grace period, so they prove release inside it, not the prompt.
The `browser-extension` CI job runs the extension in headless Chrome and
Firefox against the development mock host only; in Firefox it covers the key
button and the menu frame (no native host is registered there). Not yet
verified: the owner prompt on screen (Touch ID or password), including through
the in-field menu, a verification-code fill through the real app, pairing,
filling in Firefox with a registered host, headed
Chrome, right-to-left layouts, the menu inside a modal dialog
as drawn, the back/forward cache and a background restart while Touch ID
waits, store-signed extensions and a distribution-signed app (including
whether macOS container protection prompts for or refuses an unsandboxed
process that connects to the socket), a store-installed extension (both store
listings are public, but no check has recorded a store copy connecting), and whether
the pairing alert comes forward over a browser. The same-user peer check has no
test with a peer of another user. Generating and saving logins are covered by
unit tests and the KDBX compatibility gate only: the save alert on screen,
submit detection on real sites in Chrome and Firefox, and a save through the
real app are not yet verified.

## Plaintext attachment files and disk encryption

[AttachmentPreviewFileStore](../KeeForge/Services/AppSupport/AttachmentPreviewFileStore.swift)
writes plaintext temporary files for preview/share, and purges orphaned files at
launch while no session has tracked previews. On the Mac each database window
owns one [AttachmentPreviewSession](../KeeForge/ViewModels/AttachmentPreviewSession.swift),
driven by [MacAttachmentPreviewController](App/MacAttachmentPreviewController.swift).
It writes a file only when the user asks for Quick Look (click, the eye or Space)
or Share on an attachment row, holds at most one per window, and removes it when
the Quick Look panel gives up control, when the share picker is cancelled or the
chosen service reports success or failure, when the selected entry changes or
that attachment changes, when the window closes, and on lock (the session's
`clear(owner:)` stays as the backstop). Quick Look closing by its own close
control or the system counts as an end even while the panel keeps this window as
its controller; hiding while the app is inactive does not. A share callback
carries the shared file's URL (a picker's cancel, the picker itself), so a late
callback from an earlier share never removes a newer one. A quit that goes ahead,
after the unsaved-work prompts, closes every window's preview and removes the
whole preview directory, since AppKit does not close windows on quit. A service
that never reports back keeps its file until one of those triggers. Quick Look's Open with… and the share
recipient may retain their own copies outside KeeForge's control.

The session validates its request after asynchronous loading and immediately
before creating a plaintext file (same window session, unlocked, same lock cycle,
the entry still selected, the attachment unchanged), so a completed lock or a
closed preview cannot be followed by a late file write from that request.
Attachments are not protected values, so neither action takes the device-owner
gate.

[PlatformCompat.atomicProtected](../KeeForge/Extensions/PlatformCompat.swift)
uses atomic writes without iOS's per-file `.completeFileProtection` on macOS.
FileVault is the disk-encryption protection for these plaintext files; KDBX
password encryption does not cover them. File deletion is not secure erasure.
Sleep images and swap are also outside KeeForge's control, particularly on older
Intel Macs without a T2 chip. Do not promise app-level protection against recovery
of an unlocked session from memory or disk; the deferred-lock limitation applies
here too.

## Entitlements and distribution boundaries

Both release channels use App Sandbox and Hardened Runtime. Release artifacts
must have no `com.apple.security.cs.*` exceptions and no `get-task-allow`.
[verify_mac_artifact.sh](../ci_scripts/verify_mac_artifact.sh) checks the app,
nested executable bundles and the embedded browser host; [build_mac_direct.sh](../ci_scripts/build_mac_direct.sh)
also enforces this before direct-build notarization.

The source entitlements in [KeeForgeMac.entitlements](KeeForgeMac.entitlements) are:

| Entitlement | Purpose |
| --- | --- |
| `com.apple.developer.authentication-services.autofill-credential-provider` | Registers the containing app as an AutoFill provider; the extension needs it too. |
| `com.apple.security.app-sandbox` | Sandboxes both release channels. |
| `com.apple.security.files.user-selected.read-write` | Access to files selected by the user. |
| `com.apple.security.files.bookmarks.app-scope` | Persistent access through security-scoped bookmarks. |
| `com.apple.security.network.client` | Outbound provider sync, opt-in favicon fetching, feedback submission, and channel-specific store/update operations. |
| `com.apple.security.application-groups` | Shared encrypted vault caches and extension metadata in `group.com.keevault.shared`; the browser bridge socket in the separate team-prefixed `com.keevault.app` group, which the AutoFill extension does not have. |
| `keychain-access-groups` | Team-prefixed `com.keevault.sharedkeychain`, shared with AutoFill. |

The [direct-build entitlements](KeeForgeMacDirect.entitlements) add only
`com.apple.security.temporary-exception.mach-lookup.global-name`, for
`com.keevault.app-spks` and `com.keevault.app-spki`. These let the sandboxed app
reach Sparkle's installer services. The direct build must also enable
`SUEnableInstallerLauncherService`. The Mac App Store artifact must carry neither
the exception nor the enabled service. The artifact verifier checks both channels.

[project.yml](../project.yml) excludes the Dropbox and OneDrive providers and
removes SwiftyDropbox/MSAL from the Mac target's dependencies. Current provider
availability is defined by
[CloudProviderKind](../KeeForge/Services/Cloud/CloudSyncModels.swift), which enables
WebDAV and FTP on macOS. Reintroducing OneDrive requires restoring its source and
SDK dependency, the MSAL keychain group, and matching Developer ID profiles.

Both channels embed `keeforge-browser-host` in `Contents/MacOS`, signed on copy
with [its own entitlements](../BrowserHost/BrowserHost.entitlements): App Sandbox
and the team-prefixed `com.keevault.app` group, nothing else. The artifact
verifier requires exactly that set, Hardened Runtime, the app's signing team and
a matching group in the app, and the app's version and build in the host's
embedded Info.plist.

## AutoFill extension boundary

The [Mac extension entitlements](../AutoFillExtension/AutoFillExtensionMac.entitlements)
include only the AutoFill capability, sandbox, App Group, and shared keychain
group. There is no `network.client`, `files.user-selected.read-write`, or
`files.bookmarks.app-scope` entitlement. Network sync belongs to the app.

[CredentialProviderCoordinator](../AutoFillExtension/CredentialProviderCoordinator.swift)
loads the shared encrypted cache first. Shared code also has a security-scoped
bookmark fallback; its presence does not grant the Mac extension the containing
app's file-access entitlements. Keep the cache current on app saves rather than
relying on that fallback to reach an external original file.

For a database with a key file, the app hands the extension read-only access
through [AutoFillKeyFileAccess](../KeeForge/Services/Persistence/AutoFillKeyFileAccess.swift):
a plain bookmark per AutoFill-enabled database, kept in one item of the Keychain
group that only the app and its AutoFill extension are entitled to
(`WhenUnlockedThisDeviceOnly`, never synced). It is made only when the app
launches, from a read-only bookmark, and is not stored if the app could write to
the file. Until the Mac restarts, such a bookmark works for any process that has
it, so it is never written to the App Group, whose files are not protected by the
Keychain's entitlement check. If the Keychain refuses the item, AutoFill cannot
read the key file; there is no fallback. The item holds no key-file bytes.
Removing the database, turning its AutoFill off or setting another key file
deletes the bookmark; after a master-key change the old one is no longer used and
goes at the next launch.

The extension holds decrypted contents while filling and clears its session on
cleanup. It also supports passkey registration; its shared save machinery must
preserve encrypted storage, conflict checks, and pending-upload handling. The
boundary is not a claim that the extension is read-only.

A registration never writes a bookmarked file. The extension saves the encrypted
database to the shared copy it read and keeps the same bytes in
[PendingLocalSaveStore](../KeeForge/Services/Persistence/PendingLocalSaveStore.swift),
inside the App Group. The app merges them into the file after the next unlock,
through its ordinary save with the open-time hash check and a backup. Until then
the new passkey exists only in the App Group on this Mac. A pending save that
will not open with the database's key, or cannot be merged safely, moves into
the database's backups and the app says so. Backup rotation never removes that
file; it stays until the database is removed from KeeForge.

[KDFExecutionPolicy.autoFillExtension](../KeeForge/Models/KDFExecutionPolicy+App.swift)
bounds attacker-controlled Argon2 memory, work, and parallelism. The iOS runtime
memory preflight in [AutoFillMemoryLimit](../KeeForge/Services/AutoFill/AutoFillMemoryLimit.swift)
is unavailable on Mac, so that runtime check adds no protection there. The main
app has its own KDF policy; the extension's policy is not the only KDF protection
in the Mac product.

## Sparkle update trust

Only [project-direct.yml](../project-direct.yml) links Sparkle. The default App
Store spec has no updater dependency and blanks the feed, public key, and installer
launcher settings. The artifact verifier rejects Sparkle/update configuration in
MAS artifacts and StoreKit linkage in KeeForge's direct-build binaries.

[SoftwareUpdateService](../KeeForge/Services/AppSupport/SoftwareUpdateService.swift)
retains the direct-build updater and observes Sparkle's readiness on the main
actor to control Check for Updates availability during startup and update checks.
Sparkle owns appcast fetching, payload verification, and installation.

The direct build sets `SUEnableAutomaticChecks`, so Sparkle fetches the appcast once
a day from first launch without first asking; Settings → About → Updates turns
that off. It does not download or install an update without the user's
confirmation, and system profiling is not enabled.

Direct updates use an HTTPS appcast, Sparkle EdDSA verification against the embedded
`SUPublicEDKey`, and notarized, stapled app payloads. The signing private key lives
outside the repository in the login Keychain. Its recovery backup is essential
release infrastructure; do not print or export it as part of routine verification.

[release_direct_artifact.sh](../ci_scripts/release_direct_artifact.sh) verifies the
immutable ZIP through the draft-release API and, separately, its final public URL
before publishing a staged appcast with an atomic base-feed comparison. These
checks bind publication to the accepted artifact; they do not replace update
signature verification in the installed app.

Control of the appcast host and signing key compromises the direct update channel.
Maintain both as trusted release infrastructure. Run the
[manual Sparkle rehearsal](../.agents/skills/prepare-release/references/direct-distribution.md#manual-sparkle-rehearsal-test-feed-only)
after changing update infrastructure or sandbox exceptions. ZIP extraction and
clean-account Gatekeeper verification are part of that procedure. Record each
run's evidence in the candidate manifest, not in this security model.
