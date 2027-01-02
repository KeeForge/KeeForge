# Changelog

## Unreleased

> **Release notice (remove before release):** Google Drive on iPhone and iPad (#329) is merged behind `GOOGLE_DRIVE_ENABLED`, which is off by default. Before enabling it, find out why Drive's revision-history request returns HTTP 500 for files uploaded outside KeeForge (KeeForge refuses those files when you choose them), and reword the missing-history message so a temporary Drive outage doesn't read as permanent. Production OAuth is tracked in #330. When Drive is enabled, add its entry under New Features.

### New Features

- On iPhone, iPad and Mac with iOS 26.4 or macOS 26.4, importing from another password manager through the system's credential exchange now brings in passwords with their websites, verification codes, notes, custom fields and credit cards as well as passkeys (#407). Each item becomes a new entry in the group you pick, with card numbers, CVVs, PINs and hidden fields protected; passkeys still get their own entries. The preview lists items it can't import and why, and skips items with the same website and user name as an entry you already have unless you turn off Skip Likely Duplicates. Addresses, identity documents and other kinds of items aren't imported.
- On iPhone, iPad and Mac with iOS 26.4 or macOS 26.4, the credential exchange also brings in Wi-Fi networks and SSH keys (#430). A Wi-Fi network becomes an entry with the network name, security type and hidden flag as fields and the passphrase as its password. An SSH key becomes an entry with an OpenSSH key file attached, ready to choose in Settings → SSH Agent on Mac; keys the agent can't use are listed and not imported. A network with the same name, or a key with the same public key, as one you already have is skipped as a likely duplicate. Export to Another App… sends entries with an `SSID` field as Wi-Fi networks; SSH keys are never exported.
- On iPhone, iPad and Mac with iOS 26.4 or macOS 26.4, export your passwords with their websites, verification codes, notes, custom fields and credit cards to another password manager through the system's credential exchange, together with your passkeys (#407). Export Passkeys… is now Export to Another App… in Database Details on iPhone and iPad and in the File menu on Mac: confirm, authenticate with Face ID, Touch ID or your device password, then pick the app that receives them. Each entry goes over as one item. Entries in the recycle bin, earlier versions and attachments aren't exported, and entries with a field reference ({REF:…}) are skipped and counted. With iOS 26 or macOS 26 before 26.4, only passkeys are exported, as before.
- When you create a passkey with AutoFill, you can add it to an entry you already have instead of creating a new one (#432). Choose Add to Existing Entry…: entries for the website come first, and you can search all the others. Only the passkey is added; the entry's other fields stay as they are. Entries that already have a passkey aren't listed.
- Merge two entries into one, for example to move a passkey you saved on its own into the entry with your password (#446). Choose Merge into Entry… in an entry's menu, or in the Edit menu on Mac, then pick the entry to keep: entries for the same website or with the same title come first, and you can search all the others. If both have a different title, username, password or verification code, you choose which one stays, and Swap Entries keeps the other entry instead. The passkey, notes, websites, custom fields, tags and attachments are added to the entry you keep, which stores its previous version in its history, and the other entry moves to the Recycle Bin. If the entry has a passkey, entries that already have one aren't listed.
- Merge another copy of a database into the open one, for example a copy you changed on a different device (#306). Choose Merge from File… in Database Details on iPhone and iPad, or in the File menu on Mac. KeeForge asks for the other copy's password or key file only if this database's own doesn't open it, then lists everything that would be added, updated, moved or removed, by name. Nothing is saved until you choose Merge, and a backup of the current version is kept. Replaced versions stay in each entry's history; if the history limits leave no room for one, the review names the entry. Only copies of the same database can be merged; KDBX 3.1 files and files that need a YubiKey can't.
- Connect to WebDAV and Nextcloud servers that require a client certificate (mutual TLS) (#409). Choose a PKCS #12 file (.p12 or .pfx) and its passphrase in the connect form, or later with Client Certificate… next to the account in Settings, where you can also see when it expires, replace it, or remove it. KeeForge keeps it in the Keychain on your device and presents it only to that server. The messages for a server that asks for a certificate no longer call the connection offline or its TLS outdated.
- Hide the key file's name while a database is locked (#442). Turn on Hide Key File Name in Settings → Privacy, and the unlock screen shows "Key file selected" instead. It's off by default, and the name still appears in Database Details on iPhone and iPad and in Change Master Key.
- On Mac, you can keep KeeForge's windows readable while you work in another app, for example to type a recovery code into another window (#455). Turn off Hide content when another app is in front in Settings → Privacy. It's on by default. Databases still lock as you've set them to, and the Settings window stays hidden.
- The browser extension can fill usernames, passwords and verification codes on local devices that don't offer HTTPS, such as a router or Home Assistant (#479). It works on private IP addresses like `http://192.168.1.1` and on names ending in `.local`, `.home.arpa` or `.internal`. Open KeeForge from the browser's toolbar and choose the login: the page is marked Not encrypted, and KeeForge asks before every fill, because others on the network could read what is sent. To stop the question, tick Don't ask again for local devices before you choose Fill Anyway; clear the box under the logins to bring it back. Logins saved with an `https://` address aren't offered there. Passkeys can't work on these pages, because browsers allow them only on secure websites. This needs the new versions of both the Mac app and the extension.
- Turn off Face ID or Touch ID for a single database, so it always asks for your master password while your other databases keep unlocking quickly (#350). On iPhone and iPad it's in Database Details → Master Key, on Mac in Database Settings → Security, where it also covers Apple Watch. KeeForge then deletes that database's saved unlock key and keeps none, in the app and in AutoFill. It's on by default, as before.

### Changes

- Settings has a new Privacy page on iPhone and iPad, and a Privacy tab on Mac, next to Security. It holds the settings for what others can see: screen recording, clipboard clearing, hiding the key file name, and searching protected fields. Security keeps locking, unlocking and authentication. Your settings stay as they are.
- When you come back to KeeForge and another device has changed an open cloud database, the database now updates by itself and you stay on the same screen (#262). A short message on iPhone and iPad, or the status line on Mac, says so. Changes you haven't saved are never replaced: the newer version waits until you're done. Databases with Sync When Opening turned off aren't checked.
- On Mac, the search field has keyboard focus as soon as you unlock a database, so you can type to search right away (#390). Click anywhere else to move focus as before.
- A password or passkey you save with AutoFill while KeeForge is still uploading the database's previous change is now saved right away and uploaded after that change, as a change made in the app already is (#397). On iPhone and iPad this works while KeeForge is open or for a short time after you leave it; otherwise AutoFill still asks you to try again in a moment.
- The browser extension's menu in a page is smaller and opens beside the field when there is room, so it no longer covers the password field or the sign-in button there. It also appears in shorter sign-in frames.
- With logins from several databases, the browser extension's menu names the database in each row, so that two logins fit without scrolling.
- On iPad, the sidebar leaves more room for your entries. A cloud database's name sits beside the toolbar buttons (on iPadOS 18 it scrolls away with the list), as a local database's already does, and Sync Now no longer stays below it: a sync row appears only while KeeForge syncs or when something needs your attention. Sync Now is still in the More menu, and pulling the list down syncs too.
- On iPhone and iPad, a read-only database shows a small eyeglasses button at the top of its main screen instead of a notice above the list. Tap it to see why you can't edit.
- When KeeForge can't connect to a WebDAV, Nextcloud or FTP server, the reason appears in an alert instead of below the form, where it could be out of view. What you typed stays in place.
- When several changes to a cloud database are waiting to upload, for example after you worked offline, KeeForge uploads only the newest one, which contains the others, instead of uploading the whole database once for each (#396).

### Fixes

- On Mac, deleting or renaming a custom icon from Database Settings no longer warns that changes couldn't be merged and local save recovery is required when the change was saved (#478).
- AutoFill no longer keeps offering an entry's old password for a while after you changed it in the app. This could happen when the database list checked the file at the moment it was saved.
- On Mac, KeeForge no longer crashes when you fold a group in the sidebar while a group inside it is selected (#474). Groups that were open inside a folded group are open again when you unfold it.
- On iPhone and iPad, the database list shows the new "Last opened" time as soon as you lock a database (#419). It could keep showing the old time, or none.
- A field whose references (`{REF:…}`) lead back to itself many times over is now shown as written.
- AutoFill no longer says it can’t tell whether a new entry was saved when KeeForge refused the save before writing anything.
- If KeeForge loses the connection while uploading a master key change, the database is no longer stuck. Unlock it with the old key, and KeeForge asks you to check the cloud copy before anything else. It finds out which key the cloud file uses, then finishes the change, tries it again or keeps the old key.
- On iPhone and iPad, you can remove a cloud database whose last upload was never confirmed. KeeForge checks its encrypted copies and keeps them in Settings → Cloud → Cloud Recovery, where you can export or discard them. Discard them to add the same cloud file again.
- The details you can send when a database doesn't open now identify file and cloud errors by their code instead of the system's or server's message.
- On Mac, KeeForge can be set up for Firefox when your Mac doesn't have Firefox's Mozilla folder yet. KeeForge shows you how to create it.
- In the browser extension, the menu stays open on sites whose field moves or resizes when you click the key button, such as Reddit, Google, Bing and Home Depot. It used to close at once.
- In the browser extension, opening the menu with the mouse no longer makes sites such as ESPN, FedEx and Macy's mark the empty field as an error. The field keeps keyboard focus; press Up or Down to move into the menu, then again to pick a login.
- In the browser extension, the key button no longer covers part of the site's show-password button, as it did on Nextdoor and Peacock.
- In the browser extension, the menu lines up with the field you see on sites that draw the box around the input, such as Instagram, Facebook and X, instead of covering its lower edge.
- In the browser extension, the key button and menu appear at the field in dialogs and pages positioned with a CSS transform, such as many centered sign-in dialogs, or scaled with CSS zoom.
- The browser extension shows its key button on a first sign-in step whose email or username field is identified only by its label, as on Temu.
- The browser extension no longer shows its key button on a newsletter email field in a page's footer, one whose label says it is for a newsletter, or one whose only button is for signing up, as on Target.
- The browser extension ignores password fields too thin to see. On a sign-in step with one, it could draw an extra key button and say "No visible, editable fields on this page." after filling the email address.
- OneDrive and WebDAV saves preserve concurrent edits when the upload response omits the file revision.
- When a WebDAV or Nextcloud server redirects a save to another page, KeeForge keeps the change and asks you what to do with it instead of counting it as uploaded.
- When a WebDAV server returns an invalid file version tag, KeeForge checks that the file on the server is unchanged before saving over it.
- Opening or syncing a database over FTP stops with a clear message when the server sends more than 512 MB, as it already does for WebDAV.
- Cloud sync rechecks the file when the provider cannot verify that the cached copy matches, so an unchanged modification date alone cannot hide a newer version.
- Editing an entry no longer removes a verification code value KeeForge can't read, such as a `steam://` one, from the entry.
- Editing an entry no longer makes its custom icon show as the default icon until you reopen the database (#462). The icon stayed in the file.
- On iPhone and iPad, tapping anywhere in a file's row opens it when you choose a database from a cloud or server account. Before, only taps on the file's name or path worked.
- The direct-download Mac app checks for updates by itself again. Since KeeForge 1.23 the daily check started only after you opened the KeeForge menu or the Updates settings.
- On iPhone and iPad, the CardNumber field of a credit card entry opens the keyboard on its numbers (#458). Tap ABC to type letters.
- The database list records when a database was last opened even if saving its unlock key to the Keychain fails, and no longer drops a nickname, Quick Launch, read-only, sync, AutoFill group or reorder change made while the list is busy (#419).
- On Mac, the Import Passwords sheet works again (#415). Since KeeForge 1.23 it opened with every control disabled, including Choose Export File…, so an Apple Passwords export couldn't be imported.
- On iPhone and iPad, iOS no longer quits KeeForge when a save, an upload or a new database is still being written after you leave the app and runs past the time iOS allows in the background. The work pauses instead and continues when you return; an upload cut off while it was being sent is kept for recovery as before.
- KeeForge no longer freezes when you return to it, or change the master key, while another save to the same local database is still finishing.
- When KeeForge can't read a database's local save record, Database Details shows one Local Save Recovery section with Try Again, instead of two, and offers Discard only when it can work. A recovery problem found while opening a database is no longer titled "Couldn't Merge Changes".
- KeeForge recognizes the first additional URL that KeePassXC adds to an entry, a field named `KP2A_URL` (#408). It is shown and edited as one of the entry's URLs, and AutoFill and the browser extension match it. Before, only numbered fields such as `KP2A_URL_1` counted.
- Passwords, custom fields, user names and URLs that wrap onto another line no longer show a hyphen at the line break that isn't part of the value (#460). The multi-line field for editing a custom field on iPhone and iPad can still show one.
- On iPhone and iPad, KeeForge remembers a key file you pick on the unlock screen once it has unlocked the database, as it already does on Mac (#448). You no longer pick it again each time, and AutoFill can use it. To change or remove it, touch and hold the database in the list.
- On Mac, AutoFill can unlock a database that uses a key file with its master password, for example to use or save a passkey (#451, #457). After you choose a key file or restart your Mac, open KeeForge once (quit it first if it is running) so AutoFill can read the file.
- Choosing Use Password in the Touch ID or Face ID prompt of AutoFill asks for the master password right away instead of showing an error first (#457).

## v1.24.1 (2026-12-29)

### Fixes

- Opening a cloud or WebDAV database no longer fails with the error `cloud.unexpected` when the database list refreshes at the same moment (#449).
- Fix a Mac App Group path comparison that could block database saves or recovery.
- On Mac, the browser extension connects in Brave (#452). Brave looks for KeeForge in Chrome's folder, so if you had already set it up, set it up again in Settings → Browsers and grant access to that folder. If your Mac doesn't have that folder, KeeForge shows you how to create it.
- The direct-download Mac app uses version 2.11.1 of its updater, Sparkle.

## v1.24.0 (2026-12-22)

### New Features

- On Mac, fill logins in your web browser with the KeeForge browser extension (#299). Turn on Settings → Browsers → "Allow browser extensions to fill from KeeForge", set up each browser there, then install the extension from the Chrome Web Store or Firefox Add-ons and pair it by checking that the code in the browser matches the one KeeForge shows. Click the key button the extension puts in a login or verification-code field (or press Option-Down there), or the extension's toolbar button, to see the logins that match the site you're on; choosing one fills it after Touch ID or your Mac password, in a prompt that names the login and the site (no prompt inside your authentication grace period). To show the key button, the extension asks to read and change pages on all secure (`https`) websites. Settings → Browsers lists paired browsers and removes them. The bridge is off until you turn it on.
- On Mac, the browser extension suggests a strong password in a sign-up form and offers to save the new login in KeeForge (#357). Click the key button in a new-password field and choose Suggest a strong password: KeeForge makes the password with your generator settings and the extension fills it in. After you sign up or sign in on a site KeeForge has no login for yet, KeeForge asks whether to save it, naming the site, the username and the database and group; nothing is saved until you click Save and confirm with Touch ID or your Mac password (no prompt inside your authentication grace period). The browser can only add new logins, never change or delete one.
- Add a Database Order sort option that lists groups and entries in the order the database file stores them, like KeePass's "No Sort" (#303). The Recycle Bin stays last, and Ascending/Descending don't apply while it's selected.
- On iPhone and iPad, choose which tiles the database home shows (#321): More (⋯) → Show Tiles turns All, Codes, Tags, and Recycle Bin on or off. A hidden tile's list opens from the More menu instead.
- On iPhone and iPad, open the password generator on its own from the die button in the database list and copy what it suggests, without creating or editing an entry (#310). On every device, the generator can also exclude characters you type, whichever set would supply them; AutoFill suggestions use the same setting.
- Retain encrypted cloud saves for recovery, queue cached changes durably, and avoid automatically resending uncertain replacement requests.
- On Mac, Quick Search remembers your search for a minute after it closes (#367). Copy the username, paste it, open Quick Search again and the same entry is still selected for the password or verification code; just type to start a new search. Locking the database or switching to another one clears it. Control-N and Control-P also move through the results.
- Spot weak passwords without opening each entry (#301). Turn on Show Password Strength (Settings → Display on iPhone and iPad, Settings → General on Mac) and every entry list shows a small four-segment strength meter on each row, rated the same way as in the entry details. The meter shows only the rating, never the password, and appears without Face ID, Touch ID or your passcode, so anyone who can see your screen can see it. It is off by default. Entries without a password, and passwords that are field references, show no meter. Rows that show a live verification code show the code instead.
- On iPhone and iPad, you can let KeeForge stay visible while your screen is recorded, shared, mirrored, or shown with AirPlay, for example to record a bug with a test database (#352). Turn off Settings → Security → Hide During Screen Recording and Sharing; anything KeeForge shows can then be captured. It is on by default, and KeeForge stays covered in the app switcher either way.
- On iPhone, iPad and Mac with iOS 26 or macOS 26, move passkeys between KeeForge and other password managers with the system's credential exchange (#382). When another app exports passkeys, choose KeeForge: it shows what it will import and adds each passkey as a new entry in the group you pick, skipping passkeys the database already has, keys it can't use, and passkeys with extension data such as PRF, which it can't store; passwords and other items aren't imported. Importing needs iOS 26.4 or macOS 26.4. To export, choose Export Passkeys… in Database Details on iPhone and iPad, or File ▸ Export Passkeys… on Mac, confirm, authenticate with Face ID, Touch ID or your device password, then pick the app that receives them. Passkeys in the recycle bin or in an entry's history aren't exported.
- Entries with a verification code show the current code and its countdown in a group's entry list on Mac, so you can copy it without opening the entry (#261). Recycle Bin rows stay unchanged.
- Add a Nextcloud database by name (#331): choose Nextcloud in Add Database on iPhone and iPad, or in Connect to Server on Mac, enter your server address and username, and KeeForge fills in the WebDAV path.
- Start a new entry from a template: Credit Card, Bank Account, Identity Document or Secure Note (#371). Choose it under Type in the New Entry form on iPhone, iPad and Mac. A template adds the matching fields, with card numbers, security codes, PINs and account and document numbers protected, and leaves out username, password, website and verification code while they're empty. The fields are ordinary custom fields with English names, so other KeePass apps show them too; a field you leave empty isn't saved, and a saved entry edits like any other.

### Changes

- On iPhone with iOS 26 or later, + next to the search field at the bottom of a group opens a dialog with Scan QR Code, New Group and New Entry instead of a menu. On iOS 27.3, New Entry in that menu ignored taps.
- Saving a cloud database no longer waits for the server: each change is saved on the device and uploaded in the background (#305). A change you save while the previous one is still uploading is saved on the device right away and uploaded once that upload finishes, instead of asking for cloud recovery (#397).
- The Authentication Grace Period has a new Never Ask option, and it is the default on Mac: after you unlock a database, revealing and copying passwords, and filling them in your browser, no longer asks for Touch ID or your password again until the database locks (#337). On Mac this also applies if you never picked a period; a period you picked, including Always Ask, is kept. iPhone and iPad still default to Always Ask, and there leaving KeeForge also ends the grace period. Change it in Settings → Security.
- On iPhone, the notice at the top of a cloud database that opened without checking for changes takes less room: it now reads "Not synced since opening" above the last sync time, beside a round Sync Now button (#332). Tap the notice for the full details.
- Display settings on iPhone and iPad show the Entry List sort options before Privacy.
- Unsaved local changes can be exported as an encrypted snapshot from Database Details, including during save recovery.
- AutoFill changes waiting for a local database can be exported as their original encrypted snapshots in Database Details. Removing a database preserves these changes until you explicitly discard them.
- Large databases open and save much faster: reading a database after unlocking takes about a twentieth of the time it did, and saving a large one about a ninth, because compression now uses every processor core. Saving also no longer opens the whole file again first, so every save skips one key derivation and one full read of the database, and it checks the file without hashing the same bytes over and over, which helps databases with large attachments. Opening needs less memory, which helps AutoFill, and databases encrypted with ChaCha20 decrypt about three times faster. The app stays responsive while a database unlocks, saves or locks, because it no longer rebuilds its search and tag lists several times over, and entry lists scroll and redraw more smoothly because they no longer re-sort every entry or decode custom icons on each redraw. AutoFill with Face ID or Touch ID is quicker: it reads the database while the prompt is up and skips rewriting saved keys that have not changed. Unlocking in the app skips the same unchanged keys and no longer waits for the copy AutoFill uses to be rewritten, which it now skips when that copy is already current. Locking no longer republishes AutoFill suggestions first, so it is quicker, and on Mac, sleep with several databases open no longer changes which database AutoFill uses. Editing and saving entries no longer republishes AutoFill suggestions when the change doesn't affect them.

### Fixes

- A cloud database with an AutoFill change that KeeForge 1.23 was interrupted while saving can be merged, exported or discarded again. Before, the leftover upload record blocked saving, merging and removing that database. A change whose upload KeeForge couldn't confirm is never sent again on its own; open the database to merge it, or discard it from the database list.
- On Mac, a key file you choose on a database's unlock screen is now remembered for that database once it unlocks it, so you no longer pick it again after quitting KeeForge (#374). A key file that didn't unlock the database is never saved. Clear Key File in the Databases window still removes it.
- Fix saving a database whose text has `<` or `&` followed by an accent or other combining mark, or that keeps a protected value KeeForge doesn't show starting with one, which made the saved file fail to open.
- On Mac, the SSH agent now starts for accounts with long names (#309). When the socket path in the app's container would be longer than macOS allows, the agent uses a shorter location, and Settings → SSH Agent says when the path is still too long. Existing `~/.ssh/config` lines keep working.
- A login created with AutoFill's Create Login for This Site now shows up in KeeForge as soon as you return to an unlocked cloud database (#323). Sync Now uploads waiting AutoFill changes first, no longer offers to merge a change that is only waiting to upload, and says plainly when changes are saved on this device but not uploaded yet (#324).
- Typing in the AutoFill picker's search no longer lags on large databases, and it now matches tags and ignores accents like the app's search (#326).
- FTP creation name conflicts keep the encrypted draft recoverable; conflict copies can try a numbered name.
- Cloud creations that have not been sent can be discarded from Cloud Recovery.
- Preserve encrypted cloud creation data when the outcome is uncertain instead of automatically creating another remote copy.
- Refusing to remove a database with pending AutoFill changes no longer permanently blocks its recovery.
- Local saves now report a completed change with a warning when final durability cannot be confirmed, keep the correct master key, and preserve pending AutoFill snapshots for explicit recovery instead of repeating an uncertain save.
- On iPhone, and on iPad in a narrow window, a database that locks by itself, after the Auto-Lock timeout or when you leave the app, now stays on its unlock page instead of going back to the database list, so Auto-Unlock with Face ID or Touch ID opens it again right away (#312). Locking with the Lock button still returns to the list.
- While a cloud database opens, the Sync step is checked only when KeeForge actually reached the cloud provider. With Sync When Opening off, or offline or signed out, it now shows as not synced instead of done (#322).
- On Mac, Manage Custom Icons has a Done button that closes it, whether you open it from an entry's icon or from Database Settings. Before, the sheet had no way to close (#362).
- On Mac, choosing Try Again after a wrong master password in AutoFill asks for the password again. Before, the AutoFill window stayed empty and could not be closed (#334).
- On iPhone and iPad, leaving Encryption Settings without saving and opening it again shows the database's current settings. Before, it showed the choice you had left without saving (#355).
- When a passkey can't sign in from AutoFill after you unlock, for example because its private key is damaged, AutoFill now says so and closes. Before, it offered Try Again, which only asked for the master password again, and on Mac left an empty AutoFill window that could not be closed.
- A User Name, URL, or Notes field that the database marks protected is now concealed and needs Face ID, Touch ID, or your passcode to show or copy, like a protected custom field, on iPhone, iPad, and Mac, including entry history and Mac quick search (#308). Lists show it masked and no website icon is fetched for a protected URL. Search still finds entries by these fields, with the values kept hidden in results; turn off Search Protected Fields in Settings ▸ Security to stop that. AutoFill always searches them. A protected Title stays visible, since it names the entry.
- On iPhone and iPad, a database in KeeForge's own folder in the Files app (On My iPhone or On My iPad ▸ KeeForge) that you remove from the list stays removed. Before, it came back the next time KeeForge opened. The file itself stays in the folder. It is listed again if you copy a changed version there or import it again.

## v1.23.0 (2026-11-22)

### New Features

- On Mac, open several databases at once, each in its own window. A new Databases window lists your databases and opens, adds, creates, or connects to them; Window ▸ Databases brings it back. Closing a database's window locks that database only. Windows that were open when you quit come back on relaunch, locked, where you left them. Database ▸ Lock All Databases locks every open database.
- The Mac app is rebuilt as a native Mac app, with the sidebar, the entry list, and the selected entry side by side in each database window:
  - The sidebar lists All Entries, Verification Codes, Passkeys, your groups, tags, and the Recycle Bin in sections you can fold. A status card at its foot shows where the database is stored and whether it is synced, syncing, offline, waiting to upload, in conflict, or needs you to reconnect, with the action that fixes it.
  - The entry list has a header with the entry count and a Sort button. Select several entries with Command-click or Shift-click to move or delete them together, and drag entries onto a group in the sidebar to move them. In Verification Codes, click a code to copy it.
  - Attachments open in Quick Look or go to the Share menu from the entry pane, and View ▸ Show in Large Type shows the password in large characters after Touch ID or your Mac password.
  - Edit an entry in place in the entry pane instead of in a separate sheet.
  - History shows each earlier version beside the current one, says how many fields differ, marks what changed, and restores a version after asking.
  - Database ▸ Password Generator opens a generator in its own window.
- A locked Mac database window shows its unlock page with the key file and Touch ID together, then the steps it is on while it opens, with Cancel. When a database can't be opened, the window says why and offers a way out: Locate Database File… for a moved file, Reconnect for a server that rejected the saved sign-in, Try Again, or Remove from List. A Read-Only badge marks a database opened read-only.
- Mac Settings opens in its own window with General, Security, AutoFill, Quick Search, SSH Agent, Appearance, Servers, and About tabs. Under Security, KeeForge can wait 1, 5, or 15 minutes in the background before it locks, instead of locking immediately; locking the screen or putting the Mac to sleep still locks at once.
- On Mac, Database ▸ Database Settings… (⌘I) gathers a database's settings in General, Security, Sync, AutoFill, and Backups tabs. Change Master Key… and Change Encryption Settings… open from there, and Encryption Settings can Benchmark the key derivation so you can see how long unlocking will take.
- On Mac, File ▸ New Database…, Connect to Server…, Import Passwords…, and Export… open as Mac sheets. Connect to Server adds a WebDAV or FTP server and browses it for the database to open. Database ▸ Discard Pending Upload… throws away changes that could not reach the server, after keeping a backup.
- On iPhone and iPad, an entry's long-press menu offers Copy Verification Code and Change Icon, with icons and the copy, edit, and delete actions in separate groups. This works in every entry list: groups, All Entries, tags, and search.
- A tag's entry list on iPhone and iPad has a Lock button and shows how many entries carry the tag.
- Edit Group on iPhone and iPad shows the icon beside the name and the tags in the same card, and explains what hiding a group from Search & AutoFill does.
- AutoFill on iPhone and iPad unlocks in a sheet that names the database and its file, with the master password field, Face ID, and Unlock, instead of a system alert.
- Change Master Key shows the strength of the new password, as New Database does.
- On iPhone and iPad, the Recycle Bin shows which group each item came from and when it was deleted, for items whose original group was recorded when they were recycled, and tells you to touch and hold an item to restore or delete it.
- On iPhone, iPad, and Mac, Restore to Group… puts a recycled item back in a group you choose, next to Restore, which returns it to its original group.
- In the entry editor on iPhone and iPad, each custom field is one row with its name and value. Protect Field and Remove Field are in the row's menu, and Reorder Fields moves them.
- On Mac, right-click or Control-click KeeForge's menu bar icon for Open KeeForge and Quit KeeForge.

### Fixes

- On iPhone, iPad, and Mac, an entry's website opens only when it is an `http` or `https` address, or a bare address such as `example.com`, which opens as `https://example.com`. Any other value, such as a `file:`, `javascript:`, or another app's link, is shown as plain text you can copy, with no open button.
- Creating a database on an FTP server that answers a missing file with a temporary error (such as `rclone serve ftp`) no longer fails as temporarily unavailable.
- On Mac, quitting KeeForge (including at logout or restart) now clears a password or other value it copied, instead of leaving it on the clipboard until the clear timeout would have run.
- Downloaded website icons are sharper. When a site offers its icon in several sizes, KeeForge now uses the largest, both for display and for the icon it saves into the database, and an icon too small to fill a large slot, such as the entry header, is shown at a crisp size on a tile instead of stretched.
- On iPhone and iPad, an entry in a group inside the Recycle Bin offers Delete Permanently, as entries directly in the Recycle Bin do, instead of Delete.
- Search finds an entry by any of its URLs, not only the first one (#289).
- Search results follow the chosen sort order and direction instead of appearing unsorted (#290).
- Downloaded website icons are no longer included in device backups; KeeForge fetches them again when needed.
- In AutoFill, an entry URL with spaces before or after it now matches its website and appears in the system's suggestions (#285).
- An additional URL kept in a protected field is now treated like any other protected field: hidden until you reveal it, revealed and copied only after the same prompt as the password, and never opened, listed as a website, or matched in AutoFill. Before, iPhone and iPad showed it as plain text with Copy and Open.
- A username, URL, note, or custom field whose field reference (`{REF:…}`) reads a password or another protected field now shows hidden in lists and entry details, and copying it asks for the same authentication as copying the password. Before, the referenced value appeared and copied without a prompt.
- After Change Master Key removes the key file, changing the master key again before locking no longer brings the removed key file back. Before, the second change could make the database require a key file you had stopped using.
- On Mac, New Database refuses to save over a database that is already in your list, instead of replacing it.
- The entry editor's Title, Username, Password, URL, and Tags labels now appear in the app's language. Before, they stayed in English.
- An AutoFill suggestion for a website no longer fills an entry whose URL has since changed to another site; the picker opens instead.
- Password import skips rows that contain a KeePass field reference (`{REF:…}`) and lists them with the other skipped rows. A verification-code setup link no longer prefills a title or user name that contains one.
- A database whose groups or data nest more than 256 levels deep now reports that it can't be opened instead of closing KeeForge or AutoFill, and a save that would nest that deeply is refused with the group or entry named.
- A cloud database no longer reports "The file couldn't be saved because a file with that name already exists" when two syncs overlap, for example Sync Now while the app refreshes after you return to it.

### Changes

- On Mac, explanations in Settings, Database Settings and the master key, encryption and server sheets are larger and shorter, with the longer caveats behind a help button.
- On Mac, Auto-Lock now defaults to 5 minutes of inactivity and offers 30 seconds, 1 minute, 5 minutes, or Never. Immediately is gone on Mac, where it never locked a database you left open; Mac installs set to Immediately, or never changed, now lock after 5 minutes of inactivity. To lock as soon as you leave KeeForge, turn on “When KeeForge is in the background for” in Settings ▸ Security. iPhone and iPad are unchanged.
- On Mac, quick search and the AutoFill picker have a new look that matches the rest of the app, and the Light, Dark, or System theme in Settings ▸ Appearance now applies to every window, sheet, panel, and alert.
- Clipboard Clear Timeout in Settings has a Never option, on iPhone, iPad, and Mac (#210). A copied value then stays until you copy something else or the database locks; on iPhone and iPad, locking when KeeForge goes to the background still keeps it so you can paste. The default stays 30 seconds.
- Sorting by title puts entries with the same title in order of their user name, such as several verification codes for one service (#271).
- Scanning a verification-code QR code or pasting a setup link in the entry editor fills an empty title and user name from the code's issuer and account, as adding a code from New already did (#270). A title or user name you already entered is kept.
- AutoFill now matches sites by one written set of rules (#285), which narrows a few matches:
  - An entry for an IP address, such as a router, is suggested only on that exact address. Before, entries for other addresses ending in the same two numbers appeared as possible matches.
  - An entry for a subdomain is no longer suggested or filled on a parent that unrelated sites share, such as `localhost`, `github.io`, or `co.uk`.
  - A passkey saved for `www.co.uk` is no longer offered on `co.uk`.
  - A page on `www.www.example.com` no longer fills every entry for `example.com`.
  - An entry URL that starts with another scheme and `://`, such as `androidapp://`, `ftp://`, or `ssh://`, no longer matches a website or appears in the system's suggestions. Before, an Android app stored as `androidapp://com.mybank.app` matched the website `mybank.app`.
  - A URL is read the way browsers read it: a backslash counts as a slash, so `https://example.com\@other.example` matches `example.com`, not `other.example`.

## v1.22.0 (2026-11-16)

### New Features

- On iPhone and iPad, insert a verification code through the system AutoFill text menu when an app does not recognize its code field.
- KeeForge for Mac can be installed with Homebrew: `brew install --cask keeforge/tap/keeforge` installs the direct-download build, which then updates itself (#254). See [KeeForge/homebrew-tap](https://github.com/KeeForge/homebrew-tap) for the one-time `brew trust` step.
- iPhone Duo support: opening the phone switches to the iPad layout, with the list beside the entry, and closing it switches back. The open group, the entry you were viewing, search, selected entries, and an unsaved new or edited entry or group all stay as they were. The same now holds when you resize KeeForge's window on iPad.
- The password generator creates passwords up to 128 characters long; before, the length slider stopped at 64 (#272).
- A protected custom field, once revealed in the entry editor, edits in a box that wraps and grows over several lines, like other custom fields. Before, it edited on a single line, which made long values such as secure notes hard to change (#284).
- Create Key File makes a new key file while you create a database or change its master key, so you no longer need another KeePass app for it. KeeForge saves it where you choose as a KeePass `.keyx` file, which KeePass and KeePassXC also open. Keep a copy somewhere safe: without the key file, the database can't be opened (#273).

### Fixes

- When a save stops because of a character a database cannot hold, the message names the entry or group and the field it is in, so you can find and remove it. Before, it named only the character.
- Opening a database written by KeePassXC 4.1 with extension data on an entry or group (browser integration, for example) no longer replaces the entry's or group's modification time with that data's own timestamp, which also affected which side won a sync merge.
- Saving keeps the protected values inside parts of a database KeeForge does not edit when there are two or more in one place. Before, they were scrambled and read back empty.
- A protected value whose stored text is wrapped across lines no longer garbles every protected value after it. A database whose protected value cannot be decoded at all now reports that instead of opening with wrong values.
- Saving no longer deletes a creation, modification, or move time, or a history or maintenance setting, that KeeForge cannot read; it is kept as written.
- Saving keeps data another app stored at the top level of a database, beside its settings and groups. Before, KeeForge removed it.
- On iPhone and iPad, KeeForge's cover now holds in places where it could slip. The app switcher shows the cover instead of the screen you left. During a screen recording, mirroring, or AirPlay, KeeForge stays covered when Face ID, Control Center, Notification Center, or a system alert appears, after you close Control Center or return to the app, and when the recording started before you opened KeeForge. While the cover is up, taps no longer reach the hidden app and the keyboard closes, so nothing typed shows in the recording.
- Password and verification-code pickers show credentials for the exact requested host first, offer related hosts as possible matches when none match, and let you search all credentials, including entries without a URL. Rows show the associated hosts, and search includes additional URLs.
- In Mac AutoFill, a request to choose a verification code now opens KeeForge's picker.
- In AutoFill, a picker you already dismissed can no longer cancel the next request.
- On iPhone and iPad, cancelling the Face ID or Touch ID prompt that opens a database by itself now shows the unlock page, so you can enter the password or try again. Before, KeeForge kept showing the opening screen until you swiped it away (#268).
- In AutoFill, a search that matches none of the possible matches no longer leaves an empty "Possible matches" heading.
- In the Mac app downloaded from the website, the update window shows the release notes instead of a GitHub page.
- In AutoFill, entering the master password for a database whose saved key file can't be read now says that the key file is the problem. Before, AutoFill tried the password without the key file and reported a wrong password or a corrupted file, even when the password was correct (#274).
- An XML key file with a non-ASCII character near its start now opens its database. Before, KeeForge could misread it as a plain file and derive the wrong key.
- On iPhone and iPad with Touch ID, the Auto-Unlock setting now says Touch ID instead of Face ID.
- Clearer messages when a database can't be opened: a damaged header and a database too large to open now say so, instead of "Not a KeePass Database" or a generic decompression error. Key files marked version 2.1 now open, and key files with a version KeePass doesn't define say that the version is unsupported.

### Changes

- Turning on Expires for an entry without an expiry date now proposes today at midnight, as KeePass does, instead of a month from now. Saved without changing the date, the entry shows as expired; the presets still set a date 1, 3, 6, or 12 months ahead (#275).
- German and Spanish now address you informally (du, tú) everywhere, matching iOS and macOS; before, they switched between formal and informal. Chinese uses 你 throughout, and several inconsistent terms were corrected across languages.
- The Mac app downloaded from the website checks for updates automatically once a day, without first asking. Turn it off in Settings → About → Updates, where you can also check now.
- iPhone and iPad have a new look built from standard iOS layouts. A database opens on tiles for All Entries, Verification Codes, Tags, and the Recycle Bin with their counts, above its groups; the tiles replace the view menu, so a database now always opens on this overview. Select Entries, Sync Now, and Database Details move into a More menu; selecting entries works like Notes, with Select All and Done at the top and Move to Group at the bottom, and from iOS 26 Delete joins it there and search and New sit at the bottom of the screen. Entries show their icon, or their initials when they use the default key icon, and entry details list fields as label and value rows, with Lock beside Edit and a banner on expired entries. The entry editor groups its fields into Basics, URL, and Tags, and entry history shows the current version above earlier ones. New also offers Scan QR Code, which adds a verification code to a new or existing entry. Unlocking opens as its own page from the database list, with the database's name and file in the navigation bar and the key file and hardware key together in one card. A wrong password or key file shows what went wrong in a card above the fields, so you can correct it and unlock again; other failures explain what went wrong with their recovery actions. The launch screen and the cover shown while KeeForge is in the background use a rounded icon on the app's plain background, and the cover fades out when you return. While the screen is recorded or shared, the cover says that KeeForge's content is hidden. The database list shows each database as a row with its storage icon, file, and when it last synced or was opened, and the database's name sits level with its buttons at the top of the screen. In Database Details, Share is now Export…; the database list keeps Share. New Database shows its settings as label and value rows with the encryption choices always visible and a password strength meter, and the password generator shows its suggestion centered with a strength rating and Regenerate below it and a sample of each character set. While a database opens, KeeForge shows the steps it is on: syncing with the cloud, decrypting, and opening. The database list and Database Details say in words when changes are waiting to upload ("1 change waiting to upload"), and most explanatory footnotes are gone. AutoFill uses the same look and shows each entry's custom icon, and on iPhone and iPad the website icons KeeForge has already downloaded; when nothing matches the website, it names the site and offers to create a login for it or show all credentials. The Mac app keeps its layout; its New Database and password generator sheets follow the same changes.

## v1.21.0 (2026-11-08)

### New Features

- On Mac, use SSH keys stored in KeeForge with `ssh`, `git`, and other SSH clients (#163). Turn on Settings → SSH Agent → "Enable SSH Agent", click "Copy SSH Configuration" and paste it into `~/.ssh/config`, then choose which keys of the unlocked database the agent offers. KeeForge uses an entry's attached OpenSSH private key, including entries set up with KeeAgent, KeePassXC, or Strongbox; Ed25519, ECDSA, and RSA keys without a passphrase are supported, and other keys are listed with the reason they can't be used. Keys are only available while their database is unlocked: locking or closing it makes them unavailable right away, and no key file is written to disk. The agent is off until you turn it on.
- Choose how long Face ID, Touch ID, and Apple Watch keep unlocking a database after its master password was last entered, in Settings → Security → Require Master Password: every 14 days, every 30 days, or Always to keep no saved unlock key and enter the password every time. It applies in the app and in AutoFill, keeps a saved unlock key from staying on the device indefinitely, and helps you remember the password. The default, Never, keeps unlocking as before.
- Generate word-based passphrases on iPhone, iPad, and Mac with a chosen word count and separator. The saved mode and options also apply to iOS AutoFill generation (#187).
- On iPhone and iPad, Export Copy is now Share, in the database list, Database Details, and the stuck-upload alert. The share sheet still offers Save to Files and can also send the database with AirDrop or open it in another KeePass app; backups in Database Details are shared the same way. Mac keeps Export Copy (#117).
- Turn off the What's New sheet that appears after an update on iPhone, iPad, and Mac in Settings → Display → "Show What's New After Updates" (#247).

### Changes

- In AutoFill on iPhone, iPad, and Mac, an entry you find through search or Show All Credentials can now remember the website you're on, so it's suggested there next time (#122). Tap "Add … to this entry" under the entry. The confirmation shows the exact website address next to the entry's saved URLs and warns when the address isn't related to any of them, which is what a lookalike phishing site looks like. Possible matches use the same confirmation, and the action now saves only the site's address, not the full page URL.
- When AutoFill saves a new login or creates an entry, the entry's URL is now the site's address (such as `https://accounts.example.com`) instead of the full page URL with its path and query.
- KeeForge now asks for an App Store rating at most once per version, after a few successful saves or regular AutoFill use, and never right after an error.
- Unlocking a cloud database with Face ID or Touch ID is faster: KeeForge checks the cloud copy while the prompt is up instead of after it.
- Face ID, Touch ID, and Apple Watch unlock, in the app and in AutoFill, open an unchanged database without repeating the key derivation, often the slowest part of unlocking. KeeForge keeps the derived key for the version it last opened or saved, with the same Keychain protection as the saved unlock key, and runs the full derivation again whenever the file has changed elsewhere. Databases that need a YubiKey always run it.

### Fixes

- In AutoFill, Possible matches no longer offer to add the website to an entry of a read-only or KDBX 3.1 database. Adding the URL there couldn't be saved and cancelled the whole fill.
- In Mac AutoFill, a few error messages (such as the one for a database in the Trash) now appear in your language instead of English.
- AutoFill no longer saves a login or passkey whose username or password from the website contains a KeePass field reference (`{REF:…}`), and never takes one into a new entry's title or URL. A website could otherwise have made a later fill send it values from your other entries, a variant of KeePassXC advisory GHSA-2vm2-vmc3-vccr.
- On iPhone and iPad, the top of the Groups view no longer repeats "Groups" as a section header under its title (#264). Inside a group, the Groups and Entries headers still separate subgroups from entries.
- On Mac, the privacy cover shown over KeeForge's windows while another app is active now follows the windows' rounded corners instead of sticking out past them (#263).

## v1.20.0 (2026-11-02)

### New Features

- On Mac, the Touch ID setting is now Auto-Unlock with Touch ID and covers the app as well as AutoFill: it prompts when opening a database or returning to its locked window, without clicking the unlock button. If you turned it on for AutoFill, you will now see these prompts in the app too (#146).
- Keep a newly saved entry open on iPhone, iPad, and Mac so it is immediately available without finding it again in the list (#119).
- Rename and delete custom icons stored in a database on iPhone, iPad, and Mac, from Database Details or the entry icon picker. Entries, groups, and history versions that used a deleted icon return to their default icon. Naming an icon upgrades a KDBX 4.0 database to KDBX 4.1 (#202).
- Protect or unprotect custom fields in the entry editor on iPhone, iPad, and Mac. Protected values stay hidden until revealed and use standard KeePass protection when saved (#217).
- Reorder custom fields in the entry editor on iPhone, iPad, and Mac, with the chosen order retained when saving and reopening entries (#216).
- Restore entries and groups from the Recycle Bin on iPhone, iPad, and Mac, returning them to their original group when known or choosing another destination (#223). Moving an item to the Recycle Bin records its original group, which upgrades a KDBX 4.0 database to KDBX 4.1, as KeePassXC does.

### Fixes

- Cancelling the Face ID or Touch ID prompt when unlocking now returns to the unlock screen instead of showing an error, on iPhone, iPad, and Mac.
- Locking a database while it reloads after a save conflict now keeps it locked on iPhone, iPad, and Mac. Before, the finished reload could reopen it, and moving the app to the background or locking the Mac screen during the reload did not lock it.
- A credential or passkey saved through AutoFill to a cloud database is still uploaded when a later AutoFill save to that database fails, on iPhone, iPad, and Mac.
- When two saves to the same local database overlap, for example from the app and AutoFill, the later one now reports a save conflict instead of silently replacing the changes the other one just saved.
- The Mac group sidebar keeps its resized width when locking and unlocking a database in the same window (#227).
- On iPhone and iPad a database opens on the view you picked last (All Entries, Groups, Verification Codes, or Tags), including after locking or restarting the app, instead of always on All Entries (#230). The Recycle Bin is never where a database opens.
- On iPhone with larger text, the database's view title no longer gets a second view menu behind a "…" button in Groups, All Entries, Verification Codes, and Tags (#226). The title is the only view menu in every view, before and after it scrolls into the navigation bar, and the bar keeps Lock, Add, Sort, and Settings in view.
- The bars at the top of an open database, such as the unsaved-changes bar, no longer show the list through them when it is scrolled up (#231).

### Changes

- Cloud databases keep a compact Sync Now shortcut on iPhone, iPad, and Mac. Tap or click its status icon to see why a cloud check was skipped, the last sync time, the latest result, or AutoFill changes still waiting to upload (#232).

## v1.19.0 (2026-10-19)

### New Features

- Add more URLs to an entry while editing it on iPhone, iPad, and Mac: Add Another URL below the URL field adds one, and each extra URL has its own remove button (#209). They are saved as `KP2A_URL` fields, so KeePass2Android and KeePassXC read them too, and AutoFill matches them like the main URL. Extra URLs already stored in an entry now appear as URL rows in the editor, and an entry no longer lists them a second time under Custom Fields.
- Move several entries to another group at once (#186). Long-press an entry (right-click on Mac) and choose "Select Entries", tap the other entries you want, including ones in other groups or in search results, then choose "Move to Group" and pick the destination. The selected entries are moved and saved together.
- KeeForge now speaks Russian: a full Russian (Русский) localization across the app and the AutoFill extension, plus translated README and contributor docs (#180).

### Fixes

- AutoFill no longer keeps an outdated copy of a database when a save could not update that copy (#207). The copy is removed instead, so AutoFill reads the saved file where it can and otherwise stays unavailable for that database until KeeForge opens or saves it again.
- Verification codes that KeePass stores in its own fields with SHA-256 or SHA-512 now show the correct code, and saving keeps their algorithm (#205). KeeForge also writes the algorithm under the name KeePass documents, including for codes added by typing a setup key. If an earlier version already saved such a SHA-256 or SHA-512 entry, choose its algorithm again in the entry editor.
- Verification codes that KeePass stores with a UTF-8, hexadecimal, or Base64 secret now show their code, and saving no longer removes them from the database.
- Mac AutoFill can save a new passkey into a database opened from a file (#182). Registration used to stop with a permission error, because the AutoFill extension cannot open that file itself. The passkey is now kept by KeeForge and offered for sign-in on this Mac, and it is written to the database file the next time you unlock that database in KeeForge; the passkey form says so. Until then other apps and devices do not see it. Changes another app made to the file in the meantime are kept. If the passkey cannot be combined with the file, KeeForge says so and keeps it as a backup in Database Details that is never rotated out.
- Custom group icons now appear in the Mac sidebar, matching iPhone and iPad (#224).
- Search stays responsive in large databases on iPhone and iPad (#211).
- Groups, All Entries, Verification Codes, and the Recycle Bin open without stalling when they hold thousands of entries on iPhone and iPad.
- A database import, relink, or key file selection through Files that fails now shows an error instead of failing silently (#220).
- New database names preserve percent characters, and the creation form explains when unsupported filename characters are replaced (#219).
- On Mac, locked or read-only key files can now be linked and remembered for a database (#215).
- On iPhone and iPad, typing, scrolling, and tapping buttons now restart the auto-lock timeout, so a database stays unlocked while you use it.

### Changes

- On iPhone, and on iPad in a narrow window, an open entry no longer shows the Lock button next to Edit, so the entry's title has more room. Go back to the list to lock the database; the Lock button there is unchanged.

## v1.18.0 (2026-10-12)

### Changes

- Direct Mac release exports can select locally installed signing profiles after a Developer ID certificate replacement.

### Fixes

- Prevents database corruption when notes or other text contain unsupported characters such as NUL (#181). Saving stops with an error and keeps the previous database readable. Already affected databases are not repaired by updating: restore a readable backup or use the [KeeForge KDBX recovery tool](https://github.com/KeeForge/kdbx-recovery) to create a recovered copy.
- On Mac, with Lock Automatically set to "When KeeForge Is Not the Active App", the Touch ID or password prompt for viewing or copying a password no longer locks the database (#203).
- The Face ID and Touch ID unlock buttons now use the selected app language (#183).
- Group deletion actions now use the selected app language on iPhone, iPad, and Mac (#184).
- Restoring an earlier entry version keeps that version's expiration settings after saving and reopening the database.
- WebDAV folders with percent sequences such as "%20" in their names now open correctly, and databases opened from or created in them keep the correct path.
- AutoFill changes in cloud databases stay queued if KeeForge opens while AutoFill is still saving, preventing an interrupted save from losing its pending upload.
- Entries and groups with matching names or dates keep a stable order when sorted descending.
- Notes keep their original line endings after saving. Imported group names, custom field names, and attachment names keep their whitespace.
- Protected fields from other KeePass apps stay protected when saving.
- Retrying a failed new-entry save no longer creates duplicate entries, and Save and Lock keeps edits made after a failed save.
- Opening or closing a database now preserves unsaved editor changes until you choose to save or discard them.
- Switching entries conceals revealed fields, and verification codes refresh when their setup changes. Authentication that finishes after a lock or selection change cannot reveal or copy stale secrets.
- Attachment previews and imports no longer reopen or change an editor after it has closed or the database has locked.
- AutoFill ignores late results from cancelled requests instead of applying them to a newer request.
- Switching cloud accounts clears the previous account’s files. Closing creation or connection forms no longer lets late results reopen them.
- Website icons refresh when an entry’s address changes, and selecting a key file no longer blocks the unlock screen while it loads.
- Tip jar purchase notices are translated, and unsupported verification-code lengths show the correct explanation.
- On Mac, the setup-link and AutoFill passkey forms show editable fields correctly, and disabling the menu bar stops shortcut recording.
- The direct-download Mac app keeps Check for Updates available in step with the updater.
- The group editor stays open until a save conflict has been resolved, so you can finish saving without losing your place.
- AutoFill keeps suggestions up to date on iOS 27 and macOS 27, where the system no longer lets KeeForge read back the suggestions it has published. With more than one AutoFill database on these systems, turning one off or removing it clears all suggestions until you next unlock the others, and a deleted entry's suggestion can remain until then or until you use Clear AutoFill Entries.
- Database context menus open without delays on iPhone and iPad. Tap Edit to reorder databases.
- When the saved Face ID, Touch ID or Apple Watch key can no longer be used, for example after enrolled fingerprints change, the unlock screen now says so and asks for your master password, which saves a new key.
- After a cancelled or failed Face ID or Touch ID unlock, the error screen now also shows the password field, so you can unlock with your master password right away.
- AutoFill on iPhone and iPad now searches a database opened from the Files app in its current state, so credentials another app or device added since KeeForge last opened it are found (#167). Cloud databases, and every database in Mac AutoFill, still search the copy KeeForge last saved; when a search there finds nothing, AutoFill now says when that copy was last updated and directs you to unlock the database in KeeForge. For cloud databases, use Sync Now in Database Details to refresh it.
- Restoring an earlier version of an entry no longer warns that the current contents will be lost when the database keeps history. The confirmation gave that warning whenever there were no unsaved changes, even though the replaced contents were kept as a new history version.
- The Delete and Remove swipe actions on entries, groups, and databases stay red when a custom accent color is selected.
- The AutoFill screens for saving a new credential or passkey on iPhone and iPad show their full title in every language. The save button moved from the navigation bar to the bottom of the screen.
- On the unlock screen, the Key File and Hardware Key rows no longer squeeze their value at large text sizes: the value moves onto its own line instead of breaking inside a word or shrinking to an ellipsis.
- The macOS AutoFill settings note that suggestions come from one database at a time now appears only on macOS versions that have that limit.

### New Features

- AutoFill suggestions in Safari and other apps now show an entry's own website, such as "wiki.example.com" instead of "example.com", so logins on different subdomains of one site can be told apart (#173). Verification code suggestions now show the user name next to the entry's title, so two accounts on the same site can be told apart too. Both take effect the next time you unlock the database in KeeForge.
- Settings are easier to scan on iPhone and iPad. Each row in Settings now shows what is currently set — the auto-lock timeout, whether AutoFill is on and for how many databases, the theme, the connected cloud accounts — and Cloud Accounts has its own screen. Database Details is now a short list instead of one long form: a header with the file name, format, and size, then General, AutoFill, Master Key, Encryption, Cloud Sync, and Backups & Export, each showing its current state and opening its own screen. Nothing was removed; the Mac settings window keeps its tabs, and Database Details on Mac uses the same list. In the tip jar and on the About screen, descriptions, prices, and link titles now use the regular text color, so they stay readable with any accent color.
- iPhone and iPad: choose what an open database shows (#100, #108). Tap the title to switch between All Entries, Groups, Verification Codes, Tags, and the Recycle Bin. On iOS 26 and later the search field moves to the bottom of the screen; earlier versions keep it under the title and get the menu as a toolbar button. A database now opens on All Entries, which lists every entry with its group. Verification Codes shows the current code of every entry that has one, with its countdown and a copy button. The Recycle Bin and Tags are opened from this menu instead of the group list.
- Add and remove an entry's attachments in the entry editor, on iPhone, iPad, and Mac (#162). Under Attachments, tap "Add Attachment" to pick one or more files, or the remove button next to an attachment to take it off the entry; the changes are saved with the entry. A file whose name is already taken on the entry gets a number, such as "scan (2).pdf". A removed attachment stays in the entry's history, as in other KeePass apps. Attachments you don't change stay exactly as they were.
- Set, change, or remove an entry's expiration date in the entry editor (#120). Under Expiration, turn on Expires and pick a date and time, or choose a preset: in 1, 3, or 6 months, or in 1 year. Moving an expired entry's date into the future, or turning Expires off, clears its expired status.
- Change an existing database's key derivation to AES-KDF (#168). In Database Details → Encryption → "Change Encryption Settings…", choose AES-KDF under Key Derivation and set its rounds (1,000,000 by default). AES-KDF only strengthens the master key; the Encryption setting still chooses the cipher. A database that already uses AES-KDF now shows its rounds there and can change them. New databases still use Argon2id.
- Mac: unlock a database with Touch ID or your Apple Watch (#66). After you unlock with your master password once, the unlock button accepts either one. KeeForge never starts the prompt on its own, the Mac login password is not accepted instead, and AutoFill still asks for Touch ID only.
- Choose how soon KeeForge asks you to authenticate again before showing or copying a password or protected field (#101). Settings → Security → "Authentication Grace Period" offers Always Ask (the default, as before), 30 Seconds, 1 Minute, and 5 Minutes, counted from the last unlock or successful authentication. Locking the database always ends the period, and so does leaving the app on iPhone and iPad. Always Ask or a shorter period applies at once, a longer period from the next authentication, and AutoFill is not affected.
- A password or passkey saved through AutoFill no longer gets stuck when the cloud copy of the database changed in the meantime (#149). Open the database and tap "Merge Changes" in the notice at the top: KeeForge combines the change with the cloud copy the way KeePass merges databases and uploads the result. If the merge can't be done safely, nothing changes, and the message explains what to do instead, such as merging the change in another KeePass app.
- Open a cloud database without syncing it first (#67). In Database Details → Cloud Sync, turn off "Sync When Opening" and KeeForge opens the copy saved on your device right away, without contacting Dropbox, OneDrive, WebDAV, or FTP. A banner in the unlocked database says the cloud wasn't checked and when it last synced; tap Sync Now there, or in Database Details, to get newer changes. Saving still checks the cloud copy first and stops with the usual conflict choices if it changed in the meantime. The first open still downloads the database, and changes saved through AutoFill still upload as before.
- Import passwords exported from Apple's Passwords app on iPhone, iPad, and Mac (#157). Unlock a database, open Database Details, choose "Import Passwords…", and pick the CSV file the Passwords app exported. Before anything is added, KeeForge shows how many entries it will import, which rows it can't read and why, and which rows look like logins the database already has; those are skipped unless you turn that off. Choose the group the entries go into, then import. Titles, websites, user names, passwords, notes, and verification codes come along. A verification code setup KeeForge can't generate codes from is kept in a protected field named OTPAuth. The export file isn't encrypted, so delete it once you've checked the imported entries. Files from other password managers aren't supported yet.
- KeeForge now speaks Italian: a full Italian (Italiano) localization across the app and the AutoFill extension, plus translated README and contributor docs (#161).
- The entry editor now shows the current verification code as soon as you add one, before you save the entry (#123). After scanning a QR code (iPhone and iPad), pasting a setup link, or typing a setup key, enter or copy the code shown under One-Time Password to finish turning on two-factor authentication for that account. The code follows your changes to the digits, period, and algorithm; while the secret key can't produce a code, the editor asks for a valid one instead.
- On Mac, search your open database from the menu bar (#156). Turn on Settings → Menu Bar → "Show KeeForge in the Menu Bar", then click the key icon, or record a quick search shortcut there that works from any app. Pick an entry to copy its user name, password, or verification code, or open it in the main window. Entries show only while the database is unlocked, and copying a password asks for Touch ID or your login password, as in the main window. The menu bar item and the shortcut are off until you turn them on. Quick search covers the database open in the main window, and closing that window still locks it.
- The iPhone and iPad app running on a Mac now suggests the native Mac app (#174). A banner on the database list offers "Open Mac Version", which opens KeeForge's App Store page; dismiss it and it stays hidden. It does not appear on iPhone, iPad, or in the native Mac app.

## v1.17.0 (2026-10-06)

- iOS: officially released on 2026-10-06, App Store build 67 ([source tag](https://github.com/KeeForge/KeeForge/tree/v1.17.0-ios)).
- macOS: released on 2026-10-03, build 60 ([source tag](https://github.com/KeeForge/KeeForge/tree/v1.17.0-mac)).

### New Features

- Standard KeePass icons now use distinct semantic colors throughout entry and group lists, icon pickers, entry details, and AutoFill. Settings → Display also offers an app-wide accent color picker. Custom icons and website icons continue to display in their original colors (#110).
- KeeForge now speaks Japanese: a full Japanese (日本語) localization across the app and the AutoFill extension, plus translated README and contributor docs.
- Open, save, and create databases directly on an FTP server (#115). Add Database → FTP asks for the server address, username, and password. FTP is unencrypted, so connecting requires turning on "Allow Unencrypted FTP"; use it only on a network you trust. Avoid editing the same FTP database from multiple apps or devices at once: simultaneous saves can overwrite each other. Encrypted FTPS and SFTP are not supported yet.
- Change a database's encryption settings (#98). With the database unlocked, open Database Details and choose "Change Encryption Settings…" to pick the cipher (AES-256 or ChaCha20), a key derivation strength (Argon2id Balanced, Strong, or Maximum), and whether the file is compressed. The master key stays the same. The same choices are offered as when creating a database; a database using Twofish, Argon2d, or AES-KDF keeps that setting unless you pick another one.
- Choose the group AutoFill saves new passwords and passkeys into, per database (#114). Unlock the database, open Database Details, and pick a group under AutoFill → "Save New Entries To". Until you choose one, new entries go into the database's top-level group as before; if the chosen group is deleted or moved to the Recycle Bin, they go there again. The AutoFill screens for saving a password or passkey now show which group the entry goes into.
- Open databases that also need a YubiKey (#62). On a supported iPhone, choose your YubiKey slot under Hardware Key on the unlock screen, then hold the key to the iPhone to read it over NFC. This works with KDBX 4 databases and HMAC-SHA1 challenge-response. On those devices, a database that won't open with its password alone now suggests adding the YubiKey. These databases open read-only. Wired connections, iPad, AutoFill, and the Mac app can't use a YubiKey yet.
- Add, rename, edit, and remove an entry's custom fields in the entry editor (#107). Protected fields stay protected, including after a rename, and show hidden until revealed. Fields you add are not protected, unless one takes the name of a field this entry already protects; it is then shown hidden too.

### Fixes

- On Mac, arrow-key navigation in the group sidebar works reliably after selecting a group.
- On Mac, a database moved to the Trash now shows Finder recovery steps instead of directing you to the iPhone and iPad Files app.
- The Hardware Key control on the unlock screen now fills the row, making it easier to tap.
- Some text stayed English in every language: the group delete confirmation joined its entry and group counts with an English "and", and the cloud sync status read "Healthy", "Disconnected", or "Sync older than 24h" in Database Details and the database list. All of it is translated now.
- Cloud sync warnings now follow the language you read the app in. A warning recorded before you switched languages kept showing up in the old one.
- Deleting an entry from the search results works again. Tapping Delete in a search result's long-press menu did nothing, and swiping to delete there made the row disappear without actually deleting the entry.
- On iPhone and iPad, the key icon in the AutoFill bar above the keyboard now opens KeeForge so you can search for and pick a credential (#129, #132). It used to fill the suggested one straight away, which left no way to reach another entry — for passwords, passkeys and verification codes alike. Tapping the suggestion itself still fills it directly.
- The verification code icon on a search result now appears or disappears as soon as you add or remove the entry's code (#111). Before, it kept its old state until you cleared the search and searched again.
- Databases whose file name doesn't end in `.kdbx` can now be opened from Dropbox, OneDrive, WebDAV, and FTP (#113). Turn on "Show All Files" at the top of the file browser to see every file, not just `.kdbx` ones. Picking a file that isn't a KeePass database shows an error when you unlock it.
- A database opened through the Files app can be reconnected when it becomes unavailable after a cloud app such as Nextcloud or iCloud Drive replaces the file during sync (#53). Tap Locate Database File on the error screen and pick the current file. The database keeps its name, key file, Face ID or Touch ID unlock, AutoFill setting, and backups, so you no longer have to remove and re-add it. Databases on a server that can't be reached still need the connection back; KeeForge doesn't open an offline copy of them.
- On iOS 26.2 or later, saving a password from an app that isn't linked to a website now names the new entry after the app (#137). KeeForge used to store the app's internal ID as the entry's web address, which could make AutoFill treat the entry as a match for an unrelated website — for example, a bank app's password could be offered on `mybank.app`. Entries saved that way before this fix keep the app ID in their address field, but AutoFill no longer offers them for that website.

## v1.16.0 (2026-09-21)

### New Features

- KeeForge is now a native Mac app, for macOS 15 or later. It opens local database files and WebDAV, supports AutoFill, and is available from the Mac App Store or as a direct download. Dropbox and OneDrive are not on Mac yet; open your synced folder as a local file instead.
- Long-press an entry in a list to copy its username or password without opening it (#102). Copying the password asks for Face ID, Touch ID, or your passcode first, the same as in the entry itself.
- Duplicate an entry (#104). Long-press an entry and choose "Duplicate" to open a New Entry form already filled in from it, including its password, tags, custom fields, and verification code. Pick a different group for the copy before saving if you want it somewhere else. The copy does not carry over attachments, entry history, passkeys, or a custom icon.
- The password generator now remembers your settings (#97). Length, character sets, and "Exclude Ambiguous Characters" carry over the next time you open it. On iPhone and iPad, the password suggested when creating an entry from AutoFill uses the same settings.

### Fixes

- Changes typed into an entry or group you're editing are no longer lost when the database locks. KeeForge now asks whether to save or discard them first, instead of closing the editor and dropping them.
- If a save failed, the prompt shown when the database locks now offers to try saving again, rather than only discarding the changes or staying unlocked.
- The Lock button moved to the right side of the navigation bar, away from the Back button it was easy to hit by mistake (#106).
- The New Entry button now reads "Create" when you're creating an entry (including from Duplicate), instead of "Save". Editing an existing entry still says "Save".
- The Recycle Bin now sorts to the bottom of the group list instead of above your own groups, matching where most KeePass apps keep it.
- The read-only badge in a database's toolbar is no longer a second lock icon beside the Lock button. It is now a reading-glasses badge, sized like the buttons around it, and tapping it says why editing is off.
- iPad: the database list sidebar's rows sat on a card slightly *darker* than the sidebar behind them, so nothing stood out. The list now uses the standard sidebar look, matching the group sidebar of an unlocked database. The iPhone list is unchanged.
- Settings' Cloud section now says how to connect an account when none is connected, instead of showing only "No cloud accounts connected".
- Reordering databases in the list now takes effect straight away (#109). Dragging a database to a new position used to snap back to the old order until you left the app and came back, and dropping a database between two others further down the list put it in the wrong place.
- iPad and Mac: removing the database you had selected now clears the panel beside the list, instead of leaving it showing the database you just removed.

## v1.15.0 (2026-08-21)

### New Features

- Entries and groups can now be moved to another group (#80). Long-press an entry or group and choose "Move to Group" to pick a destination; the picker hides the recycle bin and (for a group) its own subtree, and moves sync correctly as KDBX location changes so other KeePass apps and the merge engine see them.
- Choose the encryption cipher and key-derivation strength when creating a database (#88). A collapsed Advanced section in the New Database form offers AES-256 (default) or ChaCha20, and three Argon2id presets — Balanced (64 MB, 10 iterations, the previous fixed default), Strong (128 MB), and Maximum (256 MB, 12 iterations) — with a live summary of the selected settings and a note that stronger settings unlock more slowly and can exceed AutoFill's memory allowance on some devices. The default path is unchanged, and every new database is validated against the AutoFill extension's KDF resource policy before it is saved.
- Shared databases merge instead of colliding (#58). When another device or app changed the database while you were editing, the save-conflict prompt now offers "Merge Changes": both sets of record-level changes are combined the way KeePass 2.x Synchronize and KeePassXC merge do — newest edit wins per entry with the other version kept in its history, deletions and moves carry over, and a deletion never beats a later edit. Merged databases are verified against real KeePassXC as part of the compatibility gate. When a merge can't be proven safe (for example the two copies' attachments diverged), KeeForge says why and the existing reload / conflict-copy options remain, so nothing is ever lost silently.

### Fixes

- App Store compliance: added Apple privacy manifests (`PrivacyInfo.xcprivacy`) to the app and AutoFill extension targets declaring the required-reason APIs in use (UserDefaults, file timestamps) with no tracking and no analytics, and replaced the legacy `armv7` entry in `UIRequiredDeviceCapabilities` with `arm64`.
- KeePass field references now resolve (#90). An entry whose username, password, URL, notes, or custom field holds a `{REF:…}` reference — for example `{REF:P@I:…}` pointing at another entry's password — shows, copies, and AutoFills the referenced value instead of the literal text. Editing still shows the reference itself, so saving keeps it intact.
- iPad layout pass (iPad mini, Air 11", Pro 13", both orientations):
  - "New Entry" from the group list's + menu and "Edit Group" from a group's context menu now open in the wide detail column instead of being squeezed into the sidebar while the detail column sat idle on "Select an Entry".
  - Attachment previews open in a page-sized Quick Look sheet with a title bar, Done, and Share, instead of a bare card with the file jammed against its top edge and no way to close it but a swipe.
  - "Restore this version?" and "Remove from List" confirmations pop over the button that raised them instead of floating in the middle of the screen.
  - The detail column no longer says "Select a matching entry" while the sidebar's search says "No Results".
- The entry icon on the entry screen now carries a small pencil badge, so it's clear that tapping it opens the icon picker. Read-only databases still show the plain icon.
- Quick Launch now works with more than one database in the list (#89). Enabling it on a database opened that database automatically on launch only while it was the sole database; with two or more, the flag was shown but ignored. The flagged database now opens on cold launch regardless of how many others are listed.
- When the iPad app runs on a Mac ("Designed for iPad"), Settings is reachable again: the app menu's Settings… item (⌘,) now opens KeeForge's own Settings instead of a generic compatibility window, and a Settings gear sits in the detail column's toolbar whether or not a database is unlocked (#69).
- Saving an entry into a save conflict no longer leaves the entry editor stuck open behind the conflict prompt. The editor now stays put while the conflict is being resolved and closes on its own once the edit has actually been written (merged, or saved as a conflict copy); choosing Cancel keeps you in the editor so you can retry.
- A cloud or WebDAV database whose server doesn't answer now opens from the local cached copy after about ten seconds instead of waiting out the full network timeout (#95). The open shows the existing "Using the cached copy offline." notice; edits can't be saved to the server until it is reachable again. A WebDAV server that answers 502/503/504 (a gateway that can't reach its backend, or maintenance) takes the same calm cached-copy path instead of surfacing a server-error message.

### Security

- Key material lives in memory for less time (#93 follow-up). The composite key — the value that decrypts a database and the one Face ID/Touch ID unlock stores in the Keychain — is now held as a CryptoKit `SymmetricKey`, whose backing storage CryptoKit zeroes when the last reference goes away, instead of a plain byte buffer, and the intermediate buffers KeeForge builds while deriving keys (the master password's UTF-8 bytes and hash, the key-file digest, the transformed key, master and HMAC keys, per-block HMAC keys, and the ChaCha20 outer-cipher state) are wiped with `memset_s` as soon as they are no longer needed. Argon2 now calls the reference C implementation directly instead of through the Argon2Swift wrapper, which had left several unwiped copies of the derived key on the heap; the KDF output is unchanged and existing databases open exactly as before. This is best-effort by construction — copies held by the Security framework, CryptoKit, and the text field cannot be reached — and only narrows the window for an attacker who can already read the process's memory.

## v1.14.0 (2026-08-17)

### New Features

- KeeForge now speaks Chinese: full Simplified Chinese (简体中文) and Traditional Chinese (繁體中文) localizations across the app and the AutoFill extension, plus translated README and contributor docs.
- Change a database's master password: Database Details now has a "Change Master Key" screen for setting a new password and adding, replacing, or removing a key file — no need to export the database to a computer and use another KeePass app (#59). A backup under the old key is kept, and Face ID/Touch ID unlock keeps working without being set up again. Available on writable KDBX 4 databases once any pending edits are saved.
- Set up verification codes in KeeForge, instead of only showing ones added elsewhere (#65). While editing an entry, scan the service's QR code, paste an `otpauth://` setup link, or type the setup key by hand; the same section shows the period, digits, and algorithm, and can remove the code again. KeeForge now also appears under "Set Up Codes In" in iOS Settings, so a code you set up anywhere on the device can be attached to an existing entry or saved as a new one in a group you pick. Codes are written the way other KeePass apps read them, so they travel with the database. Counter-based (HOTP) and Steam codes are not supported.

### Fixes

- The Change Master Key screen no longer shows both a back chevron and a Cancel button; Cancel is the single way out, so an accidental edge swipe can't dismiss the form mid-change.
- The unlock screen's Face ID / Touch ID button now moves focus to the password field when the biometric prompt cannot be shown, instead of appearing to do nothing.
- Lifecycle biometric auto-unlock is also disabled for iPad-compatible builds on visionOS (where the runtime exposes the check), and the Auto-Unlock setting is hidden on platforms where it has no effect.
- Small-screen layout pass (iPhone SE / mini): the password generator's "Use Password" and Regenerate actions are now always visible — Use Password moved into the sheet's toolbar and Regenerate sits next to the suggested password — instead of below the fold of a 4.7" screen.
- The Lock button in an unlocked vault is now a padlock icon on iPhone, so it no longer runs into the back button's label and reads as one phrase ("Social Lock").
- Fixed a repeatable crash on iOS 27.0 beta during AutoFill suggestion refresh: the system credential-identity store can return objects that don't conform to `ASCredentialIdentity`, which trapped Swift's array bridging while KeeForge enumerated the store. Non-conforming objects are now skipped.
- iOS/iPadOS running on Mac no longer starts a lifecycle-only biometric unlock prompt while KeeForge may still be behind another window; the existing biometric action remains available, and automatic unlock is unchanged on iPhone and iPad (#84).

### Changes

- The Recycle Bin now always sits at the top of the group list — in both the iPhone list and the iPad/Mac sidebar — instead of moving around with the chosen sort order and direction.

## v1.13.1 (2026-08-15)

### New Features

- Export a copy of any database to Files: long-press a database and choose "Export Copy…" (also in Database Details). It saves the database exactly as KeeForge currently has it — the locally cached copy for cloud databases — under a timestamped name, so it can never silently replace your original file. Use it to merge changes into your main database with another KeePass app when a cloud upload is stuck.
- Reach the on-device backups: Database Details now lists the last five timestamped backups KeeForge made before saving or replacing a database on this device, and each can be exported to Files. This makes the backup taken by "Discard pending upload" (and by a cloud sync that replaces a locally changed copy) recoverable instead of invisible.

### Fixes

- "Push pending changes" on a cloud database whose queued AutoFill change conflicts with the copy in the cloud no longer does nothing visible (#83). It now explains the conflict and offers to export a copy of the database or discard the pending upload.

## v1.13.0 (2026-08-12)

### New Features

- Copy databases straight from a computer: KeeForge's Documents folder now appears in Finder (and iTunes/Windows File Sharing), and any `.kdbx` file dropped there is added to the database list automatically (#63). Replacing a file with a newer copy of the same name keeps the existing entry and its settings; deleting a file marks its entry so it can be removed with one tap — or restored by dropping the file back in.
- Choose an entry's icon: tap the icon on an entry to pick from the standard KeePass icon set or the custom icons already stored in the database. The choice is saved into the database itself, so it appears in other KeePass apps and on every synced device, and it can be undone from the entry's history.
- Download a website's icon: the icon chooser can fetch a site's favicon and store it in the database as a custom icon. The image is scaled down to a bounded size first, and the same icon used on several entries is stored only once.
- Create a new credential without leaving the signup page: the AutoFill picker now has a **+** button — and a "Create New Credential" button when it has nothing to show — that opens an entry form pre-filled with the site's name, address, and a generated password (#46). Saving stores the entry in the default AutoFill database and fills the form right away. iOS only, and only for writable databases.
- Closing a database with the Lock button is now animated instead of cutting away instantly: the open database fades back as the database list returns, and where locking lands on the unlock screen instead, that screen's padlock clicks shut as it arrives. Locking is not delayed to play it — automatic locks keep the instant cut.

### Fixes

- The Face ID / Touch ID prompt shown when revealing a password now appears in German, French, and Spanish; it was asking in English regardless of the app's language.
- The Custom Name field in Database Details now sits on one line next to its label, matching the other rows, instead of taking two lines.
- Website icons now load on networks that block QUIC traffic (UDP port 443), where every favicon download previously stalled for a minute and failed. Downloads no longer reuse the connection setup that insisted on QUIC, give up after a few seconds instead of sixty, and retry once over a plain TCP connection — the same route Safari takes on such networks. This affects both the opt-in list icons and "Download Website Icon" in the icon chooser.
- An edit made while a save was still uploading (for example to a cloud database on a slow connection) is no longer silently lost; the save now picks up the newer change and writes it too.
- The AutoFill picker no longer dead-ends on "No Credentials Found" for sites KeeForge cannot match: a new "Show All Credentials" action lists everything you can fill. The same action appears in the verification-code picker.
- AutoFill no longer dismisses with empty fields on passkey-capable sites: when a site supports passkeys, iOS asks KeeForge for a combined passkey-and-password list, and a vault with no matching passkey ended the request right after Face ID with no picker and nothing filled — even when matching password entries existed. The password list (or the empty-state picker with search and "Create New Credential") now appears instead.
- AutoFill no longer vanishes without filling anything when Face ID succeeds but the unlock finishes while the extension is still returning from the Face ID sheet. iOS silently discards a screen presented at that moment, which could leave a successfully unlocked request with no picker and no way to complete; the picker (and any post-unlock prompt) now waits for the extension to be back on screen and presents then.
- AutoFill now shows a clear error — naming both numbers and the way out — instead of silently doing nothing when a database's Argon2 memory setting is larger than the memory iOS gives the AutoFill extension (#57).
- Databases with high Argon2 iteration counts but modest memory now open: the fixed 1000-iteration ceiling is replaced with budgets based on actual cost, and oversized settings get a clear message instead of a generic parse error. The Argon2 version stored in the file is honored too, so Argon2 v1.0 databases unlock instead of reporting a wrong password (#74).

## v1.12.0 (2026-08-05)

### New Features

- Edit a group from its context menu — long-press on iPhone or iPad, or right-click on Mac — to rename it, give it tags, pick an icon, write notes, and hide or show it in Search & AutoFill, all in one form and saved together (#73). Tags on a group carry down to the entries inside it, so tagging a folder makes everything in it findable by that tag. The Recycle Bin and its contents stay uneditable, as does a read-only database; the existing "Change Icon" and "Hide from Search & AutoFill" shortcuts are still on the same menu. Note that giving a group its first tag upgrades the database file from KDBX 4.0 to 4.1 the next time it is saved, because group tags are a 4.1 feature: current KeePass, KeePassXC, KeePassium and Strongbox versions all read 4.1, but very old KeePass releases may not, and KeeForge never puts a database back to 4.0.
- Save new passkeys: choosing KeeForge when an app or website offers "Add Passkey" now creates a passkey entry in the default AutoFill database, stored in the KeePassXC-compatible format so other KeePass apps can sign in with it too. Previously that request showed a blank screen (#52).
- Search results and the tag browser now show which folder an entry lives in, as a small caption under the entry (#24).
- Groups hidden from AutoFill are now also hidden from in-app search, matching how KeePass treats the underlying "enable searching" flag (#24). Browsing and the tag browser still show the group and its entries, and the context-menu wording now says "Hide from Search & AutoFill".
- Entry details now show the tags an entry gets from the groups it sits in, next to its own tags and marked as coming from a group, so a tag-browser result is explainable from the entry itself (#72). Those inherited tags are not editable from the entry — they belong to the group, and are changed in the group editor above.
- French localization: the app, the AutoFill extension, and the README/contribution guide are now available in French.
- Spanish localization: the app, the AutoFill extension, and the README/contribution guide are now available in Spanish.

### Fixes

- Added the missing open-source acknowledgments for swift-psl and its bundled Public Suffix List data.
- Entry details now show inherited group tags as a single folder pill without a redundant caption, and custom-field separators use consistent insets.
- Automatic Face ID / Touch ID unlock no longer fails on the first try with "KeeForge couldn't finish the biometric unlock flow" (#60). The unlock ran while the app was still on its way to the foreground — where iOS refuses to show the biometric prompt at all — which spent the attempt on an error screen that a manual retry then cleared. It now waits for the app to be active, and a prompt that was never shown no longer counts as a failed unlock. Most visible on iPad, where the database stays on screen across an app switch.
- Choosing "Use Password" in the Face ID / Touch ID prompt now returns to the master password field instead of reporting an unexpected biometric error.
- OTP AutoFill identities now preserve each explicit web host, including meaningful subdomains, instead of collapsing entries to their registrable domain. Verification-code suggestions for an exact host now win over ones for a broader domain, so a code for `vt.example.com` fills straight away instead of asking which `example.com` entry was meant.
- The gear button inside an open database now opens the same settings screen as the database list's "Database Details". It had been missing the file format, size, encryption and key-derivation rows, the "Include in AutoFill" toggle, and the cloud account and sync status.
- The "Read-only" toggle in Database Details no longer offers to make a KDBX 3.1 database editable. KeeForge keeps that legacy format read-only, so turning the toggle off changed nothing; it is now disabled and says why.
- Edited entry titles and usernames now refresh immediately in entry lists, search results, and title sorting without reopening the database.
- Saving a OneDrive database could show a false "Save Conflict" alert (typically on the second save in a session), and OneDrive databases could re-download in full even though nothing changed remotely. OneDrive rewrites its revision tags on its own after an upload; saves now check the file's actual content before declaring a conflict, and quietly proceed when nothing really changed.
- Revealed passwords no longer show ambiguous hyphens that are not part of the stored password when a long value wraps onto another line.
- Protected custom fields are now masked in entry details and stored history versions. Revealing or copying one uses the same device-owner authentication gate as passwords.
- "Open iOS AutoFill Settings" was hidden exactly when it was needed — it only appeared once AutoFill was already on. If the one-tap prompt did not work, there was no way to reach the iOS setting from inside KeeForge. It is now always available.
- Tapping "Turn On AutoFill" and then declining the iOS prompt closed the whole Settings screen with the status still on "Off" and no word about what happened, which looks like the switch turning itself back off. KeeForge now keeps a note on the AutoFill screen explaining that the attempt did not turn it on, and pointing at the manual route. The screen also states that the per-database selections only take effect once KeeForge is enabled as a provider in iOS.
- "On" and "Off" in the AutoFill provider status were never translated.
- Invalid XML key files now show an error during database creation or unlock instead of continuing without that key-file component.
- Stored passwords now start concealed in the entry editor. Returning to unsaved work after an automatic or background lock also asks for device-owner authentication.
- AutoFill now uses its bundled public-suffix data when organizing website suggestions, improving handling for domains such as `com.pl` and hosted sites such as `github.io`.
- Unusual passkey data and extreme database timestamps are now handled gracefully instead of closing the app or AutoFill extension.

## v1.11.0 (2026-08-01)

### New Features

- Restore an entry's earlier version: open History, pick a version and restore it. The entry's current contents are kept as a new version so it can be undone — unless the database is set to keep no history, which the confirmation now says plainly.
- See an entry's earlier versions. KeePass keeps a copy of an entry each time it changes, and KeeForge has always preserved those copies — now you can open them: tap "History" on an entry to browse the stored versions and inspect one. Useful for checking what a password used to be.
- Added a tag browser: browse entries by tag (including tags inherited from groups), search by tag, and tag suggestions while editing.
- AutoFill now separates exact credentials from possible sibling-subdomain matches. Possible matches are never filled automatically; users can use one as-is or confirm adding the original request URL before saving it to the entry.
- Change a group's icon: long-press a group and choose "Change Icon" to pick from the standard KeePass icon set. If the group used a custom icon from the database, picking a standard one replaces it — a custom icon takes precedence over the standard one, so it has to go for the new choice to show. The Recycle Bin keeps its trash-can icon, and nothing is editable in a read-only database.
- Copy an entry's verification code to the clipboard when AutoFill fills its password, for sites whose one-time code field iOS does not recognize. Off by default; turn on "Copy Verification Code on AutoFill" under Settings › AutoFill. The copy clears itself after the Clipboard Clear Timeout and never leaves the device. While the setting is on, filling a suggestion for an entry that has a verification code asks you to confirm in KeeForge rather than filling silently, because AutoFill can only write the clipboard while its panel is on screen.

### Fixes

- Editing an entry in a database created by KeePass or KeePassXC could silently throw away its most recent stored versions. Once an entry reached the version limit, every save kept the oldest copies and discarded the newest — so the version from last week was lost while one from months ago survived. The two apps store the version list in opposite orders, and KeeForge assumed its own. It now decides what to keep by date. Databases created in KeeForge were never affected, and the order versions are stored in is left untouched, so files stay byte-friendly to other KeePass clients.
- The "Delete Entry" confirmation in the entry editor (and the "Remove Database" / "Discard pending upload" confirmations in the database list) could appear as a floating popover in the middle of the screen on modern iOS. These dialogs are now anchored to the control or row that triggered them.
- Permanently deleting an entry from the entry editor ("Delete Entry" → "Delete Permanently") left the app stuck on the editor screen until force-quit: deleting the entry tore down the navigation destination that had presented the editor, so nothing could pop it. The deletion itself was saved correctly. The editor now dismisses and returns to the group list, including when the entry was already in the recycle bin. ("Move to Recycle Bin" was unaffected.)
- On iPad, that same permanent delete also abruptly reset the whole workspace: the sidebar snapped back to the vault root mid-save and the editor vanished without animation. The detail screen's close was popping the sidebar's navigation stack (its own column had nothing to pop), and the editor was torn down before the save finished. Permanent delete now unwinds exactly like "Move to Recycle Bin": the editor pops after the save completes and the sidebar stays on the open group.
- KeeForge now preserves unknown KDBX4 inner-header fields when saving, protecting data written by future KeePass format extensions.
- AutoFill credential identity-store mutations are serialized within each process, and refreshes tolerate macOS system identity objects that omit the `recordIdentifier` Objective-C accessor instead of terminating the app after unlock.
- An unlock that finishes after cancellation can no longer repopulate or present UI for the old AutoFill request.
- Saving a cloud database from AutoFill wrote the shared cached copy twice; the redundant second write briefly widened the window in which a concurrent reader could see cache bytes that mismatch the pending-upload marker.
- A cloud download interrupted by the app terminating at exactly the wrong moment could leave a stray temporary file in the shared database cache forever. Cloud syncs now sweep out staging leftovers that have been parked for over an hour.
- Replaced the Apple-logo glyph used for standard icon 64 with a generic computer. Apple's SF Symbols license excludes the symbols depicting its own trademarks and logos, so it was not ours to ship — and the new group icon picker offers that index as a choice rather than only rendering it. Groups and entries already using icon 64 will show the new glyph on first open; the stored `IconID` is unchanged, so other KeePass clients are unaffected.
- Fixed a cloud save on a database with no recorded revision (databases added before revision tracking, or opened from the offline cache) being able to overwrite newer changes made on another device. Such saves now verify against the remote copy first and raise the usual conflict prompt.
- Two conflict copies created within the same minute produced the same filename, and the second replaced the first. Names now include seconds, and a cloud conflict copy can never overwrite an existing file.
- Pressing ⌘S repeatedly on macOS while a save was still running started a second save and could raise a spurious "changed in the cloud" prompt.
- Returning to KeeForge while a save or queued AutoFill upload was completing could roll back the recorded cloud revision, causing a false conflict on the next save.
- Refreshing the cached cloud copy now replaces it atomically, so the cached database cannot be lost if the app is interrupted mid-refresh.
- Fixed a rare data-loss bug where a credential saved through AutoFill could overwrite a save made in the app moments earlier on the same cloud database; such cases now surface as a resolvable conflict instead.
- AutoFill saves to cloud databases are now crash-safe end to end: the upload record is written before the database bytes, and every sync path that replaces the cached copy first preserves a timestamped backup of unsynced changes.
- Added a "Discard pending upload" action (with confirmation and automatic backup) to resolve stuck cloud upload conflicts from the database list.
- A cloud change saved from AutoFill while the app is syncing is no longer left permanently flagged as conflicted once its content has actually reached the cloud.
- Dropbox: fixed a crash that could occur when Dropbox was contacted from two places at once (e.g. opening a database while a pending AutoFill upload drained).
- Dropbox: disconnecting an account now always removes its saved sign-in token from the device, even when Dropbox had not been contacted since app launch.
- Dropbox: opening a database with no network now shows the offline notice and uses the cached copy instead of an internal error message.
- Dropbox: operations retry automatically when Dropbox is busy, and out-of-space, permission, and rejected-filename problems are reported in plain language instead of raw error text. Saves also no longer rebuild the connection and re-authorize before every request.
- OneDrive: a single rate-limit or server hiccup no longer fails a whole save, download, or file listing — transient failures retry with backoff, and an interrupted large upload resumes where the server left off instead of starting over.
- OneDrive: errors now explain themselves accurately — a permission problem, a full drive, or a busy service no longer all read as "reconnect this account", and a TLS failure is no longer reported as "no network connection".
- OneDrive: concurrent operations no longer race on token refresh, and a second sign-in can no longer interrupt one already in progress.
- Build/CI: App Store archives now fail the build when `ONEDRIVE_CLIENT_ID` is missing or still a placeholder, instead of shipping a dead OneDrive sign-in. The check was never wired up when OneDrive support was added; `ONEDRIVE_CLIENT_ID` remains optional for local development and simulator CI runs.
- Build/CI: the Dropbox CI placeholder key no longer produces an illegal `db-CI_PLACEHOLDER_DROPBOX_APP_KEY` URL scheme (App Store Connect ITMS-90158). The placeholder is now RFC1738-safe, archives fail the build when the real `DROPBOX_APP_KEY` is missing instead of shipping a placeholder, and a unit test validates every declared URL scheme.

### Changes

- Reworked the release process around a `release/{major}.{minor}` branch and the public TestFlight channel. Candidate builds are archived from `rc/{version}-b{repoBuild}` tags, soaked with external testers, and the exact soaked build is the one submitted to the App Store — `v{version}` now records what shipped instead of triggering a fresh archive. Adds per-build build numbers, measured-and-reported soak signals (48h for a minor release, 24h for a patch), release-branch backports as real merges into `main`, `release/**` PR gating and branch rules, and `ITSAppUsesNonExemptEncryption` in `Info.plist` so ASC can resolve the build declaration from metadata; separate legal questions still require verification.

## v1.10.4 (2026-07-25)

### New Features

- Choose which databases appear in AutoFill, get suggestions from all of them at once, and clear AutoFill suggestions in Settings.
- Hide individual groups from AutoFill. Long-press a group and pick "Hide from AutoFill": its entries stop appearing in QuickType suggestions and in the AutoFill panel's search, while staying fully visible when browsing the database in the app. Subgroups follow their parent unless you turn one back on explicitly. The setting is stored in the standard KDBX `<EnableSearching>` group field, so it is shared with KeePass and KeePassXC instead of living in app-only state. Because the field is shared, a database where you had already set "exclude from search" on a group in KeePass will now have those entries hidden from AutoFill on first open — use "Show in AutoFill" on the group to get them back. Thanks to [@miquno](https://github.com/miquno) for the contribution.
- Switch between databases inside the AutoFill panel.

### Fixes

- Fix OneDrive databases stored in a folder or file whose name contains a space, `#`, `&`, or an accented character failing to open, download, or save. The path was being escaped twice on the way to OneDrive, so the app asked for a file that did not exist.
- Fix "Couldn't Save Database: the request is malformed or incorrect" on OneDrive saves that then succeeded when you tapped Retry Save. Ordinary saves now upload in a single request instead of going through OneDrive's large-file handshake, and when that handshake is still needed it retries briefly before giving up.
- Fix copied values disappearing from the clipboard before you could paste them. Copying a password and switching to another app locked the database on background and scrubbed the copy on the way out, so the paste arrived empty and the copy button looked broken. Backgrounding the app now leaves the copy alone; it still clears itself after the Clipboard Clear Timeout and never leaves the device. Locking the database yourself, and the auto-lock timeout firing while the app is open, both still clear the clipboard immediately. Thanks to [@miquno](https://github.com/miquno) for the contribution.
- Fix the AutoFill provider remaining on an empty view when an interactive request arrives after its presentation lifecycle callback. Thanks to [@ftorga](https://github.com/ftorga) for the contribution.

### Security

- App Transport Security now stays enforced for the app's own fixed hosts — favicons (DuckDuckGo), feedback, and the Dropbox/Microsoft cloud endpoints — via per-domain exceptions. The global arbitrary-loads allowance remains only for user-entered WebDAV servers, many of which still require legacy TLS ciphers that ATS otherwise rejects. Thanks to [@miquno](https://github.com/miquno) for the contribution.
- Saving a database now regenerates the file header's random material — master seed, encryption IV, inner stream key, and KDF salt — on every save, matching KeePass 2.x and KeePassXC. KDF cost settings (Argon2 iterations/memory/parallelism, AES-KDF rounds) are preserved, and saved files remain fully compatible with other KeePass clients. Thanks to [Kinglike1337](https://github.com/Kinglike1337) for the contribution.

### Changes

- Add an RFC 8439 known-answer vector for the inner-stream ChaCha20 cipher to the crypto test suite. Thanks to [@miquno](https://github.com/miquno) for the contribution.

## v1.10.3 (2026-07-18)

### New Features

- Database Details now shows file metadata read from the database's plaintext header without unlocking it: KDBX format version, file size, last-modified date, encryption algorithm, key-derivation settings (Argon2/AES-KDF parameters), and compression. Cloud databases report the locally cached copy.

### Security

- AutoFill no longer fills a credential without user selection unless the stored URL's host exactly matches or is a subdomain of the requested site; URL- and title-substring matches (e.g. `mybank.com` for a `bank.com` request) now only appear in the interactive picker, and the no-interaction fallback with several candidates defers to the picker instead of filling the first match.
- Passkey private keys are now re-encrypted in memory with the per-session key like passwords and TOTP secrets, and decrypted only at the moment of signing; locking the vault makes them unreadable instead of leaving the key as a plain string in memory.

### Fixes

- Raise the minimum supported iOS version to 18.0. On iOS 17 the app could wedge into an unresponsive state when opening the entry editor from an entry's detail screen: a SwiftUI `NavigationStack` bug on iOS 17 mishandled the nested navigation destination used to push the editor, spinning the main run loop so the editor never appeared. The issue is resolved on iOS 18 and later, so iOS 17 is no longer supported rather than shipping a build where entries cannot be edited. (macOS behavior, which presents the editor as a sheet, was unaffected.)
- Fix a crash when unlocking a database on a WebDAV server whose base URL path contains characters that need percent-encoding, such as mailbox.org's "Meine Dateien" folder: building the file URL mixed the decoded base path into a percent-encoded path and hit a Foundation fatal error on every unlock attempt. Local copies of the same database were unaffected.
- Fix a crash when opening a database containing an `otpauth://` entry with duplicate query parameter names (e.g. `secret` appearing twice, in any letter case); the first occurrence now wins, matching the KeeOTP parser.
- Fix a potential crash rendering TOTP codes for entries with a zero or negative period or an oversized digit count in their OTP settings; out-of-range values now fall back to the standard 30-second/6-digit defaults.
- Search is now diacritic-insensitive in both directions: searching "Café" finds entries stored as "cafe" and vice versa, matching how the search index was already folded.
- Show the correct icon for entries and groups: all 69 KeePass standard icons are now mapped to symbols (previously only 4 were, so most entries fell back to a generic key), and custom icons embedded in the database (`Meta/CustomIcons`) are now displayed for entries and groups. Custom icon XML continues to round-trip untouched on save.
- A search box containing only whitespace now shows the neutral search placeholder instead of a "No entries matched" message quoting the blank query.
- Locking a database on iOS now immediately clears a password copied via KeeForge from the clipboard (changeCount-guarded, so content copied elsewhere afterward is never touched) instead of leaving it until the clipboard timeout expires.
- Decrypted attachment-preview temp files left behind by a crash or force-quit are now purged at the next app launch instead of lingering until the next lock.
- Coordinated file reads and writes now surface a recoverable error instead of crashing if an unresponsive file provider returns without running the file accessor.
- Fix WebDAV connections to servers whose TLS configuration lacks App Transport Security's required forward-secrecy cipher suites (e.g. webdav.directbox.com, which offers only ECDHE CBC-SHA2 and plain-RSA/DHE AES-GCM ciphers): the app now allows the system to negotiate non-forward-secrecy TLS with user-specified servers, while WebDAV addresses remain HTTPS-only in code unless the user explicitly opts into HTTP. Also split the misleading "certificate is invalid" message so a TLS handshake failure now points at the server's outdated TLS settings, with separate messages for genuine certificate problems and unsupported client-certificate servers.
- Fix a cloud-sync data-loss risk where a credential saved through AutoFill (while another device had newer changes) could be silently lost. The queued upload now verifies its bytes against the saved snapshot before pushing, the shared cache is backed up before a sync-down overwrites it, and the drainer no longer force-pushes over a genuine cross-device conflict.
- Fix overlapping cloud upload drains (app foreground plus the AutoFill "enqueued" notification firing together) that could create duplicate cloud revisions or resurrect an already-completed upload; drains are now coalesced and serialized, and a dropped queue marker can no longer be recreated by a losing drain.
- Fix concurrent writes to the database list (a background cloud upload racing a rename/read-only/quick-launch edit) that could revert one change or manufacture a spurious "changed outside KeeForge" conflict; all list writes are now serialized. Cloud saves also write their local backup before uploading, and the staged conflict-download file now gets full data protection on iOS.
- Remove the UI-test cloud provider doubles from release builds. They previously shipped gated only by a launch argument, which on macOS let a local process substitute a fake sync provider against the real app; they are now compiled out of release entirely.
- Revealed passwords are no longer system-selectable, so copying always goes through KeeForge's expiring, local-only clipboard path instead of a system copy that bypassed auto-clear, Universal Clipboard exclusion, and clear-on-lock.
- Recognize passkeys created by Strongbox and older KeePassXC builds that use the legacy `KPEX_PASSKEY_GENERATED_USER_ID` / `KPXC_PASSKEY_USERNAME` field names, so those entries register for AutoFill and sign-in instead of appearing to have no passkey.
- Fix databases that lack a RecycleBinUUID element accumulating duplicated Meta XML (Generator, DatabaseName, CustomData, …) on every save, which compounded across edits and could confuse other KeePass clients.
- Fix the password generator letting every character-set toggle be switched off and then displaying a lowercase password while all toggles read "off"; the sheet now keeps at least one set enabled so the shown toggles match the generated password.
- Fix the Tip Jar: the StoreKit transaction listener now starts at launch so out-of-app completions (Ask to Buy, deferred payments) finish correctly, pending and failed purchases now surface feedback instead of nothing, and a transient product-load failure no longer wipes an already-loaded tip list.
- Fix WebDAV browsing of folders whose names contain a literal `%XX` sequence (previously shown as phantom self-nested folders), cap the response size accepted from a WebDAV server to prevent a memory-exhaustion denial of service, and accept pasted server addresses containing spaces or non-ASCII characters instead of rejecting them as malformed.
- Fix the cloud file browser flashing a spurious "cancelled" error and, with a slow server, showing stale results while typing in search.
- Make the Xcode Cloud CI test run reliable: the localization catalog tests now read the four raw `.xcstrings` catalogs from the test bundle (copied in verbatim by a build phase) instead of the source checkout, which is absent on Cloud's separate test machines; and several UI tests were hardened against Cloud's slower, four-way-parallel simulators (a shared longer element timeout, an unlock helper that retries a flaky first attempt, the attachment-row count asserted before the QuickLook preview interaction, and — under UI testing only — skipping the device-owner Face ID/passcode prompt on password reveal/copy so XCUITest isn't blocked by a system sheet it cannot dismiss on CI simulators that have a passcode enrolled). Test-only change gated behind the `-ui-testing` launch argument; production behavior is unaffected.
- Fix several test failures that only appear on the iPhone 15 Pro (iOS 17.5) and iPhone SE Xcode Cloud destinations: the one-time-code credential-identity unit tests now `XCTSkip` below iOS 18 (the `ASOneTimeCodeCredentialIdentity` API is iOS 18+) instead of failing; the shared text-entry helper scrolls a field clear of the software keyboard before typing so compact-device forms (iPhone SE) no longer drop keyboard focus; the password-generator test reveals the Regenerate/Use buttons that sit below the fold on small screens; and the database reorder-handle test matches the system reorder control's `Reorder` label prefix, which omits the row name on iOS 17.5. Test-only changes; production behavior is unaffected.

## v1.10.2 (2026-07-17)

### New Features

- Send Feedback now supports optional follow-up: enable "Allow Follow-Up" and enter an email so we can reply about that specific report. Nothing is sent unless you opt in.
- Send Feedback now supports attaching a single photo. Photos are downscaled and re-encoded as JPEG on-device (metadata such as location is stripped) and capped at 5 MB.
- Add a user-friendly What's New sheet that appears once per feature-bearing version on both iOS and macOS, with platform-specific feature filtering and release copy curated from the changelog's New Features section.
- Add full German localization (iOS app, macOS app, and AutoFill extension): 648 strings across UI, error messages, alerts, and Info.plist usage descriptions, plus a localization test suite that gates translation completeness, format-specifier parity, and app/extension consistency.
- Show TOTP codes for entries created by the KeeOTP/KeeOtp2 plugins (`key=...` values in the otp/OTP/Otp fields, with Base32, Base64, Hex, and UTF8 secret encodings, and KeeOtp2's defaults for omitted parameters), preserving the original field spelling and query verbatim when editing and saving.

### Fixes

- Fix AutoFill showing a blank sheet when picking KeeForge on a one-time-code field (#20): the extension never handled the interactive verification-code list request, so choosing AutoFill → Passwords on a TOTP form did nothing. It now unlocks the vault and fills the code directly when a single entry matches the site, or shows the TOTP entry picker otherwise; a stale QuickType code suggestion also falls back to the picker instead of failing.
- Fix local databases silently opening a stale copy after the file was deleted or replaced in the Files app (#13): iOS bookmarks follow the old file into Recently Deleted, so KeeForge now detects a trashed database file, refuses to open or save to it, and explains how to restore or re-add the current file.
- Fix local HTTP WebDAV vaults getting stuck on the initial metadata check before KeeForge could download and cache them.

### Security

- Password reveal and copy now always require device-owner authentication, even when biometrics are unavailable (hardening back-ported from the macOS work).

## v1.10.1 (2026-07-12)

### New Features
- Allow trusted local WebDAV servers to use unencrypted HTTP through an explicit Advanced connection toggle, while keeping HTTPS required by default and warning that credentials and database traffic will not be encrypted.
- Open Twofish-encrypted KDBX 4 databases and legacy KDBX 3.1 databases, preserving Twofish when saving editable vaults.
- Show a dismissible tip on the database list when KeeForge isn't enabled as an iOS AutoFill provider, with one-tap enablement on iOS 18 (deep link into iOS Settings on iOS 17), plus a matching provider status row and enable/open-settings button in Settings → AutoFill.

### Fixes
- Fixed the app freezing at launch or while opening a database when an offline SMB or other file-provider location does not respond.
- Refresh a revealed entry password immediately after the password is edited.
- Show red warning indicators in lists and a dedicated warning section in entry details when an enabled KeePass expiry time has passed, and show the enabled expiration timestamp in entry details.
- Exclude expired credentials from proactive and automatic AutoFill while keeping them available for explicit selection in the interactive picker.

## v1.10.0 (2026-07-05)

### New Features
- Sync databases over WebDAV (Nextcloud, Synology, and other WebDAV servers). Add a WebDAV server from Add Database or New Database by entering an https server address, username, and password (Nextcloud app passwords recommended), then browse and open or create databases in it.
- Show a read-only "Attachments" section on the entry detail screen, with QuickLook preview and share for each attachment; dangling references are shown disabled and marked unavailable. Preview/share uses short-lived, file-protected temp files that are cleaned up on dismiss and on database lock.
- Add a "Buy Me a Coffee" link to the Tip Jar section in Settings for supporting development outside the App Store.

### Changes
- Replace the Dropbox and OneDrive PNG icons with custom SF Symbol assets and render all cloud provider icons (including WebDAV) through one symbol pipeline, so their size, tint, and dark/light appearance match built-in icons in menus, labels, and rows across iPhone, iPad, and Mac.
- Parse `<Entry>/<Binary>` attachment references structurally into `KPEntry.attachments`, resolvable against the KDBX4 inner-header binary pool via the new read-only `BinaryPool` (name and pool ref preserved verbatim, including on history entries and dangling refs). The writer continues to re-emit the binary pool verbatim; no attachment editing yet.
- Add attachment test coverage: a deterministic `attachments.kdbx` KDBX4 fixture (non-ASCII filename plus an identical-bytes dedup pair), compatibility-matrix scenarios asserting attachment names and resolved pool SHA-256s survive edit round-trips, external `keepassxc-cli attachment-export` SHA-256 verification in the compatibility gate, and an `EntryAttachmentsSmokeUITests` UI smoke test for the attachments list and QuickLook preview.

## v1.9.4 (2026-07-02)

### Fixes
- Preserve the KDBX 4 minor version when saving existing databases instead of rewriting all KDBX 4 files as 4.0.
- Preserve unknown KDBX outer header fields when saving existing databases.

### Changes
- Add KDBX 4.1 fixture coverage for public custom-data outer header preservation.
- Cover recycle-bin permanent deletes in the KDBX compatibility matrix instead of live-object hard-delete scenarios that the app does not expose.

## v1.9.3 (2026-06-28)

### New Features
- Add a reveal toggle to the unlock master-password field.
- Add a Display setting for choosing System Default, Light, or Dark app appearance.
- Add group deletion from open databases, including recycle-bin moves and permanent deletion from inside the recycle bin.
- Show a thank-you tip jar state for returning supporters and move repeat tips into a compact menu.

### Fixes
- Improve database unlock failure reports with visible safe diagnostics.
- Move entries to the recycle bin from the long-press context menu instead of permanently deleting them.
- Write KDBX ChaCha20 databases with the raw ChaCha20 stream cipher expected by KeePass-compatible apps.

### Tests
- Add a KDBX compatibility matrix and external KeePassXC opener gate for database edit/save safety.

## v1.9.2 (2026-05-12)

### Fixes
- Fixed a bug where the OneDrive account could not be connected

## v1.9.1 (2026-05-10)

### New Features
- Add OneDrive support for signing in, browsing KDBX files, opening databases, and saving cloud-backed edits.

### Changes
- Add a Dropbox sign-in note explaining that the low-user-count OAuth warning is expected for an indie app.
- Remove the retired Dropbox write-scope upgrade reminder and always-on passkey feature flag.
- Replace the full-width cloud sync warning banner in unlocked databases with a compact toolbar warning icon that opens the detailed status message.

## v1.9.0 (2026-04-27)

### New Features
- Added support for creating new local KDBX 4.x databases from KeeForge.
- Added support for creating new KDBX 4.x databases directly in Dropbox folders.
- Show estimated password strength and entropy bits below visible password displays and the entry password editor.

### Changes
- Use shared monospaced password styling across entry detail, password generation, editing, unlock, and AutoFill credential creation screens.

### Fixes
- Remove the root lock/unlock transition animation and refresh empty groups immediately after creating their first entry.

## v1.8.3 (2026-04-24)

### New Features
- Add group creation from the unlocked database add menu, including duplicate-name validation.
- Split app settings into separate Security, AutoFill, Display, and About pages while keeping Tip Jar prominent on the main settings screen, and add a privacy toggle to hide last-opened usage stats from the locked database list

### Security
- Reduce in-app feedback uploads to the typed message plus visible error details, removing dedicated contact fields and automatic app/device metadata collection

### Changes
- Move Send Feedback to the main Settings page, place About at the bottom, and tighten database/app settings helper copy

### Fixes
- Keep password/key-file unlock failures visible during lockout backoff and restore the unlock error accessibility hooks used by UI tests
- Stabilize entry-creation UI coverage by validating new entries after a lock/reopen cycle and hardening list scrolling against stale simulator snapshots
- Let entry notes use native text selection handles so part of a note can be copied without copying the whole field.

## v1.8.2 (2026-04-20)

### New Features
- Add adaptive iPad layout support with a persistent sidebar, regular-width vault workspace, and a non-modal iPhone vault flow
- Add an in-app feedback form that can be opened from Settings and database-open failure screens without requiring GitHub or email

### Fixes
- Improve database-open failure handling by separating expected password/key-file errors from unexpected file, format, cloud, and biometric failures
- Add copyable sanitized error details and safer feedback payloads for database-open issues without including vault contents, passwords, key files, or raw database files
- Restore database list row sizing to match v1.8.1, including the selected-row highlight footprint on both iPhone and iPad layouts
- Respect the configured auto-lock timeout across app switching by making immediate background locking optional and applying elapsed timeout checks when returning from the background

## v1.8.1 (2026-04-16)

### New Features
- Add KDBX 3.1 read/open compatibility for password-only databases, including legacy AES-KDF headers, hashed block streams, and Salsa20 protected fields

### Fixes
- Toggling read-only in Database Settings now updates the current view immediately
- Fix unlocked vault displaying a wrapper "Root" group instead of showing database contents directly
- Fix read-only ribbon and unsaved-changes banner accessibility identifiers for UI test visibility
- Fix settings navigation from the unlocked database view (gear button → Database Settings → App Settings)
- Prevent adding the same local database file twice; opening an already-added file via Files/AirDrop now reliably opens the existing entry

### Changes
- Replace the yellow read-only banner with a lock icon in the navigation toolbar so the indicator stays visible across groups and entry details
- Unify Quick Launch and Read Only badge styling in the database list
- Use a check mark toggle for Quick Launch in the database context menu to match the Read-only toggle

## v1.8.0 (2026-04-12)

### New Features
- **Entry editing** — create, edit, and delete entries directly in the app with built-in password generation, autosave, save-conflict resolution, and read-only mode
- **AutoFill credential creation** — save new credentials and generate strong passwords directly from the AutoFill extension, with offline-safe queueing for Dropbox-backed databases
- **Database settings** — tap the settings button in the unlocked view to manage nickname, read-only mode, key file, metadata, and cloud sync

### Editing Details
- Changes autosave immediately — no manual save button; a progress overlay shows while the database is being written
- Full entry history is preserved on every edit, so previous passwords and fields can be reviewed
- Passwords are visible by default in the editor with a toggle to hide them
- Deleting an entry already in the Recycle Bin permanently erases it
- No data loss: unknown XML elements and third-party KeePass fields are preserved when saving
- Automatic timestamped backups before each save, with detection of external changes to prevent overwrites
- Saving works correctly for databases stored in Files folders like Downloads
- Dropbox-backed databases can be saved back to Dropbox with conflict detection
- Field labels stay visible while typing, and password styling is consistent across the app

### Fixes
- New entries from AutoFill are placed under the correct root group instead of a hidden internal group
- Recycle Bin is created under the correct root group
- Group entry counts update immediately after edits
- Dropbox icon renders correctly in dark mode
- Provider-specific cloud sync status shown during unlock
- Fixed Xcode Cloud CI bootstrap for clean machines

### Changes
- Improved AutoFill new-credential screen with labeled fields and toolbar buttons
- Saved AutoFill credentials queue in the shared App Group cache and are cleared on reinstall
- Simplified entry editor by removing custom fields and one-time password sections
- Added SwiftyDropbox to the Acknowledgments screen

## v1.7.0 (2026-04-05)

### New Features
- Add read-only Dropbox cloud sync with OAuth account linking, native cloud browsing, shared cached copies for AutoFill, and cloud status indicators in the database list and settings

### Fixes
- Simplify database list rows by using source icons instead of separate Dropbox and biometric badges, and fix oversized whitespace in Dropbox cloud-sync details

### Changes
- Split developer-specific build identifiers into a gitignored local xcconfig and move generated git metadata into a separate build-time config file
- Bootstrap a simulator-only local build config in GitHub Actions so CI no longer requires developer-specific identifiers

## v1.6.0 (2026-04-03)

### New Features
- Add a multi-database home screen that replaces the single-file launch screen with a database list, per-database unlock flow, add/remove/reorder actions, quick launch, nicknames, and key file association management
- Add migration from the legacy single-database bookmark/cache/keychain model to persisted per-database references with UUID-keyed shared cache files and lazy biometric key migration
- Support opening .kdbx files from other apps (Files, Mail, AirDrop, etc.) with UTType support for KeePassium, Strongbox, MiniKeePass, and more
- Add open source acknowledgments screen in Settings showing Argon2Swift and Argon2 license texts

### Fixes
- Improve privacy shield: show only app icon and name over blur instead of misleading "KeeForge Locked" text, trigger on background only (not inactive) to avoid flashing during Face ID or Control Center, and fix BiometricService auth-in-progress flag
- Fixed false "File unavailable" warnings for cloud-backed databases, restored the Add Database picker flow, and replaced the old unlock flash on launch with a dedicated opening screen
- Fixed multi-database file picker selections being dropped after dismissal before the chosen database or key file could be processed
- Fixed newly added databases failing to unlock with "The file couldn’t be opened because it doesn’t exist" by capturing bookmarks while document access is active and falling back to the cached copy when needed

### Changes
- Restyle the database unlock flow as a native sheet with plain system background instead of a full-screen page with blue gradient
- Update AutoFill to keep one active source database at a time by tracking the last successfully unlocked database across the app and extension
- Clarified quick launch behavior versus global Face ID auto-unlock, improved database detail/settings copy, and split Quick AutoFill into its own settings section
- Move Tip Jar above About in Settings
- Extract SecurityScopedBookmarkManager for cleaner bookmark handling
- Remove .kdb support from file type declarations, keep only .kdbx

## v1.5.1 (2026-03-31)

### New Features
- Add TOTP one-time code AutoFill support (iOS 18+) — verification codes from TOTP entries now appear in the QuickType bar alongside passwords and passkeys

### Fixes
- Fixed AutoFill credential lookup falling back to slow matching every time by parsing stable UUIDs from KDBX entry XML instead of generating random UUIDs on each parse
- Fixed AutoFill key icon flow showing all entries instead of filtering to the current site; replaced non-scrollable alert picker with scrollable search view and pre-filled domain search
- Fixed "KDF parameter out of range" error when opening databases created with KeePassXC 2.7.12+ that use high Argon2 iterations or parallelism values

### Changes
- Consolidated UI tests: merged 6 post-unlock test classes into a single `UnlockedDatabaseUITests` class with one unlock flow, reducing simulator + Argon2 overhead

## v1.5.0 (2026-03-10)

### New Features
- **Passkey AutoFill** — passkeys stored in KDBX (KeePassXC format) now appear in the iOS QuickType bar and AutoFill sheet. Tap to authenticate with Face ID, just like passwords. Works with any website that supports WebAuthn/FIDO2 passkey sign-in.
- Fixed Tip Jar product loading

### Fixes
- Fixed "Choose Different File" button not opening file picker
- Fixed Face ID auto-triggering immediately after manual lock
- Fixed AutoFill for cloud-hosted databases (Google Drive, OneDrive, Dropbox) by caching the selected `.kdbx` in the App Group shared container
- Fixed QuickType AutoFill identities being left stale after refreshing the shared database cache while unlocked
- Hidden credential ID from passkey detail view (shows relying party + username only)
- Fixed Google Drive `.kdbx` files being grayed out in the database picker by keeping a generic item fallback for cloud providers
- Show database picker validation failures as alerts on the unlock screen
- Listen for `Transaction.updates` at launch to ensure StoreKit transactions are always finished

## v1.4.1 (2026-03-09)

Rejected

## v1.4.0 (2026-03-08)

### New Features
- **Key file support** — unlock databases with password + key file (composite key). Supports all KeePass key file formats: binary, hex, XML v1.0 (`.key`), XML v2.0 (`.keyx`), and arbitrary files
- **Tip Jar** — three tip tiers via StoreKit 2 consumable IAPs in the About section
- **Feedback button** — links to GitHub Issues from the About section
- **Entry timestamps** — created and modified dates shown in entry detail view
- **Sort direction** — ascending/descending toggle for all sort orders

### Security
- Exponential backoff after failed password attempts (2s→4s→8s→16s→30s cap)
- Screen recording detection — blurs vault content when `UIScreen.isCaptured` is true
- QuickType AutoFill now enabled by default for new users

### Fixes
- Fixed backoff error message — now shows "Too many failed attempts. Try again in Xs." immediately instead of raw crypto error
- Sort direction toggle added to list view toolbar (was only in Settings)
- Fixed "Choose Different File" button not opening file picker (two `.fileImporter` modifiers on same view)
- Fixed Face ID auto-triggering immediately after manual lock
- Fixed cloud drive files (Google Drive, OneDrive, Dropbox) grayed out in document picker
- Fixed key file picker not opening (consolidated to single file importer)
- Fixed favicon provider label (Google → DuckDuckGo)
- Tip Jar shows "not available" instead of infinite spinner when products aren't configured
- Fixed demo.kdbx TOTP entries (bare base32 → proper `otpauth://` URIs)
- App Store screenshot test: reveals colored password + scrolls to show TOTP

### Known Issues
- AutoFill extension cannot access databases opened from cloud drives (Google Drive, OneDrive, Dropbox). Use local files for AutoFill.

## v1.3.0 (2026-03-03)

### New Features
- **QuickType AutoFill** — credential suggestions appear in the keyboard bar in Safari. Tap to autofill with Face ID, no full AutoFill popup needed. Toggle in Settings → Quick AutoFill.

### Fixes
- Fixed QuickType domain extraction — www-stripping, subdomain collapsing, multi-part TLD support (e.g. `login.facebook.com` → `facebook.com`, `bbc.co.uk` handled correctly)
- Fixed AutoFill Face ID timing — biometric now deferred until view is presented, resolving "User interaction required" error on QuickType tap
- Increased tap targets for view/copy/open URL buttons in entry detail (44pt minimum per Apple HIG)

### Security
- Hardened KDBX parser: `DataReader` now throws on truncated data instead of silently truncating
- Bounded Argon2 KDF parameters (iterations, memory, parallelism) to prevent resource exhaustion from malicious files
- Validated variant-map value lengths before decoding
- Passwords and TOTP secrets stored as AES-GCM `EncryptedValue` in memory (lazy decrypt on demand)
- Switched favicon provider from Google to DuckDuckGo (privacy)
- Private/internal domains filtered from favicon fetching

### Changes
- Renamed from KeeVault to KeeForge (display name, all internal references, folders, scheme, module name)
- License changed to GPLv3

## v1.2.0 (2026-02-26)

### New Features
- Opt-in website favicon support with disk cache (DuckDuckGo, SHA256 cache keys, 7-day TTL)
- "Download Website Favicons" toggle in Settings (off by default) with "Clear Favicon Cache" action
- Auto Face ID unlock on app open (opt-in setting in Security)
- Auto Face ID unlock in AutoFill extension (shared via App Group)
- Auto-lock inactivity timer (resets on user interaction, configurable in Settings)
- List sorting by title, created date, or modified date (persisted)
- Multiple URLs per entry via KP2A_URL custom fields (display + AutoFill matching)
- Exclude Recycle Bin from search, AutoFill, and group navigation

### Security
- Clipboard now uses `.localOnly` — passwords no longer sync via Universal Clipboard
- Constant-time HMAC/hash comparison (timing side-channel mitigation)
- Decompression bomb protection (256MB limit)
- Favicon cache written with `NSFileProtectionComplete`
- AutoFill extension clears parsed entries from memory after use
- Removed "Never" from clipboard clear timeout options
- Production logging gated behind `#if DEBUG`
- Negative block size validation in KDBX parser

### Fixes
- Fixed duplicate lock button in root view
- Fixed AutoFill subtitle missing in iOS Settings
- Fixed Face ID unlock not appearing on device (improved keychain existence check)
- Fixed keychain account key to use filename instead of full path
- Fixed 3 failing UI tests (navigation helpers now prefer non-empty groups)

### UI
- Renamed "Show Website Icons" → "Download Website Favicons"
- Renamed "Clipboard Timeout" → "Clipboard Clear Timeout"
- Renamed "Sort Order" → "Default Sort Order"
- Lock button in group list toolbar
- Removed debug state label from unlock screen
- Removed GitHub Repository link from Settings

### Infrastructure
- GitHub Actions CI workflow (build + unit tests)
- Auto-lock unit tests + enriched test fixture (7 entries, nested groups, unicode, edge cases)

## v1.1.0 (2026-02-22)

- Fixed inner stream decryption — passwords now display correctly
- Fixed TOTP parsing from `otp://` custom property
- Replaced vendored argon2 C code with Argon2Swift SPM package
- Fixed search — no longer dismisses on typing, works on all pages
- Fixed duplicate entries from History elements leaking into results
- Face ID required to reveal/copy passwords
- No lock shield flash during biometric authentication
- Fixed launch screen placeholder icon
- Resolved Xcode warnings (concurrency, deprecations)

## v1.0.0 (2026-02-17)

- KDBX 4.x read & decrypt
- Group/entry browsing with navigation
- Search across all entries
- TOTP display & copy
- Face ID database unlock
- AutoFill credential provider extension
- Initial App Store release
