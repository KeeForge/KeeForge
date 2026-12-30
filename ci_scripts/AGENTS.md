# CI Scripts

**Scope:** scripts invoked by Xcode Cloud, GitHub Actions, XcodeGen, or the release procedure: build-config bootstrap, generation-time validators, the KDBX compatibility and performance gates, and the release tooling. Hand-run developer tooling lives in `../scripts/`.

## Rules for changing scripts here

- Keep scripts deterministic, noninteractive, and fail-closed: a check that cannot run is a failure.
- Most scripts carry an offline self-test (`--self-test`, `self-test`, `--preflight`, `--fixture`, or a `test_*.sh` beside them). Run it after a change and extend it.
- CI regenerates the project; never assume the checked-in `.xcodeproj` is current. Add new CI-time generation or dependencies to `ci_post_clone.sh`.
- `/.github/` and `/ci_scripts/` are code-owned, so a PR cannot change its own gate without owner review (`../.github/AGENTS.md`).
- When delegating a long local run to a noninteractive CLI (for example `claude -p`), keep that CLI alive until the child exits and its log and canonical result are read. Print-mode exit can kill its children, and a clean CLI exit is not a passed Xcode run. Never start a duplicate run; use fresh result paths for a recovery.
- Local Xcode runs of these scripts take the repo Xcode lock (`../scripts/with-repo-lock.sh`).

## Build configuration

- `prepare_build_config.sh` validates `BuildConfig.local.xcconfig` and stamps `BuildMetadata.xcconfig` with the git hash. With `BOOTSTRAP_LOCAL_CONFIG_FROM_ENV=1` it writes the local config from environment variables, using CI placeholders when CI supplies none.
- An archive (`CI_XCODEBUILD_ACTION=archive`, or `REQUIRE_REAL_CLOUD_KEYS=1`) fails when `DROPBOX_APP_KEY` or `ONEDRIVE_CLIENT_ID` is missing or a placeholder, so no shippable binary carries broken cloud sign-in. Elsewhere in CI the placeholders pass and the app treats them as cloud sign-in disabled.
- `ci_pre_xcodebuild.sh` repeats that validation before each `xcodebuild` action because `CI_XCODEBUILD_ACTION` is only reliably set there. Xcode Cloud workflows with an archive action must therefore carry both real values (`../.agents/skills/prepare-release/references/xcode-cloud-setup.md`).
- The Dropbox key is interpolated into the `db-$(DROPBOX_APP_KEY)` URL scheme, so its placeholder `ciplaceholderdropboxappkey` must stay alphanumeric: App Store Connect rejects underscores (ITMS-90158). `KeeForgeTests/URLSchemeFormatTests.swift` checks the built bundle.
- `Configs/BuildConfig.xcconfig` is a checked-in include. It lives in `Configs/` so XcodeGen gives it a stable group name rather than the checkout directory's.
- Google Drive is off by default. For iOS archives with `GOOGLE_DRIVE_ENABLED=YES`, a valid `GOOGLE_DRIVE_CLIENT_ID` and matching reversed redirect scheme are required. CI writes the flag and derives the scheme from the enabled client ID. Mac archives do not require Drive settings.
- Local setup: copy `BuildConfig.local.example.xcconfig` to `BuildConfig.local.xcconfig` at the repo root and set `DROPBOX_APP_KEY`. `ONEDRIVE_CLIENT_ID` is optional outside archives.

## Generation-time validators

`project.yml` runs these as XcodeGen's `postGenCommand`, so they run on every `xcodegen generate`, locally and in CI.

- `validate_architecture.py` rejects a SwiftUI or AppKit import under `KeeForge/ViewModels/`, `ObservableObject`, `@Published`, `NavigationView` and force unwraps in app code, shared AutoFill allow-lists in `project.yml` that differ between iOS and Mac, a direct `SettingsService` preference write in `SettingsView.swift`, and any reference to cloud-upload machinery (the upload queue, drainer, cloud saver or sync coordinator, live uploads, a cloud provider, or adding a cloud database) in `KDBXCompatibilityTests.swift`, which keeps the compatibility gate about the KDBX format (`../KeeForgeTests/AGENTS.md`, Compatibility matrix). It is a narrow regression guard, not a review of workflow ownership.
- `validate_cloud_test_schemes.py` enforces the partition below.
- `xcodegen generate` also runs `../scripts/release-tour/tour.py check`, which compares the release tour's checklist with its tests. The tour's own targets and schemes stay out of every `KeeForgeCloud*` scheme.

