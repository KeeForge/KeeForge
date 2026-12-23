---
name: verify
description: >
  Check that a KeeForge change works before it is committed or reported as done: run the
  fast repository checks, the smallest relevant tests, and a render or a run of the changed
  screen. Use after changing app, extension, package or script code. Not for release gates
  (prepare-release) or reviewing someone else's change.
---

# Verify a KeeForge change

Done means the changed behavior was exercised, including one input or state that should fail,
and the evidence is in the report. If `CLAUDE.local.md` exists at the main checkout's root, it
decides where Xcode tests run and takes precedence over the commands here.

1. **Fast checks, every change:** `ci_scripts/check.sh`. About 15 seconds, no Xcode.
2. **Project definition changed, or files added:** `xcodegen generate`. A fresh clone or worktree
   first needs `BuildConfig.local.xcconfig` (copy `BuildConfig.local.example.xcconfig`).
3. **Tests for what changed**, always with `-only-testing:`; the commands are in `AGENTS.md`,
   "Build And Test". The folder's `AGENTS.md` names suites that are not obvious from the type's name.

   | Changed | Run |
   | --- | --- |
   | Code shared by iOS and Mac | the suite in `KeeForgeTests` and in `KeeForgeMacTests` |
   | `Packages/<name>` | `Packages/<name>/scripts/coverage.sh`, then the app suites that use it |
   | KDBX format, writer or local save | also `KDBXCompatibilityTests` |
   | A string catalog | `LocalizationTests` |
   | `BrowserExtension/` | `BrowserExtension/tools/ci.sh` |

4. **iOS UI:** `scripts/render-views.sh`, then look at the PNGs in more than one language. Use a
   simulator only for what a render cannot show (`KeeForge/Views/AGENTS.md`).
   **Mac UI:** a screenshot-audit capture (`KeeForgeMacUITests/AGENTS.md`).
5. **Bug fixes:** show that the new test fails without the fix.

Report each command with its result, the log or screenshot paths, and what was not covered
(devices, hardware keys, real AutoFill registration). A skipped test is not a pass.
