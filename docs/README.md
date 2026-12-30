# Docs

**Most of this folder is an archive of past design and review documents.** Each archived doc captures the design that guided an implementation or audit at the time it was written. Archived docs are not maintained afterward, and there is **no guarantee that they describe current code behavior** — features may have shipped differently, been reworked, or not been built at all. Always confirm against the current code (and the folder-local `AGENTS.md` or `README.md` next to the code) before relying on archived material.

Archived files and folders are prefixed with the date the doc was written. Do not update archived docs for new code changes unless explicitly asked.

## Living Documents — Required Maintenance

**[threat-model.md](threat-model.md) is a living document and must be kept up to date with major product or architecture changes.** Review it as part of every major change and update it in the same change whenever the architecture, data flows, protected assets, trust boundaries, security controls, assumptions, or limitations change. This includes changes to unlock factors, storage and sync, AutoFill capabilities, network integrations, plaintext disclosure, platform permissions, and release/update distribution. Keep its source references accurate, and keep `.oss-scanner/threat_model.md` (the summary Anthropic's OSS Scanner reads, built by `.oss-scanner/Dockerfile`) consistent with it. It remains maintained after features ship and is exempt from the archive rules below.

[browser-bridge-protocol.md](browser-bridge-protocol.md) is **living** too: the wire contract between the browser extension, its native-messaging host and the app: a shared contract plus a transport section per platform (macOS today), changed in the same commit as any side.

The threat model, the browser bridge protocol, the performance doc and the `i18n/` folder have no date prefix. The user-facing privacy policy lives at <https://keeforge.com/privacy> (source in the `keeforge.com` repo); code changes should not contradict it.

`i18n/` is **living**: it holds the translated `README.<locale>.md` and `CONTRIBUTING.<locale>.md` files for every shipped locale, plus `glossary.md`, the canonical term translations and per-locale style for the String Catalogs. Update the translated files whenever the root `README.md` or `CONTRIBUTING.md` changes, and keep their relative links pointing at repo-root paths through `../../`. Update the glossary when a recurring term or a locale convention changes.

`design-system/` is **living**: it records the shipping iOS design (tokens, design rules and KeeForge's own components) for new screens and the Mac redesign. `KeeForge/Views/Components/Theme.swift`, `KeeForge/Resources/Theme.xcassets` and the views are its source; update it in the same change when they move.

[performance.md](performance.md) is **living**: the open/save benchmark (`scripts/perf/`), its recorded baseline, the release performance gate, and how to profile unlock, save, and lock with the app's signposts and Xcode Organizer. Replace the baseline when a change moves it. [performance-budgets.json](performance-budgets.json) holds the gate's budgets and per-machine baselines.

[save-state-machine.md](save-state-machine.md) is **living**: the states, transitions and admission rules of cloud uploads and local file replacement, and the rules for proof, locks, keys and recovery around them. Update it with `SaveStateMachine.swift` and its tests.

## `specs/` — Feature Design Specs

Design docs written before or during a feature's implementation. Multi-slice features live in a dated folder with an `epic.md` overview plus numbered slice docs.

| Date | Spec | Topic |
|---|---|---|
| 2026-02-25 | `specs/2026-02-25-favicon.md` | Website icon fetching and caching |
| 2026-03-07 | `specs/2026-03-07-key-file.md` | Key-file formats and handling |
| 2026-03-07 | `specs/2026-03-07-passkey.md` | Passkey storage and signing |
| 2026-03-08 | `specs/2026-03-08-cloud-file-autofill.md` | AutoFill for cloud-hosted databases |
| 2026-03-29 | `specs/2026-03-29-multi-database.md` | Multi-database list |
| 2026-03-29 | `specs/2026-03-29-totp-autofill.md` | TOTP in AutoFill |
| 2026-04-03 | `specs/2026-04-03-cloud-sync.md` | Cloud-backed databases and sync |
| 2026-04-07 | `specs/2026-04-07-edit-support/` | Write path: XML round-trip, KDBX writer, drafts, local/cloud/AutoFill save (epic + slices 01–07) |
| 2026-04-15 | `specs/2026-04-15-kdbx-3-compatibility.md` | KDBX 3.x compatibility |
| 2026-04-24 | `specs/2026-04-24-database-creation.md` | Creating new local KDBX 4.x databases |
| 2026-07-12 | `specs/2026-07-12-macos-port/` | Native macOS app: target scaffolding, Mac UX, desktop OAuth, macOS AutoFill, distribution (epic + slices 01–07); describes the earlier SwiftUI Mac app, superseded by the AppKit rebuild (see `KeeForgeMac/AGENTS.md`) |
| 2026-07-12 | `specs/2026-07-12-twofish-support/` | Twofish cipher support and KDBX 3.1 read (epic + slices 01–03) |
| 2026-07-19 | `specs/2026-07-19-selectable-autofill-per-database/` | Per-database AutoFill selection, multi-database QuickType, clear-entries action (epic + slices 01–06; `deferred-tests.md` is the 2026-07-19 pick-up list for the tests written after the Linux implementation — all slice tests are done, and the remaining manual checks were largely automated by `AutoFillStoreUITests`, see `KeeForgeUITests/AGENTS.md`) |
| 2026-07-19 | `specs/2026-07-19-tag-integration/` | Tag browser, tag search, group-tag inheritance, editor tag suggestions (epic + slices 01–04) |
| 2026-07-20 | `specs/2026-07-20-autofill-store-validation-harness/` | Opt-in real-`ASCredentialIdentityStore` assertion harness: debug inspector screen, simulator provisioning, lifecycle UI tests (epic + slices 01–03) |
| 2026-07-26 | `specs/2026-07-26-kdbx-format-hardening/` | ChaCha20 implementation consolidation + unknown KDBX4 inner-header preservation (epic + slices 01–02; from the 2026-07-25 test-suite audit) |
| 2026-10-21 | `specs/2026-10-21-cloudkit-sync.md` | Proposed opt-in app-managed iCloud vault sync through a private CloudKit database (design only; not implemented) |
| 2026-11-08 | `specs/2026-11-08-iphone-duo-support.md` | iPhone Duo (foldable) support: layout-switch continuity on open/close, lifecycle and lock checks, AutoFill, test lanes |
| 2026-11-15 | `specs/2026-11-15-browser-extension.md` | Mac browser extension: native-messaging host, opt-in bridge socket, pairing, design decisions and alternatives, with the 2026-11-18 amendment for filling from the field (#299) |

## `audits/` — Security Audits

Point-in-time security reviews; findings may have been fixed (or new issues introduced) since.

| Date | Audit |
|---|---|
| 2026-02-26 | `audits/2026-02-26-security-audit-claude.md` |
| 2026-03-03 | `audits/2026-03-03-security-audit-codex.md` |
| 2026-07-25 | `audits/2026-07-25-test-suite-audit.md` — full test-suite audit (unit/UI/KDBX-compat/CI); records implemented fixes and deliberately-deferred recommendations |
| 2026-08-01 | `audits/2026-08-01-security-audit.md` — repository-wide threat model, static review methodology, six consolidated findings, and verified remediation; mirrored at <https://keeforge.com/security-audit/> (this file is the source of record) |

## `analysis/` — Product Analysis

| Date | Doc | Topic |
|---|---|---|
| 2026-04-18 | `analysis/2026-04-18-competitive-gap-analysis.md` | Comparison against Strongbox and KeePassium; product gaps as of that date |

## `checklists/` — Manual Test Checklists

| Date | Doc | Topic |
|---|---|---|
| 2026-07-04 | `checklists/2026-07-04-webdav-manual-e2e-checklist.md` | Manual WebDAV sync verification against real servers |
| 2026-08-17 | `checklists/2026-08-17-ios-27-readiness-checklist.md` | iOS 27 / Xcode 27 readiness audit and preparation checklist (against beta 5) |
| 2026-11-22 | `checklists/2026-11-22-yubikey-hardware-checklist.md` | The YubiKey checks no automated test can reach (NFC, USB, Input Monitoring, touch) |

## Adding A New Archive Doc

- Put it in the matching category folder and prefix the file (or the folder, for multi-file specs) with the date written: `YYYY-MM-DD-<kebab-case-name>`.
- Add a row to the table above.
- Remember the doc becomes archive material the moment the work ships; keep living guidance in the folder-local `README.md` files next to the code instead.