## Fast repository checks

`check.sh` runs every check that needs no Xcode build, in parallel: the validators above, `validate_agent_docs.py` (only links after "See also" in an `AGENTS.md`), string catalog order, plists, DCO sign-off on commits not yet on `origin/main`, the offline script tests, the extension's Node tests, and `actionlint` when installed. The `repo-checks` job runs the same script on Linux, so a new check must work there or use `mac_check`, which skips it; `repo-checks-mac` runs the script on a Mac when `ci_scripts/` or `scripts/` change. Keep it under 30 seconds so it stays usable before every push; put slower checks in CI only.

## RC test partition

On each `rc/*` tag, `ios-rc-tests` runs three schemes: `KeeForgeCloudUnitTests`, `KeeForgeCloudUIA`, and `KeeForgeCloudUIB`. The ordinary `KeeForge` scheme still contains both full suites.

- UI A selects whole classes in `project.yml` (the `cloudUIGroupA` anchor). UI B skips exactly that list through the same anchor, so B is the complement and a new UI class runs in B with no edit.
- The validator rejects a gap, an overlap, a stale class name, a filtered or skipped unit target, a test plan, and any parallel target. Both UI groups stay serial.
- Unit tests have their own scheme so a UI task retry does not repeat them.
- Rebalance by moving class names in the A list when measured durations for the two UI groups drift apart. Never list a class in B.
- `KeeForgeUITestCase` sets a 300-second execution allowance. `ios-rc-tests` enables test timeouts; pass `-test-timeouts-enabled YES` locally to enforce it.

The Xcode Cloud archive workflow is described in `../.agents/skills/prepare-release/references/xcode-cloud-setup.md`.

## KDBX Compatibility Gate

`run_kdbx_compatibility_gate.sh` proves that databases KeeForge writes open correctly in another KeePass implementation. It runs `KDBXCompatibilityTests`, exports every `.kdbx` the suite wrote, and verifies each one with KeePassXC's `keepassxc-cli`. A failure there must be a format problem, so the class holds format tests only; cloud and AutoFill save flows live in their own suites.

**When it is required:** before every release candidate, once per platform, and both runs must pass before any external distribution. No CI runs it, because neither GitHub runners nor Xcode Cloud install KeePassXC, so the owner runs it on the designated test machine, or locally as a fallback. Also run it when a change touches the compatibility matrix (see `../KeeForge/AGENTS.md`).

**How to run it:** install KeePassXC, or set `KEEPASSXC_CLI=/path/to/keepassxc-cli`. Run under the Xcode lock.

```bash
ci_scripts/run_kdbx_compatibility_gate.sh                                  # iOS
KDBX_COMPAT_SCHEME=KeeForgeMac ci_scripts/run_kdbx_compatibility_gate.sh   # macOS
```

- The iOS run uses `KeeForgeTests` on the `iPhone 18 Pro` simulator (override with `KDBX_COMPAT_DESTINATION`). The Mac run uses `KeeForgeMacTests`, which compiles the same sources, on `platform=macOS`.
- `--verify-only` skips `xcodebuild` and checks an existing `KDBX_COMPAT_RESULT_BUNDLE`, for a runner that ran `KDBXCompatibilityTests` itself and then calls the script in this mode.
- Each run deletes its result bundle and attachments directory first (`--verify-only` keeps the bundle). Set distinct `KDBX_COMPAT_RESULT_BUNDLE` and `KDBX_COMPAT_ATTACHMENTS_DIR` paths per platform to keep both sets of evidence. The release form of the command, with logs, is in `../.agents/skills/prepare-release/references/candidate.md`.

**What it checks, per artifact:**

