# GitHub CI And Templates

**Scope:** GitHub Actions workflows, branch rulesets, issue/PR templates, `CODEOWNERS`, funding config, and repo assets. Actions is one leg of CI; Xcode Cloud and local release gates cover the rest.

## What gates what

| When | Where | What runs |
| --- | --- | --- |
| Every pull request, any base branch | `workflows/tests.yml` | Jobs `unit-tests` (`KeeForgeTests`, iOS simulator) and `macos-unit-tests` (each `Packages/*/scripts/coverage.sh` with its coverage floors, then `KeeForgeMacTests`). Both are required status checks. Into a branch with a merge queue they run only the tests the PR affects ("Affected tests" below); into any other branch, every test. No UI tests. |
| Every pull request leaving the merge queue, just before it merges | `workflows/tests.yml` | `unit-tests` and `macos-unit-tests` with every test, on the merged result, plus `repo-checks`. |
| Pull requests that change the extension, every `rc/*` tag push, manual dispatch | `workflows/tests.yml` | Job `browser-extension`: `BrowserExtension/tools/ci.sh` on `macos-26` (Node tests with zero skips, deterministic build, the shipped archives, icons, real headless Chrome and Firefox against the built extension, with `mock-host.mjs` standing in for the app). Not a required check. Not a candidate-manifest release gate. |
| Every pull request, `rc/*` tag push, manual dispatch | `workflows/tests.yml` | Job `repo-checks`: `ci_scripts/check.sh`, the checks that need no Xcode build, on Linux. Not yet a required check: add `repo-checks` to the rulesets. |
| Pull requests that change `ci_scripts/` or `scripts/`, every `rc/*` tag push, manual dispatch | `workflows/tests.yml` | Job `repo-checks-mac`: the same script on `macos-26`, for the two checks of Mac-only scripts that Linux skips (`restore-tests`, `artifact-tests`). Not a required check. |
| `rc/*` tag push | `workflows/tests.yml` | `macos-unit-tests` (full `KeeForgeMacTests`), plus `ios-rc-tests` (a call to `workflows/ios-rc-tests.yml`): the three RC test schemes on GitHub's `xcode-27` runner on iPhone 18 Pro and iPhone SE (3rd generation) at the newest usable iOS runtime, the two regular-width UI classes plus `LayoutSwitchUITests` on an iPad (A16), and `LayoutSwitchUITests` with a compact-layout set on an iPhone Duo. Eight jobs. No archives. `macos-unit-tests`, the six iPhone 18 Pro and SE jobs, and the iPad job are release gates (`githubMac`, `githubIPhone`, `githubIPad` in the candidate manifest); the iPhone Duo job is not. |
| `rc/*` tag push, manual dispatch | `workflows/tests.yml` | Job `perf-gate`: `ci_scripts/run_perf_gate.sh` on `xcode-27`, a few minutes. A hosted runner has no recorded baseline, so only the absolute budgets in `docs/performance-budgets.json` apply; it catches gross slowdowns. Not a candidate-manifest gate: `gates.perf` is the owner's local run against the baseline machine (`../ci_scripts/AGENTS.md`). |
| `rc/*` tag push | Xcode Cloud **Tests (RC)** | The iOS and Mac App Store archives. No tests. |
| Manual dispatch | `workflows/tests.yml` | The `rc/*` set against the `ref` input. |
| Weekly (Monday) and manual dispatch | `workflows/ci-drift.yml` | Not a gate. Checks `tests.yml` and `ios-rc-tests.yml` against the newest stable `macos-N` image, the newest `xcode-N` image, their stable Xcodes, and whether their iOS runtimes can create the test devices. Fails with the report in the run summary on drift. |
| Weekly | Dependabot (`dependabot.yml`) | Not a gate. One grouped PR bumping every `uses:` action to its latest release. |
| Each release candidate, locally | `ci_scripts/run_kdbx_compatibility_gate.sh` | KeePassXC cross-validation, once per platform. |
| Each release candidate, locally | `KeeForgeMacUITests/MacSmokeUITests` | Mac UI smoke. |
| Each release candidate, locally | `ci_scripts/run_perf_gate.sh --candidate` | Open/save benchmark against the baseline machine's budgets (`gates.perf`). |

