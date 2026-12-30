# Unlock Views

**Scope:** unlocking one database: password and key-file entry, the biometric and hardware-key affordances, opening progress, and the failure and recovery pages. Folder-wide UI rules are in `../AGENTS.md`.

## Ownership

- Unlock outcome, lockout, failure classification (`DatabaseOpenFailure`), and relinking are owned by `DatabaseViewModel` (`../../ViewModels/AGENTS.md`). These views only gather the key parts and render what the failure allows.
- `UnlockView` and `DatabaseOpeningView` are the iPhone and iPad pages and compile only on iOS. The Mac pages are in `Mac/`; `MacDatabaseRootView` (`../../../KeeForgeMac/App/`) picks one from `MacDatabaseOpenPage`.
- On Mac the form's state belongs to the window's `MacUnlockFormModel`, owned by `DatabaseWindowController` for the window's life, so a page swap never drops a picked key file. The views keep no key material in `@State`.
- `UnlockKeyFileSelection` reads a picked key file off the main actor and rejects cancelled or replaced results; an associated-key load must not replace a manual selection. `UnlockView` cancels it on disappearance; on Mac the form model owns it.

## Invariants

### Key file name

- A locked page shows a key file's name only through `UnlockKeyFileSelection.displayName` and reports a failed read through `readFailureAlert`, so Hide Key File Name covers both; system read errors quote the name.

### macOS password field

- On macOS the password field is `MacUnlockPasswordField`, an AppKit field. A focused `NSSecureTextField` turns on secure event input, which bypasses every app-level key hook. Return and Escape are caught at the field editor's `doCommandBySelector`; do not move them back to SwiftUI. The inline Unlock button is never the window's default button.
- Initial focus on macOS belongs to `MacInitialFocus`. It re-applies only while the responder it displaced (the sidebar, after a row click) still holds focus, so a deliberate focus change is never undone. The only other focus move is the form's `focusRequest` (after a Touch ID fallback or cancel), applied once after the update.
- The field offers no completion and no content type. The shown variant's field editor refuses copy, cut, drag and Services, so the master password never reaches a pasteboard; paste stays.

### Pages

- The Mac page puts Touch ID first only while `biometricUnlockAvailability == .available`; when a saved key exists but Touch ID cannot be used it shows the field with a note. A wrong attempt empties the field.
- Opening pages only report progress; the Mac's Cancel (`cancelUnlockAttempt`, while `canCancelUnlockAttempt`) ends the attempt like a manual lock.
- Locked pages scroll only when the window is too short for them.

### Failure screen and pickers

- A failure the form can fix (`DatabaseOpenFailure.canRetryUnlock`) is a card by the field, whose Mac menu holds Locate Database File…, Copy Error Details and Send Feedback. Any other failure is the error page on iPhone and iPad and `MacDatabaseRecoveryView` on Mac. Shared actions keep the same identifiers everywhere, and the summary always carries `unlock.error.label`.
- The Mac recovery page offers Reconnect for a server sign-in failure (`MacServerReconnect`, then back to the form), and Remove from List through the coordinator's confirmation and unsaved-work refusal.
- On iPhone and iPad the error page's Try Again repeats quick unlock only while `canRetryQuickUnlock`, so an unreadable saved key sends the user to the password.
- On iOS the key-file picker and Locate Database File share one `.fileImporter` through `PickerPresentationState<FilePickerTarget>`; a second importer on the same view does not present reliably. On Mac both are `NSOpenPanel` sheets on the database window through `MacFilePanels`, and a sheet holds back an automatic Touch ID prompt.
- Locate Database File shows only while `canRelinkDatabaseFile`. That includes any non-timeout failure while `DatabaseReference.hasUnverifiedRelink`, because a wrong pick fails as a wrong password.

### Biometrics, hardware key

- The password form and explicit biometric unlock stay available while locked. The app shell owns opt-in automatic prompting; these views never start a lifecycle prompt, and the Mac Touch ID button is the form model's only way to prompt. Button text comes from `DatabaseViewModel.biometricLabel`.
- The iOS Hardware Key row and the Mac Hardware Key line appear only when the device offers a transport (always USB on the Mac) or the database already has one stored. Both pickers list `HardwareKeyConfiguration.pickerOptions` under the shared `unlock.hardware-key.picker` identifier, and the choice is remembered on the database. A YubiKey alone is a valid key, so Unlock is enabled with no password or key file. While a USB key is chosen, the Mac picker reads the plugged-in key's slot status (never before a key is chosen, since the read asks for Input Monitoring) and marks slots that are not set up or need a touch. On iOS, Cancel during a challenge cancels only the YubiKey request; on the Mac, the opening page's Cancel ends the attempt, which abandons the request on the key.

## Tests

- A key file picked on the iOS page and saved once it has unlocked the database: `DatabaseListViewModelTests`; the system picker itself is checked by hand.
- A key file picked on the Mac form and saved for the database through the real list, never over a later rekey or Set Key File: `MacWindowCoordinatorTests`. The form's lifetime with its window: `DatabaseWindowControllerTests`. `MacServerReconnectTests` runs Reconnect against the real WebDAV and FTP providers.
- Visual: `ViewRenderTests.testUnlockFailureCards` renders `UnlockFailureCard` in each shipped language; the Mac pages are audit captures `02`–`02e`.

## See also

- `../AGENTS.md`, `../../ViewModels/AGENTS.md`, `../../App/AGENTS.md` (auto-unlock)
- `../../../KeeForgeMac/SECURITY.md`