- `search` and `ls` for the expected search terms and group paths.
- `attachment-export` plus a SHA-256 comparison for expected attachments.
- `show -s -a Password` for expected passwords. This is the protected-value check: search and listing read only plaintext XML, so a self-consistent but non-conforming protected stream would otherwise pass.
- `export -f xml` for custom fields (values, protection flags, removals, exact history count) and for expiry (`Expires` and `ExpiryTime`). Fields containing carriage returns are also compared against raw `show -a` output, because XML parsing normalizes them.
- `show -t` for TOTP: KeePassXC must generate the code an independent RFC 6238 implementation in the script computes. Codes for the windows just before and after the call are both accepted, so a period rollover cannot flake it.

**Invariants:**

- The suite attaches each scenario's bytes on the way past its own assertions. Do not add a separate artifact-only test; it would repeat the Argon2 work.
- Exported attachment names are mangled, so the script maps them back through xcresulttool's `manifest.json` (`suggestedHumanReadableName` to `exportedFileName`). That mapping is load-bearing.
- Manifest fragments are found by content (a JSON object with an `artifacts` key), merged, and deduplicated by artifact id. Zero fragments, conflicting copies of an id, or an id in `expectedArtifactIDs` that no method emitted all fail the gate.
- An artifact whose manifest entry has no `password` is keyed by its key file alone and is opened with `--no-password`; an empty password is a different key. An entry with neither fails the gate.
- Zero TOTP, custom-field, or expiry checks fails the gate even when everything else passed, so a lost expectation table cannot pass silently.

The artifact set is declared in `KeeForgeTests/Support/KDBXCompatibilitySupport.swift` (`artifactDescriptors`) and emitted by `KeeForgeTests/KDBXCompatibilityTests.swift`. `../KeeForgeTests/AGENTS.md` says how to add one.

## Performance Gate

`run_perf_gate.sh` builds and runs `../scripts/perf/benchmark.sh` in release and `perf_gate.py` judges the result against `../docs/performance-budgets.json`, so a slowdown in opening or saving blocks a candidate. It prints a markdown summary and exits 0 (passed), 1 (regression) or 2 (could not run). About half a minute on an M4.

**When it is required:** before every release candidate, on the same source tree as the KDBX gates, recorded as `gates.perf` in the candidate manifest (`candidate_manifest.py` requires it; there is no owner exception). The owner runs it on the baseline machine, an otherwise idle Mac; it needs no Xcode lock. The `perf-gate` job of `../.github/workflows/tests.yml` also runs it on each `rc/*` tag, where only the absolute budgets apply; that job is not the manifest gate.

```bash
ci_scripts/run_perf_gate.sh --candidate {version}-b{repoBuild}   # evidence/perf-gate.*
ci_scripts/run_perf_gate.sh                                      # scratch/perf-gate/<time>
ci_scripts/run_perf_gate.sh --record-baseline                    # update this machine's baseline
ci_scripts/run_perf_gate.sh --self-test
```

**Invariants:**

- Each tracked phase has an absolute budget, enforced on every machine, and a baseline per machine class (CPU and core layout, not memory size). A phase fails when it exceeds its budget, or when it is more than `regressionLimit` (25%) and `noiseFloorMs` slower than its machine class's baseline. On a machine class with no baseline only the absolute budgets apply, and the summary says so.
- A failed attempt reruns once (`--attempts`), and each phase is judged on its fastest median, so only a slowdown that reproduces fails. Never raise the attempt count to get a pass.
- A tracked phase missing from the results fails the gate; a malformed budgets file or results from mixed machines stop it with exit 2. Neither passes.
- The summary records the commit and the source tree, uncommitted changes included, which must equal the candidate commit's `HEAD^{tree}`.
- Evidence is never overwritten: a rerun in the same directory writes `perf-gate-2.*`.
- Budgets and baselines change only in a reviewed commit that says why: re-record a baseline after a deliberate speed-up or an accepted cost, or when the baseline machine changes. `--record-baseline` refuses results over the absolute budgets. `../docs/performance.md` keeps the matching numbers.

## Other scripts

Only the scripts whose names do not explain them. Usage is in each script's header.

