# Components Views

**Scope:** small controls shared across feature folders: icons, password rows, the generator sheet, summary rows, tip cards, and the read-only indicator. Folder-wide UI rules are in `../AGENTS.md`.

## Invariants

- `PasswordDisplay.swift`, `PasswordInputRow.swift`, `StandardIconView.swift`, `Theme.swift`, `EntryIconView.swift`, and `StatusBadge.swift` also compile into both AutoFill extension targets (`project.yml`). Keep them free of app-only types and network access; `FaviconEntryIconView` adds the favicon download in the app only.
- `StandardIconView` is the single renderer for the KDBX standard icons, in the app and the extension. Custom database icons and favicons keep their own colors.
- A decodable custom image takes precedence over a group's standard icon in `GroupIconView` (iOS) and in the Mac sidebar's `MacIconImages`; keep the two in step.
- `PasswordInputRow(usesPasswordAutoFill: false)` is for a row that only looks like a password (a TOTP setup key). Leaving it on lets QuickType offer to replace the value with a generated password.
- `PasswordGeneratorSheet` is iOS only. From an editor (`onUse` set) it offers Use, not Copy; opened on its own it offers Copy (`password-generator.copy`, through `ClipboardService`) instead. The Mac generator is `Entry/Mac/MacPasswordGeneratorView`.
- `PasswordGeneratorSheet` refuses to turn off the last character set, matching `PasswordGenerator`, which would silently re-enable lowercase. `password-generator.password` sits on the plaintext leaf only, not on the row's controls.
- `FaviconLoadModel` clears the previous image when the domain changes and ignores stale or cancelled responses, so a reused row never shows another entry's icon.
- `SettingsSummaryRow` is a label only. The caller wraps it in the `NavigationLink` and owns the identifier. Its `needsAttention` dot (iOS) never stands alone: the summary says what needs attention.
- `tipBannerCard()` carries no identifier; a container identifier would replace the buttons' own.
- `EntryFieldRows.swift` and `TagCapsule.swift` are shared by the iOS detail, history viewer and editor. The Mac detail draws its own rows (`../Entry/Mac/`) but uses `FlowLayout` and `SelectableNotesText`, whose Mac line limit reports truncation for Show More.
- `ReadOnlyIndicator` appears in entry detail on iOS only. On macOS the unlocked window's native toolbar shows its own read-only item.

## See also

- `../AGENTS.md`, `../../../AutoFillExtension/AGENTS.md`
