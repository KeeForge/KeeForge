# Shared release contract

Releases run on one dedicated `release/{major}.{minor}` branch. Each candidate produces three
artifacts from one commit: an iOS App Store/TestFlight build, a Mac App Store/TestFlight build,
and a notarized direct-download Mac build. Archives/uploads may be automatic, but the two App Store
builds are moved manually to the shared **KeeForge Test** external TestFlight group only after every required
gate is accepted; the direct build is staged and soaked separately. Ship only those exact artifacts.

## Release principles

The goal is a stable release in users' hands, not a completed procedure. The steps in these skills
are the tools for that goal; when one does not fit the situation, say why and do what serves the
goal, recording the evidence in the manifest.

- **Judge every failure by user impact.** A red gate matters because it may reach users. Classify it
  (regression from this candidate, pre-existing, environment-only, flaky) with evidence, as
  [gate-adjudication.md](gate-adjudication.md) describes, and block only on what can harm users or
  their data. Never accept a failure you have not explained.
- **Real devices find what simulators miss.** Simulators, the Mac and CI share none of a device's
  container paths, file protection or entitlements. Every candidate gets the
  [real-device check](candidate.md#real-device-check) before external distribution.
- **Automate the manual test list.** Testers and the owner should only check what cannot be driven:
  run the [release tour](candidate.md#automated-release-tour) and hand over only the remainder.
- **Find the cause before changing the toolchain.** When a bug appears with a new Xcode or OS,
  check whether the shipped build shows it on the same OS before pinning a toolchain or adding a
  workaround; an OS runtime bug needs a code change, not an older Xcode.
- **Batch fixes; respin for users, not for tests.** Each respin costs hours of gates and restarts
  the soak. A fix that only affects test environments rides with the next candidate that is built
  anyway.
- **Check what others already found.** Before fixing a failure, look for open issues and pull
  requests that touch the same code; a contributor may have the fix.
- **Owner time is the scarcest resource.** Prepare decisions with evidence and a recommendation,
  ask once, and keep going on everything the decision does not block.

## Test execution model

The full unit suites and hosted UI suites run on **GitHub Actions**; **Xcode Cloud** archives and
uploads the iOS App Store build, and the Mac App Store build where its archive succeeds (otherwise
see [the local Mac App Store upload](candidate.md#mac-app-store-build-when-the-xcode-cloud-archive-fails)).
`KeeForgeMacUITests/MacSmokeUITests` runs in a disposable macOS VM on the designated test machine,
or locally on an unlocked login session as a fallback. Do not run the full hosted suites locally up
front. The focused What's New preview capture below is allowed before committing release content.
Run other focused XCTest reproductions only when a cloud test fails — see
[gate-adjudication.md](gate-adjudication.md). Every UI test run outside the designated test
machine's runner gets a hard command deadline (`timeout`) so an unanswered prompt cannot hang it.

## Release-content preview before commit

Before committing new or changed release content, complete both owner reviews:

1. **Exact copy:** Show the final release-content headings and paragraphs in chat, including the
   versioned changelog section and every What's New highlight's title and complete body in order.
   Include link labels and destinations, recovery instructions, and any platform-specific wording.
   Identify which items each platform will show. Preview any App Store release notes drafted in
   this step too. Obtain explicit approval of this exact copy; approval of a feature list or
   summarized proposal does not approve paragraphs written afterward.
2. **Rendered sheet:** Implement the approved copy locally, finish the shipped-locale translations,
   and set the marketing version for the preview without advancing the candidate build number.
   Capture the actual What's New sheet, including enough scrolling views to show every item and
   link. Default to an iPhone capture; honor the owner's requested device and screenshot scope.
   Label the device, OS, and physical/simulator source. Show the screenshots inline in chat and
   obtain explicit confirmation of the rendered result before committing, pushing release content,
   cutting the release branch, or tagging a candidate. A successful capture or test is not owner
   confirmation.

Local edits, project generation, focused localization/content checks, and the focused
`WhatsNewUITests` flow with screenshot attachments or native app capture are authorized preparation
for this review. Follow the repository's Xcode lock, device preference, and saved-log rules; do not
run a full UI suite just to capture this sheet. Preserve the screenshots and the approved exact
copy in `{version}/content/` under the [release artifact directory](#where-release-artifacts-live)
so the eventual commit can be checked against them.

If displayed copy, order, links, or layout changes after approval, repeat the affected text and
screenshot reviews. Reuse prior approval only for unchanged content and rendering; an ordinary
build-number-only respin does not require another content review. If the release has no What's New
sheet, explicitly confirm that omission alongside the exact release copy rather than creating an
empty sheet or requiring nonexistent screenshots. These approvals cover release content only;
beta distribution and production publication retain their separate authorization boundaries.

## Candidate owner readiness

Before starting a candidate, plan the owner-operated prerequisites while the owner is available:

- Run `automationmodetool` with no arguments. If it says enabling Automation Mode requires user
  authentication, schedule the [candidate gates](candidate.md#wait-for-all-cloud-gates-and-local-mac-smoke) smoke while the owner is present; the runner prompts then and
  times out unanswered.
- Confirm whether the login Keychain access used by Sparkle `sign_update` during [artifact verification and beta distribution](candidate.md#verify-all-three-artifacts-assign-the-app-store-builds-and-distribute-when-approved) finalization
  needs owner authentication. Sign only the candidate's exact ZIP, and schedule finalization while
  the owner can approve that prompt. A respin creates a new ZIP and may need fresh Keychain approval.
- Check that the simulator runtime matching each hosted UI gate's exact iOS version and build is
  installed before declaring local reproduction unavailable. Preserve the `simctl list runtimes`
  output. A CLI `xcodebuild -downloadPlatform` catalog miss is not conclusive: use one native
  Xcode **Settings → Components → Other Installed Platforms → Add Platforms** catalog check before
  stopping. If that catalog offers the runtime, download and install it there, then verify the
  exact version/build with `simctl` before creating or using a simulator. Preserve the catalog and
  post-install diagnostics. Do not turn this into broad download or test retries.

Never disable authentication, broaden Keychain ACLs, or change security policy to bypass either
prompt. Never treat a smoke run that executed zero tests as a pass: it is an infrastructure failure.
Routine authorized test runs need no separate owner approval step.

## Where release artifacts live

Everything a later release step needs is kept in the main checkout's gitignored `build/releases/`.
`scratch/` is temporary working space that may be emptied at any time, and a linked release
worktree is just as disposable: nothing needed later may exist only in either. Resolve the paths
with `ci_scripts/release_dir.sh`, which prints the main checkout's location from any worktree:

```bash
VERSION_DIR="$(ci_scripts/release_dir.sh {version})"             # build/releases/{version}
CANDIDATE="$(ci_scripts/release_dir.sh {version}-b{repoBuild})"  # build/releases/{version}/b{repoBuild}
mkdir -p "$VERSION_DIR/content" "$CANDIDATE"/{appcast,evidence,notes}
```

The later command blocks use `$VERSION_DIR` and `$CANDIDATE` as set here.

| Path under `build/releases/` | Holds |
| --- | --- |
| `{version}/content/` | The approved release copy and What's New screenshots; respins reuse them |
| `{version}/b{repoBuild}/manifest.json` | The candidate manifest |
| `{version}/b{repoBuild}/direct/` | `build_mac_direct.sh` output: the archive and its dSYMs, the exported app, `KeeForge-{version}-b{repoBuild}.zip`, `direct-artifact.json`, and the notarization and Sparkle signature records |
| `{version}/b{repoBuild}/appcast/` | `base-appcast.xml` (the production feed the stage was built from), the staged `appcast.xml` and `staged-appcast.json`, and later the draft, public-URL, and live-feed verification records |
| `{version}/b{repoBuild}/mas/` | The exact exported Mac App Store app |
| `{version}/b{repoBuild}/evidence/` | The log, result bundle, or verifier output of every gate, reproduction, and artifact check the manifest cites |
| `{version}/b{repoBuild}/notes/` | Each platform's What to Test text |

- Name evidence after what produced it (`kdbx-gate-ios.log`, `kdbx-gate-ios.xcresult`,
  `mac-smoke.xcresult`, `direct-finalize.log`). A rerun gets a numeric suffix; never overwrite
  evidence a recorded verdict cites.
- Record evidence in the manifest as a path relative to the candidate directory
  (`evidence/kdbx-gate-ios.log`) or as a URL. `artifacts.direct` is the exception: it is the
  generated `direct-artifact.json`, whose paths are absolute.
- Copy evidence produced on another machine, such as a CI Mac, into `evidence/` instead of citing a
  path on that machine.
- A respin gets its own `b{repoBuild}` directory. Never reuse or edit a previous candidate's.
- Only temporary state belongs in `scratch/`: the Mac smoke's pre-UI-state backup, script fixtures,
  and exploratory runs that no verdict cites.
- Remove a superseded candidate's directory only after the version has shipped.

## Shared release state and manifest

The release handoff is one state record, not a single build number:

`{version, repoBuild, rcTag, commitSHA, iosTestFlightBuild, macTestFlightBuild, directCFBundleVersion}`.

`repoBuild` is the globally monotonic `CURRENT_PROJECT_VERSION` in `project.yml`; it increases for
every minor, major, patch, and respin candidate and is identical on `KeeForge`,
`KeeForgeAutoFill`, `KeeForgeMac`, `KeeForgeMacAutoFill`, and `KeeForgeBrowserHost` (the
`keeforge-browser-host` tool embedded in both Mac channels). It is never reset for a new marketing
version. The direct build's `CFBundleVersion` is this repo build. Set `repoBuild` from the
product-wide **Next Build Number** shown in App Store Connect under Xcode Cloud settings, after
verifying that it does not trail the repository floor. Xcode Cloud may still assign separate,
platform-specific TestFlight build numbers; record both and match each back to the RC tag and SHA
rather than assuming the uploaded records match the preflight value.

During a release, record the state in the candidate's `manifest.json`
([release artifact directory](#where-release-artifacts-live)).
That path is gitignored and is working state, not a secret store. The manifest must contain only
non-secret evidence: `schemaVersion`, `version`, `repoBuild`, `rcTag`, `commitSHA`, `sourceTree`,
the App Store Connect build-number preflight, both platform build numbers/version records,
distribution timestamps and soak metrics, all gate verdicts/URLs or log paths, direct zip
filename/URL/SHA-256, Sparkle signature attributes, notarization ID, archive/symbol locations,
review states, release timestamps, and accepted soak exceptions. Never put passwords, tokens,
App Store Connect credentials, private signing keys, keychain profiles, or cloud secret values in
it or in logs. At ship time preserve the completed non-secret manifest with the release evidence
(for example, GitHub Release notes/asset or the team's secure release archive); the local copy is
not the long-term record.

A passed gate records its verdict and a log, URL, or result bundle. An adjudicated gate is only an
XCTest result: record `failureKind: "xctest"`, the failed test names, exact local reproductions, and
structured evidence. Infrastructure, archive, signing, and upload failures cannot be accepted by
adjudication. Any gate `commitSHA` or `sourceTree` recorded in the manifest must match the candidate.
Keep `platforms.*.reviewState` for beta state and add `platforms.*.appStoreReviewState` only for the
production code-approval state. A ship record also needs an accepted soak verdict with observed
metrics/evidence, or a documented owner-accepted exception.

## The four invariants

Violating any of these invalidates the release. They outrank convenience at every step, and
unlike the soak targets in [soak guidance](soak.md#candidate-soak) they are not judgement calls.

1. **Ship exactly what was soaked.** Select the iOS and Mac App Store builds from TestFlight and
   publish the staged direct zip; never re-archive or substitute a newer build after soaking.
2. **Every candidate has one globally increasing repo build and one immutable RC tag.** All five
   product targets carry that repo build. Xcode Cloud's iOS and Mac TestFlight numbers may differ
   from it and from each other, so the manifest maps all three artifacts to the same SHA.
3. **All gates are accepted before external distribution.** Accept the Xcode Cloud archive verdict, the
   macOS, iPhone, and iPad GitHub Actions verdicts, both KDBX gates, the performance gate, and the
   local Mac smoke suite; green or explicitly adjudicated per [gate-adjudication.md](gate-adjudication.md). Before
   external distribution or direct-artifact staging, both exact exported Mac apps must also pass
   `ci_scripts/verify_mac_artifact.sh` with universal `arm64,x86_64`, unless an explicit product
   decision records a different architecture set.
4. **Tags are immutable and `v{version}` is post-approval evidence.** Never delete, move, or
   force-push an `rc/*` tag. Create `v{version}` only after both App Store submissions have code
   approval and the final go decision; it triggers no build.

## Channel notes

- The macOS targets ship in lockstep with iOS: all five product targets carry the same
  `MARKETING_VERSION` and globally monotonic `CURRENT_PROJECT_VERSION`, bumped together in [release branch cut](new-release.md#commit-the-release-content-to-main-then-cut-the-branch)/[build-number selection](candidate.md#set-the-candidate-build-number)
  and every respin/patch.
- **One release branch covers both platforms.** `release/{major}.{minor}` is not per-platform, and
  neither is `rc/{version}-b{repoBuild}`: one candidate tag fires `tests.yml` and the
  Xcode Cloud RC workflow together, and the build they all test is
  the build both platforms ship. Splitting the branch would mean splitting the version numbers,
  which is the thing lockstep exists to prevent. A platform-specific fix still goes onto the shared
  release branch and respins one candidate for both.
- The two platforms diverge only at App Store Connect, which keeps a **separate version record,
  build, screenshot set, and review submission per platform**. Shipping is therefore not done when
  iOS is submitted; see the `publish-app-store-version` skill.
- The KDBX compatibility gate runs **per platform**: `KeeForgeTests` on an iOS simulator, then
  `KDBX_COMPAT_SCHEME=KeeForgeMac` for `KeeForgeMacTests` on macOS, as
  [documented](candidate.md#regenerate-and-run-the-kdbx-gates). Both must pass before
  external distribution, alongside every cloud verdict and local Mac smoke.
- The Mac ships through **two channels**. The Mac App Store build is the default
  (`xcodegen generate`) and is archived like the iOS app. The notarized
  Developer ID build is produced by `ci_scripts/build_mac_direct.sh`, which
  regenerates from the `project-direct.yml` overlay spec, archives, exports,
  restores the App Store project under the global Xcode lock, and then finalizes
  the checkpoint without that lock. It refuses to submit anything that is unsandboxed or carries a
  `com.apple.security.cs.*` exception, notarizes, staples, and emits the appcast
  zip and writes a non-secret `direct-artifact.json` handoff record into the candidate's `direct/`
  directory. Run it **after** the App Store build is cut, from the same commit, so both channels
  ship identical code. Obtain/export the exact
  MAS app from the accepted Xcode Cloud archive without rebuilding, and run
  `ci_scripts/verify_mac_artifact.sh` on both exact exported apps with `--architectures arm64,x86_64`
  before external distribution or direct-artifact staging. A different architecture set requires
  an explicit product decision recorded in the manifest. Only after both checks pass, use
  `ci_scripts/release_direct_artifact.sh stage` to preserve older appcast items. After both App Store
  submissions have code approval and the final go decision, create `v{version}` and use that
  companion's `handoff` command: it verifies both local and origin tags resolve to the artifact SHA,
  creates a draft GitHub Release (or safely resumes the exact expected draft), uploads only an
  absent asset, and verifies the draft asset via the GitHub API. Manually/explicitly publish the
  already-verified draft release in GitHub (no script invocation), then run the unauthenticated
  `verify-public-url`; only its evidence permits the explicit `publish-appcast`
  compare-and-swap against the staged base feed. Publication is atomic and fails on a concurrent
  feed change.
  `build_mac_direct.sh` verifies the final ZIP's saved Sparkle signature against the exported app's
  embedded `SUPublicEDKey` before it writes `direct-artifact.json`; the check is Keychain-free and
  can be re-run with `ci_scripts/verify_sparkle_ed25519.swift APP ZIP SIGNATURE_FILE`.
  If archive/export restoration fails, preserve its pending checkpoint and output; it is not
  eligible for finalization or an automatic rebuild. If a direct build stops after notarization or signing, preserve its candidate output, exact ZIP,
  `notarization.json`, and `sparkle-signature.txt`; inspect and complete metadata/handoff manually.
  Do not re-run the full build into that directory.
- `KeeForgeMacUITests` cannot run on a headless runner — it needs an unlocked, active login session
  — so the Mac smoke suite stays a **local** pre-release step. The `macos-unit-tests` job of
  `.github/workflows/tests.yml` covers the Mac unit suite on each `rc/*` tag.
- The browser extension (`BrowserExtension/`) is not a release channel yet. Its `tools/build.sh`
  stamps the manifest with the single `MARKETING_VERSION` in `project.yml` and writes Chrome and
  Firefox archives under the ignored `BrowserExtension/build/`. The `browser-extension` CI job is
  not a candidate-manifest gate, and `MacBrowserBridgeUITests` and `MacBrowserExtensionUITests`
  are available on the owner's test Mac but are not release gates; making any of them a gate is an
  owner decision. No release step publishes the archives. The Chrome Web Store item exists as an
  unpublished draft (ID `jlnelpagadpmiinbcoiiakneicmdplda`, which release builds of the Mac app allow in
  `BrowserHost/BrowserBridgeIdentifiers.swift`); no Firefox Add-ons listing exists. Publishing
  either store listing is an owner decision; raise it at the release-content review before any
  copy announces the extension, and do not publish the Chrome item before a release that allows
  its ID.
- `ITSAppUsesNonExemptEncryption=false` is declared in both `KeeForge/Info.plist` and
  `KeeForgeMac/Info.plist`; ASC may resolve the build declaration from metadata, but the actual
  platform record must be verified. Any separate legal/documentation question remains independent
  and requires exact-question review plus action-time owner confirmation. If the app's cryptography
  changes materially, revisit the declaration rather than assuming it still applies.