- **Nothing triggers on `v*`.** That tag records which soaked build shipped; the App Store build is selected from TestFlight, never re-archived.
- **`KeeForgeMacUITests` never runs in CI.** It drives real windows and needs an unlocked, active login session that no runner has (`../KeeForgeMacUITests/AGENTS.md`). Behavior covered only by a Mac UI test is uncovered in CI. That includes the browser bridge against the signed app: `MacBrowserBridgeUITests` and `MacBrowserExtensionUITests` (the extension in real Chrome through the embedded host) run on the owner's test Mac only; the `browser-extension` job covers the extension against `mock-host.mjs`, not the app.
- **No CI runs the KDBX gate.** It needs `keepassxc-cli`, which neither GitHub runners nor Xcode Cloud install. See `../ci_scripts/AGENTS.md`.
- **UI tests are release-gated, not PR-gated.** They first run on the `rc/*` tag.
- The iPad lane in `ios-rc-tests` is the only CI place `DatabaseCreationRegularWidthUITests` and `RegularWidthWorkspaceUITests` execute; they `XCTSkip` on every compact-width device.
- No CI lane runs an iOS 18 runtime. iOS 18 stays the deployment target, but minimum-OS behavior is not test-gated.
- External TestFlight distribution is a manual App Store Connect step after every gate is accepted; no post-action distributes. See `../.agents/skills/prepare-release/references/xcode-cloud-setup.md`.
- The separate Xcode Cloud **Contributor Testing** workflow produces internal-only TestFlight builds for contributor hardware testing. It runs no tests and is not release evidence (`../ci_scripts/contributor-testing.md`).

## Verdict rule

Every `tests.yml` Xcode run judges on `ci_scripts/validate_xcresult_summary.py`, not the `xcodebuild` exit code (the package steps, plain `swift test` runs, judge on their exit status): the fresh `.xcresult` summary must report `result=Passed`, zero failures, and at least one executed test. Exit 65 is tolerated only after that check, because runners return it intermittently during teardown; any other nonzero exit fails.

## Affected tests

`../ci_scripts/affected_tests.py` picks what `unit-tests` and `macos-unit-tests` run on a pull request; its header has the rules. A real failure can slip past it, so it is only safe in front of the merge queue's full run:

- Each job first asks GitHub whether the PR's base branch has a merge queue, and runs every test when it has none or the answer does not come. So `release/**`, whose wildcard ruleset cannot have a queue, always gets the full set, and removing the queue from `main` brings it back there.
- An admin who merges past the queue skips the full run. Test first, as for a push to `main`.
- The choice is a step inside each required job, not a job of its own: a skipped required job counts as passing. A PR that changes nothing the jobs build (docs, the extension) ends after that step.
- To see what a branch selects: `ci_scripts/affected_tests.py --platform mac --base "$(git merge-base origin/main HEAD)"`.

## Branch rulesets

Three repository rulesets, all with admin bypass. They live in GitHub settings, not in this repo. Collaborators with the Write role merge PRs on green checks but cannot push `main`, touch `release/**`, or create tags. A push to `main` runs no tests, so whoever pushes past the required checks tests first.

- `main` (`~DEFAULT_BRANCH`): no deletion, no force-push, required `unit-tests` + `macos-unit-tests` + `DCO`, and a PR rule with zero required approvals but required code-owner review. Linear history is deliberately **not** required: release-branch backports land as real merge commits, so "does `main` have every release fix?" is answerable with `git merge-base --is-ancestor`.
- `release branches` (`refs/heads/release/**`): the same status checks, no deletion or force-push, required linear history (nothing is merged *into* a release branch), and restricted creation and updates.
- `tags` (`~ALL`): restricted creation, update, and deletion, so only admins push `rc/*` and `v*`.

`CODEOWNERS` owns CI, the build and developer scripts, `project.yml`, and the repo-wide instructions coding agents follow (the root `AGENTS.md` and `CLAUDE.md`, `REVIEW.md`, skills). A PR therefore cannot rewrite its own required gate, the Xcode Cloud scripts, or the repo-wide agent rules without owner approval. Folder `AGENTS.md` files are left out on purpose: ordinary PRs must update them. This matters because a skipped required job counts as passing.

## Gotchas