- `ci_post_clone.sh`, `ci_pre_xcodebuild.sh`: Xcode Cloud hooks. Post-clone installs XcodeGen, prepares the build config, and generates the project.
- `affected_tests.py`: picks the unit tests a pull request runs (`../.github/AGENTS.md`, "Affected tests"). A path it does not know selects every test, so a new top-level folder needs a rule only to save time. `--self-test` covers it.
- `validate_xcresult_summary.py`: the CI verdict. It requires `result=Passed`, zero failures, and at least one executed test in a fresh `.xcresult` summary. `xcodebuild` exit 65 is tolerated only after that check. Fixtures: `test_validate_xcresult_summary.sh`.
- `restore_pre_ui_state.sh`: backs up (`--backup`) and restores the Mac App Group and defaults around the local Mac UI smoke. With neither flag it only inspects; restoring needs `--execute --confirm RESTORE_PRE_UI_STATE`. Fixtures: `test_restore_pre_ui_state.sh`.
- `release_dir.sh`: prints the main checkout's `build/releases` directory, or one version's or candidate's directory under it, from any worktree. Release scripts and skills take their artifact locations from it. `--self-test` covers it.
- `build_mac_direct.sh`, `verify_mac_artifact.sh`, `verify_sparkle_ed25519.swift`, `release_direct_artifact.sh`, `generate_appcast.py`: the Developer ID direct-download channel only; the Mac App Store build never goes through `build_mac_direct.sh`.
- `make_appstore_screenshots.py` and `make_store_creative.py`: the App Store art, drawn with the shared kit in `store_art.py` (fonts pinned and fetched into `build/fonts/`, palette, devices, cards cut from captures). The listing is six frames on iPhone 6.9", iPad 13" and Mac, one set per shipped locale, headlined from `appstore_captions.json` (Mac frames also take a subline; the last frame lists features other KeePass apps sell separately, never with a price); the header and search-results art read `appstore_creative.json`. A new shipped locale needs copy in both files and an entry in the script's `LOCALES`. A listing is never partial: a missing capture, a card not found in its capture, or copy that does not fit fails before anything is written, and `--self-test` covers layout and those failures. `--capture` runs the iPhone capture on a local simulator; capture iPad and Mac with `studio-test`. The script header gives the capture classes and commands.
- `make_app_preview.py`: the iPhone app preview, cut from a `--record-video` run of the store capture. Each scene ends on that run's screenshot, found by matching frames, so cuts survive timing changes; the recording plays on the indigo field under a headline per scene from `appstore_preview.json` (one entry per scene for each locale).

## Browser relay artifact boundary

Both Mac channels embed a separately signed, hardened bare executable at `Contents/MacOS/keeforge-browser-host`. `verify_mac_artifact.sh` requires exactly sandbox=true and the signing-team-prefixed browser app group, the app signed by the same team with exactly that browser group among its own app groups, requires the version and build in the tool's embedded `__TEXT,__info_plist` section (every slice) to equal the app's, and includes the tool in architecture and test-hook checks. The direct build's nested hardening enumeration includes this tool before notarization. `test_verify_mac_artifact.sh` exercises the host gate with synthetic signatures and entitlement plists, and the version check with small Mach-O binaries it compiles with `clang`; it does not establish export or notarization behavior.

## Release procedures

Release steps live with the release skills, under `../.agents/skills/prepare-release/references/`:

- `shared.md`: candidate identity, where release artifacts live, the manifest, required gates, and the invariants.
- `candidate.md`: build number (`next_repo_build.sh`), both KDBX gate runs, the performance gate, RC tag and manifest (`candidate_manifest.py`), the Xcode Cloud run and uploads (`xcode_cloud_check.py`), hosted gates, Mac smoke, the browser extension check, and beta distribution.
- `browser-extension.md`: when the browser extension needs a store update, and how to build, record, submit and verify its packages.
- `direct-distribution.md`: the direct-build safety contract, artifact verification, appcast stage/handoff/publish, the manual Sparkle rehearsal, and ZIP extraction verification.

Elsewhere:

- [`contributor-testing.md`](contributor-testing.md): signed contributor builds through the separate **Contributor Testing** Xcode Cloud workflow.
- `../KeeForgeMac/README.md`: why the Mac ships two channels from two XcodeGen specs.
