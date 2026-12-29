# TourUITests

**Scope:** the release tour: UI tests that drive a release's manual test list against real services, for iPhone (`iOS/`, target `KeeForgeTourUITests`) and Mac (`Mac/`, target `KeeForgeMacTourUITests`). When and why it runs is in `../.agents/skills/prepare-release/references/candidate.md`; its helpers are in `../scripts/release-tour/`.

CI never runs it. The targets are separate because `KeeForgeCloudUIB` runs every class in `KeeForgeUITests`: never add a tour class there, and never add a tour target to a `KeeForgeCloud*` scheme.

## Running

On the designated test machine, from the repo root:

```bash
scripts/release-tour/run.sh ios    # --destination '...' for another simulator
scripts/release-tour/run.sh mac    # takes over the screen; keep it unlocked
```

- Each starts the tour's server, runs the tests of `tour.py tests <platform>` with a hard deadline, and prints a markdown table with one row per checklist item. `tour.py summary <log or folder>...` prints it again from any xcodebuild logs, several platforms at once.
- Run single classes by name after `ios` or `mac`. Never run a whole tour scheme: it also holds the full UI suite.
- The cloud and large-database tests need the server, so they need a simulator or the Mac itself. The rest also runs on a device.
- The Mac browser tests need Chrome, Firefox, Node and the launcher (`../KeeForgeMacUITests/AGENTS.md`); reinstall the launcher when `e2e-client-launcher.sh` changes.
- `UpgradeCheckUITests` and `UpgradeCloudCheckUITests` are not part of the iPhone tour: `scripts/release-tour/upgrade.sh` runs their tests against two versions of the app. The cloud one needs the server, so it runs on a simulator only. Their shared steps must work in both versions.
- The everyday steps (`TourEverydayUITests`, `MacTourEverydayUITests`) run each supported server: WebDAV, a real Nextcloud and FTP. The last two need a one-time setup on the test machine, in the docstring of `server.py`; without it their steps fail and say so. The real Dropbox and OneDrive have their own check, `scripts/release-tour/real-services.sh`.

## The checklist

`checklist.json` lists the items. For each release, add the items its features and fixes need, and remove those that no longer apply.

- `platforms` says where an item is covered. `tests` names suite tests that already cover it; prefer one of those to a new tour test. `manual` is what a person still has to do, with the reason.
- `tour.py check` compares the file with the tests: an item listed but not covered, a step for an unknown item, and a suite test that does not exist all fail. `xcodegen generate` runs it.

## Writing a tour test

- One class per checklist area, so a simulator run can spread them. Subclass `TourUITestCase` or `MacTourUITestCase`, whose steps carry on after a failure.
- A test that runs the same steps on several services reports through `serviceStep(service, "<what is checked>")`; its items are `everyday-<service>`, marked with `service` in the checklist.
- Report through `step("<item id>", "<what is checked>") { ...; return "<what was seen>" }`, with both literals on the call's line: `tour.py` reads them from the source, so a step a crash skipped shows as NOT RUN.
- A step fails when it throws (`need`, `check`) or when a shared helper's XCTest assertion fails inside it. It then attaches a screenshot and the hierarchy and calls `recoverAfterFailedStep`.
- Never assert in an `async` tearDown. With `continueAfterFailure = false` XCTest unwinds the main thread to end the test, which deadlocks the runner there.
- Check a written file with an independent reader: `TourServer.Session.entries(of:)` reads it with `keepassxc-cli`.
- `-ui-testing` reseeds the database list. To test what survives a relaunch, use `relaunchAsUser`.
- Each test opens its own `TourServer.Session`: a server of its own (`service:` picks which), so taking it offline does not disturb a parallel test. Close it in a teardown block.
- Name databases a Mac test opens as a user uniquely: the list keeps rows from earlier runs until the next `-ui-testing` launch.