- Every workflow declares `permissions: contents: read` at the top. A job that needs more asks for it on the job itself, and a called workflow cannot exceed its caller.
- Renaming the `unit-tests` or `macos-unit-tests` job breaks the rulesets, which match the check by job name.
- GitHub drops a job that waits too long for a Mac runner ("not acquired by Runner"), and all Mac jobs of the organization share a small concurrency limit. So put a job on Linux when it can run there, and start an optional Mac job on a pull request only when the `changes` job says the PR touches what it covers. A dropped job is no test result: rerun that job alone (`gh run rerun --job <id>`).
- The merge queue takes a PR out when a required check fails or does not report in time, so a dropped Mac job means queueing the PR again.
- Every required check has to report on the `merge_group` event or the queue stalls. `DCO` is an outside app: it reports there only once the organization has accepted its "Merge queues" permission.
- Never put `unit-tests` or `macos-unit-tests` behind `changes`: a skipped required job counts as passing. The filtered jobs run when `changes` itself fails.
- `browser-extension` runs on macOS because the extension only works with the Mac app, and on Linux its `icons`, `ui-chrome` and `inline-aim` stages fail (other fonts and rendering; tried on `ubuntu-latest`, December 2026). It uses the runner's preinstalled Node, Chrome and Firefox (`ci.sh` prints their versions), and uploads `BrowserExtension/build/ci` (logs, screenshots) on failure. A test that reads a file outside `BrowserExtension/` needs that path in the `changes` filter.
- `macos-unit-tests` runs on `xcode-27`: Xcode 26.6, the newest on `macos-26`, crashes in the Swift 6.3 compiler on the Mac app. The PR `unit-tests` job runs on `macos-26`.
- `unit-tests`, `macos-unit-tests` and every `ios-rc-tests` lane build with `GCC_OPTIMIZATION_LEVEL=s`: Debug compiles C at `-O0`, where the fixtures' real Argon2 runs about 6x slower. It optimizes C only (Argon2, Twofish); Swift stays `-Onone`. Local Debug runs keep the default. `ios-rc-tests` built at `-O0` until 1.24.0-b91, where its unit lane took 122 minutes of tests against 27 for the same tests in `unit-tests`.
- Mac jobs sign ad hoc with entitlements stripped (`CODE_SIGN_IDENTITY=-`, `CODE_SIGN_ENTITLEMENTS=`), because runners have no signing account.
- `ios-rc-tests` is a reusable workflow that `tests.yml` calls, not an inline matrix job: a skipped matrix job shows its raw `${{ matrix.* }}` name on every pull request. Its jobs therefore report as `ios-rc-tests / <scheme> (<device>)`, for example `ios-rc-tests / KeeForge (iPad (A16))`, and still belong to the `tests.yml` run.
- Workflows regenerate the project with XcodeGen; the checked-in `.xcodeproj` is never assumed current. Every Xcode job selects the newest stable Xcode on its runner with the same inline command; `ci_drift.py` runs that command too and fails if the copies differ. It is inline, not a script, because a dispatch can check out an older `ref` that lacks the script.
- Workflows bootstrap `BuildConfig.local.xcconfig` with the placeholder `DROPBOX_APP_KEY=ciplaceholderdropboxappkey`. It must stay alphanumeric and the app treats it as cloud sign-in disabled; the rule is in `../ci_scripts/AGENTS.md`.
- `xcode-27` is the only image with Xcode 27 and an iOS 27 runtime. The `ios-rc-tests` simulator step takes the newest runtime that supports and can create each device: the image can carry a runtime newer than the selected Xcode drives, which `simctl create` rejects with `Incompatible device`.
- An existing `rc/*` tag cannot gain a workflow file. To rerun a candidate, dispatch `tests.yml` from a branch that has it and pass the tag as `ref`; the run then reports on the dispatching branch, so read the tested commit from its log.
- `ci-drift.yml` reads image labels from the `actions/runner-images` README table and reproduces `tests.yml`'s Xcode choices in `scripts/ci_drift.py`. When a lane changes how it picks its runner, Xcode, or devices, change the script with it. A pre-release Xcode is one whose app name says beta or release candidate.
- Dependabot PRs pass DCO because the DCO app exempts bot authors; they still need code-owner review for `.github/`.
- This file is named `AGENTS.md` because GitHub renders a `.github/README.md` as the repository front page.
