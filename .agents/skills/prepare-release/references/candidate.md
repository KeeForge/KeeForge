# Build and distribute a candidate

Read [the shared release contract](shared.md) before running this procedure. Run build-number
selection once per candidate, including when reached from patch or respin preparation.

## App Store Connect build-number preflight

For every new or replacement candidate, perform this read-only check immediately before
changing `CURRENT_PROJECT_VERSION`:

1. Use browser control to open the signed-in App Store Connect website, then navigate to
   **Xcode Cloud → KeeForge product → Settings → Build Number**. Do not use TestFlight upload
   history, the latest build page, a local tag, or a remembered value as a substitute.
2. Read the integer displayed under **Next Build Number** and call it `xcodeCloudNextBuild`. This is
   the product-wide counter shared by the KeeForge Xcode Cloud workflows, not an iOS-only or
   macOS-only value. Record the page URL, observation time, displayed value, and screenshot or
   equivalent browser evidence before editing the project. Save any screenshot in the candidate's
   `evidence/` directory ([release artifact directory](shared.md#where-release-artifacts-live)) and
   carry this non-secret evidence into the candidate manifest after [RC tag and manifest](candidate.md#commit-push-and-tag-the-candidate) initializes it.
3. If App Store Connect is inaccessible, the signed-in product cannot be identified, or the value
   is absent, nonnumeric, or ambiguous, stop. Do not calculate a replacement from upload history or
   continue with only the repository value.
4. Return to the applicable [build-number selection](candidate.md#set-the-candidate-build-number), [Bump the build number](../../respin-release/SKILL.md#bump-the-build-number), or [Land the fix and bump](patch.md#land-the-fix-and-bump) candidate step and compare this displayed value with the
   repository floor before editing the project.

If any unrelated Xcode Cloud run starts between this observation and the RC tag push, refresh this
page and repeat the preflight before committing the candidate. Record the actual iOS and macOS
uploaded build records later in [artifact verification and beta distribution](candidate.md#verify-all-three-artifacts-assign-the-app-store-builds-and-distribute-when-approved); the preflight value is authoritative for `repoBuild`, but it is
not a substitute for verifying the binaries Xcode Cloud actually produced.

Reference files, read on demand:

- [gate-adjudication.md](gate-adjudication.md) — how to read cloud check runs and adjudicate test failures locally.
  Read this whenever a cloud gate is not green in [candidate gates](candidate.md#wait-for-all-cloud-gates-and-local-mac-smoke); apply the same test-vs-infrastructure
  distinction to the macOS workflow and never override a non-test failure with a local pass.
- [xcode-cloud-setup.md](xcode-cloud-setup.md) — the one-time App Store Connect workflow configuration this process
  depends on. Read it if archives or TestFlight uploads are not appearing as expected.
- [browser-extension.md](browser-extension.md) — how to test the candidate with the published browser extension, and the
  extension's own, separate release procedure.
- [direct-distribution.md](direct-distribution.md) — the direct Mac build's safety contract, expected artifact-verifier
  output, appcast stage/handoff/publish commands, and the manual Sparkle rehearsal.

## Set the candidate build number

Determine the repository floor mechanically; never use the App Store Connect result or a single
working-tree value as the only source. The equal-build invariant begins with this process:
older revisions may predate the Mac targets or the browser host and may contain unequal or reset
build values. Scan those revisions for every numeric value belonging to whichever of the five
targets existed, using
their maximum only as the legacy floor. Separately require the current working tree to satisfy the
new invariant. First fetch the refs used for release bookkeeping, then validate every present
new-process manifest. Run this in a fresh Bash shell; any failed check is a stop, not a reason to
fall back to a guessed value:

```bash
git fetch origin --tags 'refs/heads/release/*:refs/remotes/origin/release/*'
ci_scripts/next_repo_build.sh --no-fetch
```

Call the script's reported value `localNextBuild`. Complete the App Store Connect build-number
preflight above, require `xcodeCloudNextBuild >= localNextBuild`, and set `repoBuild` to exactly
`xcodeCloudNextBuild`. State both values and their evidence. Never derive `repoBuild` by incrementing
the latest upload or by taking a maximum without reading the Xcode Cloud Build Number page. A
higher Xcode Cloud value may intentionally skip unused repository numbers. If it is lower than
`localNextBuild`, stop: do not silently take the maximum. The owner may explicitly authorize using
**Edit** on the same page to raise the counter to `localNextBuild`; after any edit, read the page
back and record the new displayed value before continuing.

Stop if the current `project.yml` does not contain exactly one numeric
`CURRENT_PROJECT_VERSION` for each of `KeeForge`, `KeeForgeAutoFill`, `KeeForgeMac`,
`KeeForgeMacAutoFill`, and `KeeForgeBrowserHost`, or if those five current values differ. Historical revisions are not required
to satisfy this new invariant: absent Mac or browser host targets, unequal values, and old resets are tolerated, but
only numeric values from an existing target contribute to the legacy floor. Stop if a present
new-process manifest is malformed/missing `repoBuild`, or if its `repoBuild` disagrees with its
filename/RC tag. The greatest validated value across reachable project history and manifests is the
previous global maximum; its successor is `localNextBuild`. Set the selected `repoBuild` on all
five current targets. Re-check that all five current values are identical before committing and
record the result plus the App Store Connect preflight in the new manifest. A missing project
history or no usable numeric historical value is not evidence that the floor is zero; stop and
resolve the scope instead. A manifest from a different release may legitimately have a lower build;
only malformed or internally inconsistent evidence is a disagreement.

`MARKETING_VERSION` must already match the selected new, patch, or respin version.

## Regenerate and run the KDBX gates

```bash
xcodegen generate
```

Run the KDBX compatibility gate once per platform, on the designated test machine or locally as a
fallback; private setups may route it elsewhere. Both are required for **every candidate build** —
Xcode Cloud does not install KeePassXC, so these runs are the only place KeeForge-written databases
are cross-validated against another KeePass implementation. Run them after the version bump and
release notes, with nothing else left to change before the candidate commit. Locally, run each in a
fresh `bash` session under the repo's Xcode lock:

```bash
CANDIDATE="$(ci_scripts/release_dir.sh {version}-b{repoBuild})"
mkdir -p "$CANDIDATE/evidence"
LOG="$CANDIDATE/evidence/kdbx-gate-ios.log"
KDBX_COMPAT_RESULT_BUNDLE="$CANDIDATE/evidence/kdbx-gate-ios.xcresult" \
KDBX_COMPAT_ATTACHMENTS_DIR="$CANDIDATE/evidence/kdbx-gate-ios-attachments" \
scripts/with-repo-lock.sh xcode -- \
  ci_scripts/run_kdbx_compatibility_gate.sh > "$LOG" 2>&1
echo "exit=$? log=$LOG"
```

Repeat with `KDBX_COMPAT_SCHEME=KeeForgeMac` and `kdbx-gate-mac` paths: the script deletes its
result bundle and attachments directory before each run, so shared paths would erase the iOS
evidence. These are release evidence, so they go in the candidate's `evidence/` directory
([release artifact directory](shared.md#where-release-artifacts-live)), not in `scratch/`.

Whatever machine runs the gate, the evidence keeps these names (`kdbx-gate-ios.log`,
`kdbx-gate-ios.xcresult`, `kdbx-gate-ios-attachments/`, and the `kdbx-gate-mac` set) and records
the source tree it ran on. Record both verdicts, logs, and result bundles as `gates.kdbxIOS` and
`gates.kdbxMac`. After committing the candidate, that tree must equal `git rev-parse HEAD^{tree}`;
otherwise the gates ran on different code and must be rerun. A run that executes
`KDBXCompatibilityTests` itself can check its result bundle with
`ci_scripts/run_kdbx_compatibility_gate.sh --verify-only`.

If `keepassxc-cli` is missing on the machine that runs the gate, stop and ask the user to install
KeePassXC there (or point `KEEPASSXC_CLI` at the binary). Do not skip this gate or proceed past a
failure.

Do **not** run the full unit or UI suites locally here — the cloud systems run them in [candidate gates](candidate.md#wait-for-all-cloud-gates-and-local-mac-smoke). The
required local Mac smoke and the focused pre-commit What's New preview are the UI exceptions.

## Run the performance gate

Right after the KDBX gates, on the same source tree, run the release performance gate on this Mac
with nothing else building or testing:

```bash
ci_scripts/run_perf_gate.sh --candidate {version}-b{repoBuild}
echo "exit=$?"
```

It builds `scripts/perf/benchmark.sh` in release, times opening and saving synthetic 2,000- and
10,000-entry databases and the Balanced KDF, and judges each tracked phase against
`docs/performance-budgets.json`: every phase must stay under its absolute budget, and on a machine
class with a recorded baseline it must not be more than 25% slower than that baseline. A failed
attempt reruns once and judges each phase on its faster run, so only a reproducible slowdown fails.
It takes about half a minute and writes `perf-gate.md` (the markdown summary, with the commit and
source tree), `perf-gate.log`, and `perf-gate-run{N}.json` to the candidate's `evidence/`; a rerun
gets `perf-gate-2.*`. Record the verdict and `evidence/perf-gate.md` as `gates.perf`, with the
summary's source tree, which must equal the candidate commit's `HEAD^{tree}` like the KDBX gates'.

- **A failure on a busy machine is not yet a regression.** Check the load average (`uptime`) and
  other builds first; if the machine was loaded, rerun once it is idle and judge that run. Keep the
  loaded attempt's files under a separate `evidence/perf-attempt*-busy/` folder.
- **Exit 1 on an idle machine is a regression and blocks the candidate.** There is no owner exception. Find the change
  that slowed the phase (`docs/performance.md` describes the benchmark and the Instruments
  workflow), fix it on the release branch, and rerun. If the slowdown is the intended cost of a
  reviewed change, such as a stronger default, update `docs/performance-budgets.json` in a
  reviewed commit (raise the absolute budget, or re-record the baseline with
  `ci_scripts/run_perf_gate.sh --record-baseline` on the baseline machine) and say why in the
  commit message; then rerun the gate on the new tree.
- **Exit 2 means the gate could not run** (build failure, unreadable budgets). Fix that; never
  record it as passed.
- The summary says when the machine has no baseline and only the absolute budgets applied. Run the
  candidate gate on the machine whose class `docs/performance-budgets.json` holds a baseline for;
  if that machine changes, record a baseline for the new one in its own commit first.

## Commit, push, and tag the candidate

Verify that the [release-content preview](shared.md#release-content-preview-before-commit)
copy approval and screenshot confirmation cover all release content in this candidate. Any changed
copy or rendering must be re-approved before this commit; unchanged approved content can be reused.

1. Stage the changed files. For a new minor/major release, the changelog and What's New content already landed on `main`;
   its first candidate normally only carries the build bump and regenerated project.
   Patch candidates must also stage their versioned changelog and any changed What's New files:
   ```bash
   git add project.yml KeeForge.xcodeproj
   ```
   Add `CHANGELOG.md` and the What's New files too if this candidate actually changed them.
2. Commit with `-s`: `Release candidate v{version} repo build {repoBuild}`
3. Check that Xcode Cloud receives GitHub's updates, because a tag it never hears about builds nothing:
   ```bash
   ci_scripts/xcode_cloud_check.py updates --out "$CANDIDATE/evidence/xcode-cloud-updates.json"
   ```
   If it fails, expect to start the run by hand after tagging. If the last candidate tag had no run,
   also have the owner confirm in App Store Connect that **Next Build Number** is `{repoBuild}`
   before you tag: the skipped run did not use its number up, and the API does not show the counter.
4. Push the branch: `git push origin release/{major}.{minor}`
5. Tag the candidate. **One tag per build**, carrying the build number so the tag identifies the
   commit each candidate was built from:
   ```bash
git tag -a rc/{version}-b{repoBuild} -m "RC v{version} repo build {repoBuild}"
git push origin rc/{version}-b{repoBuild}
```

Create the immutable candidate record now, after the RC tag exists. It is written to
`$CANDIDATE/manifest.json`, records no secrets, and refuses to overwrite an earlier candidate with
the same identity. Do not validate distribution
evidence yet: [candidate gates](candidate.md#wait-for-all-cloud-gates-and-local-mac-smoke) and [artifact verification and beta distribution](candidate.md#verify-all-three-artifacts-assign-the-app-store-builds-and-distribute-when-approved) are what produce it.

```bash
ci_scripts/candidate_manifest.py init --rc-tag rc/{version}-b{repoBuild}
```

The tag push triggers Xcode Cloud's RC workflow (the iOS and Mac App Store archives/uploads; it runs
no tests, see [xcode-cloud-setup.md](xcode-cloud-setup.md)) and `.github/workflows/tests.yml`, which
carries every hosted test gate: the Mac unit suite in `macos-unit-tests`, the three RC test schemes
on iPhone 18 Pro and iPhone SE (3rd generation) in six `ios-rc-tests` jobs, and the two
regular-width UI classes in `ios-rc-tests / KeeForge (iPad (A16))`. The iPhone Duo job is not a
manifest gate.

Then confirm that Xcode Cloud builds this candidate. Do it for every tag:

```bash
ci_scripts/xcode_cloud_check.py run --rc-tag rc/{version}-b{repoBuild} --wait 20 \
  --out "$CANDIDATE/evidence/xcode-cloud-run.json"
```

It passes only for a run of the tagged commit whose build number equals `repoBuild`. A run with another
number or commit is not this candidate: accept none of its uploads. If Xcode Cloud shows no run for the tag, follow "Recovering a missing
tag-triggered run" in [xcode-cloud-setup.md](xcode-cloud-setup.md); never move or re-create the RC tag to retrigger it.

## Wait for all cloud gates and local Mac smoke

The RC tag starts four cloud verdicts: the Xcode Cloud archives and the Mac, iPhone, and iPad
GitHub Actions gates. All four, plus the two KDBX verdicts from [KDBX gates](candidate.md#regenerate-and-run-the-kdbx-gates), the
[performance gate](candidate.md#run-the-performance-gate), the local Mac smoke suite, and the browser extension check, must be accepted before either App Store build is distributed to external
testers or the direct build is called a release candidate.

1. Monitor Xcode Cloud through GitHub — it mirrors onto the RC commit as check runs for both
   archive actions:
   ```bash
   gh api repos/KeeForge/KeeForge/commits/{rc-sha}/check-runs \
     --jq '.check_runs[] | select(.app.name=="Xcode Cloud") | "\(.name) | \(.status) | \(.conclusion // "-")"'
   ```
2. Monitor the GitHub Actions gates of `tests.yml`: `macos-unit-tests`, the six
   `ios-rc-tests / KeeForgeCloud*` iPhone jobs, and `ios-rc-tests / KeeForge (iPad (A16))`:
   ```bash
   gh run list --workflow tests.yml --event push
   gh run watch <run-id>
   ```
   Find the run whose `headBranch` is the RC tag and whose `headSha` is the RC commit. The run's
   overall conclusion also covers the iPhone Duo job, so read each gate job's own conclusion.
   The `browser-extension` job is not a manifest gate: it tests the extension in this tree, which this
   release does not ship.
3. Record the Xcode Cloud URL and every gate job URL, commit SHA, status, and conclusion in the manifest
   (`gates.xcodeCloud`, `gates.githubMac`, `gates.githubIPhone`, `gates.githubIPad`). All four must target the same RC
   commit.
   An automatic GitHub test-gate pass requires its uploaded canonical `.xcresult` summary to report
   `result=Passed`, zero failures, and at least one executed test; exit 65 is accepted only then.
   Canonical XCTest failures, including ones behind a green console summary, require the exact
   [gate-adjudication.md](gate-adjudication.md) path. Any other nonzero `xcodebuild` exit or a missing/malformed result
   bundle is a failed non-test gate and cannot be adjudicated.
   When the archives are done, confirm that both finished and that App Store Connect processed both
   uploads with this version and build:
   ```bash
   ci_scripts/xcode_cloud_check.py uploads --rc-tag rc/{version}-b{repoBuild} --wait 60 \
     --out "$CANDIDATE/evidence/xcode-cloud-uploads.json"
   ```
   Add `--mac-uploaded-locally` only after the [local Mac App Store upload](candidate.md#mac-app-store-build-when-the-xcode-cloud-archive-fails).
   Name both result files in `gates.xcodeCloud`. Without a passing `run` and `uploads` check, nothing
   goes to external testers and no soak starts.
4. Run `KeeForgeMacUITests/MacSmokeUITests` from the RC tag in a disposable macOS VM on the
   designated test machine when one is available: it needs no owner session and touches no live
   state. Record the run's commit, result and logs as `gates.localMacSmoke`. Use the local procedure
   below only when no VM runner is available.

   Locally, run it on an unlocked release Mac under the repo
   Xcode lock, following the [owner-readiness preflight](shared.md#candidate-owner-readiness). The harness
   can touch live App Group/defaults state. This is an explicit before/after
   operation, not a shell `trap`: do not restore while an app or UI-test process may still be running.
   The helper is fixed to `group.com.keevault.shared` and `com.keevault.app`, and accepts state roots
   only directly under `scratch/release-session`.

   When driving this multi-step native UI sequence through Codex tools, keep a single supervised
   `scripts/with-repo-lock.sh xcode -- bash` session open from the backup
   through restoration. Allocate a PTY (`tty: true`) and send every command through that retained
   execution session. Exit or interrupt it only after
   restoration completes so the wrapper releases the lock. Do not use the detached `acquire` mode
   here: Codex cleans up its detached holder when the acquire call finishes.

   ```bash
   osascript -e 'tell application "KeeForge" to quit' 2>/dev/null || true
   pkill -f 'KeeForgeMacUITests-Runner' 2>/dev/null || true
   STATE_ROOT="$PWD/scratch/release-session/pre-ui-state-b{repoBuild}"
   ci_scripts/restore_pre_ui_state.sh --state-root "$STATE_ROOT" --backup
   # Run the UI smoke here, writing its log and -resultBundlePath to
   # "$CANDIDATE/evidence/mac-smoke.log" and "$CANDIDATE/evidence/mac-smoke.xcresult".
   # Keep STATE_ROOT for review.
   osascript -e 'tell application "KeeForge" to quit' 2>/dev/null || true
   pkill -f 'KeeForgeMacUITests-Runner' 2>/dev/null || true
   ci_scripts/restore_pre_ui_state.sh --state-root "$STATE_ROOT"
   ci_scripts/restore_pre_ui_state.sh --state-root "$STATE_ROOT" \
     --execute --confirm RESTORE_PRE_UI_STATE
   ```

   `--confirm` is an accidental-invocation guard, not another owner decision. The helper verifies the
   pre-run manifest, preserves a private post-run backup before any write, restores original contents
   with `rsync --checksum` and no `--delete`, and restores preferences through CFPreferences. It
   records the baseline's exact OS-created Application Scripts group link by literal path and target
   without dereferencing it when present; any other or changed link stops safely, while a missing
   live copy is restored when recorded in that verified backup. It stops with both backups
   preserved for an absent original/live App Group or any unproven extra. The sole
   removable extra is one database-cache `.kdbx` whose SHA-256 exactly matches `TestFixtures/test.kdbx`.
   It finishes only after original hashes, semantic defaults equality, and the no-extra comparison pass.
5. Run the browser extension check, the one test of browser setup against real folders and real browsers
   (`KeeForgeMacUITests/AGENTS.md`). For Chrome, Firefox and Brave it sets the browser up from KeeForge,
   pairs the extension and fills a login. On the designated test machine, build the RC tag with
   `build-for-testing` (scheme `KeeForgeMac`, signed), then run, about ten minutes:

   ```bash
   scripts/extension-check/run.py --products <folder with the .xctestrun and Debug/> \
     --app-source rc/{version}-b{repoBuild} --shipped <KeeForge.app 1.24.0, signed like the candidate> \
     --extension-packages <folder with the chrome.zip and firefox.zip the stores hold> \
     --extension-source "<version, commit, and whether the public package was confirmed>" \
     --base <Tart base image> --key <SSH key of its account> --lock <VM slot lock of the test runner> \
     --out "$CANDIDATE/evidence/extension-check"
   ```

   Record it as `gates.browserExtension` with `summary.json`, which has a result per browser. It passes
   only when every case ran and passed. A respin repeats it. It uses the latest Brave and the Chrome and
   Firefox in the test machine's `/Applications`, so update those two first. A failure can come from a
   browser or macOS: rerun once, then find the cause before accepting anything. `BROWSERS` in `run.py` is
   the list of browsers.
   It cannot reach the Touch ID prompt or the store copies of the extension: it loads the extension from
   source, which debug builds also accept. Whenever browser setup or the bridge changed, the owner fills one
   login with the TestFlight build and the store extension in each listed browser.
6. If any cloud gate is not green, **read [gate-adjudication.md](gate-adjudication.md)** and follow it. Do not distribute
   a build whose gates are unresolved; a local pass cannot override a non-test infrastructure
   failure.

Xcode Cloud archives and uploads while the GitHub tests run. A build uploaded before a test gate
turns red remains blocked from external distribution until the failure is adjudicated and all
required gates are accepted. External TestFlight distribution is always a deliberate manual action
in App Store Connect, independently for iOS and Mac.

## Mac App Store build when the Xcode Cloud archive fails

If Xcode Cloud's macOS archive action fails while its iOS archive succeeds, archive `KeeForgeMac`
locally from the clean RC tag under the Xcode lock, export one `app-store-connect` package to keep
in `$CANDIDATE/mas/export/` and upload the same archive with an `upload` export, signing
automatically with an App Store Connect API key that can manage signing. Do not change the version
or build number on export (`manageAppVersionAndBuildNumber` false). Expand the exported package,
run the `--channel mas` artifact check below on its app, and record the source as
`macAppStoreBuildSource` in the manifest. This is the same build Xcode Cloud would have produced
from the same tag; the manifest records why it was built locally.

## Real-device check

Before external distribution, install the candidate on the designated test device (a real iPhone,
never a personal one) and check the paths simulators cannot reach:

1. **Upgrade:** build and install the last shipped version's tag (`v{previous}`), open or create a
   local database and save, then install the RC tag over it without deleting the app.
2. Open that database: no recovery or merge alert, and the entries are intact.
3. Save a change, and fill once with AutoFill.
4. Exercise each user-visible fix in this candidate.

Steps 1 to 3, except the AutoFill fill, are scripted. With the device awake, unlocked and
UI Automation enabled, run from the RC tag's checkout:

```bash
scripts/release-tour/upgrade.sh --from v{previous} \
  --destination 'platform=iOS,name=<test device>' --out "$CANDIDATE/evidence/upgrade-check"
```

It builds both versions, saves a database in the shipped one, installs the candidate over it without
deleting the app, then opens, saves and relaunches. It prints the version and build it installed
each time and a pass/fail table (`summary.md`). It resets KeeForge's database list on the device and
deletes the databases in its Documents folder, so copy off anything the owner still needs, and
remove the test runner (`com.keevault.app.uitests.xctrunner`) afterwards. System AutoFill needs Face ID or a passcode, so ask
the owner for that fill, and for any fix no device UI test reaches.

Check the installed `CFBundleVersion` and the commit you built: a development build
keeps whatever build number its tree has, so a fix-only build can look like an older candidate.
Record the result in the manifest under `deviceChecks`.

## Automated release tour

Turn the version's manual test list into automated runs before asking anyone to test by hand:

- Keep the list (features, changed behaviour, late changes, regressions) in a tracker for the owner,
  for example `$CANDIDATE/notes/manual-test-checklist.html`.
- Update `TourUITests/checklist.json` for this version's items and write the missing tour tests
  (`TourUITests/AGENTS.md`), then run the tour on the designated test machine, from the RC tag's
  checkout. Each command prints a pass/fail table by checklist item to paste into the tracker, and
  lists what stays manual:

```bash
scripts/release-tour/run.sh ios --out "$CANDIDATE/evidence/tour-ios"
scripts/release-tour/run.sh mac --out "$CANDIDATE/evidence/tour-mac"   # needs an unlocked screen
```

- Drive each item that a UI test can reach: Mac items on the designated test machine, iPhone and
  iPad items on simulators of each supported OS, device-only items on the test device. Use real
  servers where the item needs one (a local WebDAV server) and an independent reader
  (`keepassxc-cli`) to check written files.
- Mark what passed in the tracker as covered, with the run that covered it, and hand the owner
  only the items that cannot be automated, each with the reason and the exact steps.
- An item already covered on an earlier candidate stays covered if the candidate's changes cannot
  affect it; say which changes you compared.

## Cloud database checks

Four checks open, save and sync a database on each cloud service. They exist because 1.24.0 shipped a bug that
stopped people opening cloud databases when the database list changed during an unlock. They start with
the release after 1.24.1; do not hold 1.24.1 for them.

| Check | Services | How it runs | If it fails |
| --- | --- | --- | --- |
| Something else happens during an unlock, save or sync | Dropbox, OneDrive, WebDAV and FTP, imitated in the tests | `CloudTimingTests`, in the unit suites of every pull request and RC tag | Blocks the candidate |
| Everyday steps | WebDAV, a real Nextcloud and FTP, on local servers | The release tour's `everyday-*` items, on iPhone and Mac | Blocks the candidate |
| Update from the last version, with a change still waiting to upload | WebDAV | `upgrade.sh` on a simulator | Blocks the candidate |
| Everyday steps on real accounts | Dropbox and OneDrive | `real-services.sh run` | Find out why before distributing |

The everyday steps are: add, unlock, edit, save, lock, reopen, work offline, and pick up a change from another
device. The first two checks need no extra command. Run the other two from the RC tag's checkout:

```bash
scripts/release-tour/upgrade.sh --from v{previous} \
  --destination 'platform=iOS Simulator,name=<simulator>' --out "$CANDIDATE/evidence/upgrade-check-cloud"
scripts/release-tour/real-services.sh run --out "$CANDIDATE/evidence/real-services"
```

- The upgrade check here is in addition to the one on the test device, which cannot reach the local server.
- A real-account failure can be the service's own outage or an expired sign-in. Run it again; for a sign-in,
  ask the owner to repeat `real-services.sh sign-in`. If it still fails, tell the owner what failed and let them
  decide. Never sign in for them.
- The real-account check touches only the `KeeForge release check` folder. It leaves one small test database there
  each run, which the owner can delete at any time.
- Google Drive is not finished, so no check covers it. When it is, add it to `CloudServiceStandIns` and
  `RealCloudServiceTests`.

Record the results under `deviceChecks.cloudDatabases`.

## Test with the published browser extension

The extension is released separately, so users will run this app with the extension the stores have now, not
with the one in this tree. The browser extension check, step 5 of
[the gates above](#wait-for-all-cloud-gates-and-local-mac-smoke), is that test: give it the packages
the stores hold, as [browser-extension.md](browser-extension.md#test-with-the-latest-release-of-the-other)
describes. It is `gates.browserExtension` in the manifest, and a failure blocks the candidate. Build and submit
no extension package here.

## Verify all three artifacts, assign the App Store builds, and distribute when approved

1. Find both processed builds in App Store Connect under TestFlight for marketing version
   `{version}`. Their numbers may differ from `repoBuild` and from each other because Xcode Cloud
   assigns platform-specific numbers. Match each build to the `rc/{version}-b{repoBuild}` tag and
   SHA, then record `iosTestFlightBuild` and `macTestFlightBuild` in the manifest. Verify export
   compliance on each actual platform record; do not assume the plist declaration resolves every
   legal or documentation question (see [channel notes](shared.md#channel-notes)). When adding a build to an external group, choose
   its platform explicitly: the picker can default to iOS even in the Mac group. Match the
   platform's manifest `buildID` as well as its version and build number, which may be identical
   across iOS and macOS.
2. Obtain/export the exact MAS `.app` from the accepted Xcode Cloud archive without rebuilding,
   or, for a [locally uploaded Mac build](#mac-app-store-build-when-the-xcode-cloud-archive-fails),
   use the app inside the package exported from that same archive.
   Stay in App Store Connect's built-in browser; do not use `curl` or an API download. If the
   artifact anchor's ordinary click or download capture produces no file, open its exact DOM `href`
   in a fresh built-in-browser tab. `net::ERR_ABORTED` can occur when navigation becomes a download;
   it is not proof of a completed download. Before accepting it, verify the new file's name, byte
   size, and SHA-256 on disk, then
   close any temporary `about:blank` tabs.
   Keep the exported app in `$CANDIDATE/mas/` and run the artifact check on that exact app:
   ```bash
   ci_scripts/verify_mac_artifact.sh --channel mas --app "$CANDIDATE/mas/KeeForge.app" \
     --architectures arm64,x86_64 --expect-version {version} --expect-build {macTestFlightBuild} \
     > "$CANDIDATE/evidence/mas-verify.log" 2>&1
   ```
   Do not substitute an embedded archive app: the exact exported package can have its own build
   number. The expected architecture set is the
   universal `arm64,x86_64`; a different set requires an explicit product decision recorded in the
   manifest before continuing.
3. Run the direct archive/export from the same clean RC SHA under the global Xcode lock. It restores
   the App Store project before returning success and publishes `export-ready.json` only after that
   restoration is clean. Then finalize that exact checkpoint without the Xcode lock; finalization
   never regenerates or rebuilds the app, so an Apple wait or Keychain signing prompt cannot block
   other Xcode work. Follow the [owner-readiness preflight](shared.md#candidate-owner-readiness) if `sign_update` requests Keychain
   authentication:
   ```bash
   scripts/with-repo-lock.sh xcode -- \
     ci_scripts/build_mac_direct.sh --archive-export --rc-tag rc/{version}-b{repoBuild} \
     > "$CANDIDATE/evidence/direct-archive-export.log" 2>&1
   ci_scripts/build_mac_direct.sh --finalize --rc-tag rc/{version}-b{repoBuild} \
     > "$CANDIDATE/evidence/direct-finalize.log" 2>&1
   ```
   Run `--finalize` directly in a session that can reach the login keychain, not under `timeout`
   or another wrapper that detaches it: notarization and Sparkle signing read keychain items, and a
   detached or locked keychain fails the notary profile check.
   Both phases write to `$CANDIDATE/direct/` by default, in the main checkout even when the build
   runs from a release worktree. The finalize phase captures the validated checkpoint's tag/SHA/tree before notarizing, so its
   final metadata stays bound to that RC through Apple and Keychain waits. It also verifies canonical
   paths and the exported-app digest. Verify its direct `CFBundleVersion` equals the repo build and run the
   same fail-closed check on its exact exported app:
   ```bash
   ci_scripts/verify_mac_artifact.sh --channel direct --app "$CANDIDATE/direct/export/KeeForge.app" \
     --architectures arm64,x86_64 --expect-version {version} --expect-build {repoBuild} \
     > "$CANDIDATE/evidence/direct-verify.log" 2>&1
   ```
   Both artifact checks must pass before any external distribution or direct-artifact staging.
   Then run `ci_scripts/release_direct_artifact.sh stage` into `$CANDIDATE/appcast/`
   ([stage command](direct-distribution.md#stage-candidate-time)) to generate a complete unpublished appcast
   while preserving older items and recording the base-feed hash. Do not run `handoff` until [production publication](../../ship-release/SKILL.md#release-the-approved-channels-and-verify-production)'s
   post-approval go decision.
   Before distributing either beta, add all three verified artifact identity records under
   `artifacts` in the candidate manifest. Each accepted/adjudicated gate and artifact must carry
   the RC commit/tree; bind iOS and MAS TestFlight build IDs to their platform records. The direct
   record must be the generated metadata for its exact ZIP, including matching hash, size,
   notarization, and Sparkle attributes. Then validate the complete distribution evidence:
   ```bash
   ci_scripts/candidate_manifest.py validate \
     --manifest "$CANDIDATE/manifest.json" --mode distribute
   ```
4. Write platform-specific **What to Test** notes for each build. These are the only text each
   tester group sees, and are the steering channel for the soak. Always include:
   - What changed in this build, in user terms.
   - **"Test against a copy of your database, not your primary vault."** A TestFlight build shares
     the production bundle ID and container, so testers are running an unreviewed candidate
     against their real KDBX files.
   - Any area you specifically want exercised.

   Save each platform's exact text as `$CANDIDATE/notes/what-to-test-ios.txt` and
   `what-to-test-macos.txt`.
   The shared iOS/macOS public TestFlight link is `https://testflight.apple.com/join/mPAT4f1a`; record
   its enabled state in the manifest instead of treating the link itself as distribution evidence.
5. If this is the **first build of this marketing version/platform**, submit it for Beta App Review
   when the user has already authorized that named candidate submission; otherwise obtain a
   confirmation at this action. Later builds of the same version normally skip it. Do not announce a ship
   date until this clears. Until it does, the published public link shows
   *"This beta isn't accepting any new testers right now"* to everyone arriving from `README.md`
   or keeforge.com — expected, and another reason not to announce early.
6. Assign **both** App Store builds to the shared **KeeForge Test** external TestFlight group immediately
   after step 5 — or immediately after the notes for a later build that skips Beta App Review. Do
   this even when the review state is `READY_FOR_BETA_SUBMISSION`, `WAITING_FOR_REVIEW`, or
   `IN_REVIEW`; do not wait for `APPROVED`. Assign the exact iOS and macOS build IDs to that same
   group; verify each build’s platform and RC identity rather than relying on matching visible
   version/build numbers. This early association is intentional: App Store Connect
   keeps an unapproved build unavailable to external testers, then makes the already-associated
   build available after approval without a later manual add that can be forgotten.

   When the user has already authorized distribution of that named candidate, the authorization
   covers these group assignments; otherwise obtain confirmation immediately before the first
   group mutation. Do not treat beta authorization as production go or a legal declaration. Read
   the shared group’s build relationship back and record the same `groupID` with each platform’s
   distinct `buildID`, review state, and `groupAssignmentTimestamp` in the manifest. The shared public
   link is permanently enabled, so once approved, distribution reaches every tester accumulated from
   earlier releases, not just people
   who opted into this one. Also assign the same exact Mac build to the closed **KeeForge Mac Test**
   legacy cohort while it has existing testers; preserve its disabled public link and record that
   additional group assignment. See [configured groups](xcode-cloud-setup.md#configured-state).
7. Track group assignment separately from actual distribution. A pending build's
   `groupAssignmentTimestamp` is **not** its soak start: leave `distributionTimestamp` unset until
   App Store Connect reports that the exact associated build is externally available (for example,
   `externalBuildState` is `IN_BETA_TESTING`). Record that observed distribution timestamp for each
   platform; its soak clock starts there, not at assignment, review submission, or branch cut. The
   direct artifact has no TestFlight metrics and is tested separately in [soak guidance](soak.md#candidate-soak).
