# How we would like patches made

Follow `AGENTS.md` at the repository root and the `AGENTS.md` of each folder you change.

## Size and scope of a fix
- Fix the root cause with the smallest complete change. Do not add compatibility layers, fallbacks or migrations.
- `Packages/KDBXKit`, `Packages/KDBXXML`, `Packages/OneTimeCodes` and the KDBX model files under `KeeForge/Models/` are stable core: change them only for the bug itself, and add a focused test.
- If the fix changes a trust boundary, data flow, security control or documented limitation, update `docs/threat-model.md` in the same patch.

## Code style
- Swift 6 with strict concurrency. No force unwraps outside tests. Keep crypto, parsing and secret handling off the main thread.
- Comment only what the code cannot say, in one short line; never narrate control flow or history.
- User-facing text goes through String Catalogs (`String(localized:)`), with a translation for every shipped locale.
- Browser extension: plain JavaScript with no packages.

## Tests
- Add a regression test that fails without the fix: package tests under the package's `Tests/`, app tests in `KeeForgeTests/`, extension tests in `BrowserExtension/test/`.
- Exercise real persistence and parsing rather than mocking them away.

## Branch and commit message
- Against `main`. Conventional subject line, for example `fix(kdbx): reject a truncated HMAC block`, and DCO sign-off (`Signed-off-by:`).
- Add a short user-facing entry to `CHANGELOG.md` under `## Unreleased`.
