# Browser extension releases

The extension and the app are released separately, each with its own version number: the extension's is in
`BrowserExtension/manifest.json`. Neither release includes, waits for or triggers the other. Whenever
either one is released, it is [tested with the latest release of the other](#test-with-the-latest-release-of-the-other).
The extension ships through two stores:

| Store | Listing | Package |
| --- | --- | --- |
| Chrome Web Store | <https://chromewebstore.google.com/detail/jlnelpagadpmiinbcoiiakneicmdplda> | `chrome.zip` |
| Firefox Add-ons (AMO) | <https://addons.mozilla.org/firefox/addon/keeforge/> | `firefox.zip` |

## Rules

- **Submit only recorded packages,** built from a pushed commit on `main`, with the `browser-extension` CI
  job green on that commit.
- **Never reuse a version.** A store does not accept a published version number again. Until 2.0.0 the
  extension used the app's version, so older listings show 1.24.x.
- **Neither waits for the other.** A store review that is late or rejected does not delay the app, and an
  app review does not delay the extension. Only a failed test together holds back the release under test.
- **Everyone updates at different times.** The new extension must work with the released app and the
  previous one, and a new app with the published extension. Features are negotiated through the app's
  `hello`, never by comparing versions; check this whenever `docs/browser-bridge-protocol.md` changed.
  A feature that needs both sides stays hidden until the other side is released.
- **Each submission is a public release.** Get the owner's confirmation right before each one, naming
  the store and version. The owner signs in to the dashboards; never handle those credentials.

## Test with the latest release of the other

The test is `scripts/extension-check/run.py`, in a disposable VM: for Chrome, Firefox and Brave it sets the browser
up from KeeForge, pairs, and fills a login. It takes the app build and the extension packages separately and writes both
versions to `summary.json`; its command is [step 5 of the candidate gates](candidate.md#wait-for-all-cloud-gates-and-local-mac-smoke).
"Latest release" means what users can install when the test runs, so look it up each time.

**Releasing the app: use the published extension.** Look up the public version in each store and its package in
the `extension/*/release.json` that records its publication, and put those `chrome.zip` and `firefox.zip` in one folder for
`--extension-packages`. If a store's version has no recorded package, use the newest recorded publication and say in
`--extension-source` that this store's own version was not tested. The result is `gates.browserExtension` in the
candidate's manifest.

**Releasing the extension: use the released app.** That is the newest `v*` tag.

1. Create a detached worktree at `v{appVersion}`. The app's own code stays as it is there.
2. From the extension's build commit, restore the extension and the tests that drive it:
   ```bash
   git checkout {build-commit} -- BrowserExtension KeeForgeMacUITests KeeForgeUITests KeeForgeTests \
     TourUITests TestFixtures scripts ci_scripts project.yml
   ```
3. Set `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml` back to the tag's values, and check
   that nothing else in the app's targets differs from the tag. Run `xcodegen generate`. Never commit this mix.
4. Build it for testing, run the check with the packages to submit, and confirm the version and build of the app that ran.
5. Also run the `ext` item of the [release tour](candidate.md#automated-release-tour), in Chrome and Firefox, and
   `KeeForgeMacUITests/MacBrowserExtensionUITests` there. They cover what the check does not: verification codes, suggested
   passwords, saving a login, the locked state and the toolbar popup.

A case can fail here only because of a setup bug the released app already has, such as Firefox without a Mozilla folder in
1.24. That is no failure of the extension, but name the bug and the app version that fixes it. Record the results in the extension's `release.json`. If a new app version is released before the extension is
submitted, run the tests again with it.

Both give a development-signed build of released code and an unpacked extension, not the shipped binary or the store's
copy. Only the store copy check [after publication](#verify-and-record) covers the real pair.

A failure blocks the release under test. Fix that side, because users already have the other one.

## Check popular sites

Run `check.mjs` on the 50 sites of `sites.json` before each extension release. It takes about 20 minutes,
never submits a form, and opens browser windows, so use a Mac where they disturb neither a person nor a
running UI test. The reference is the last published extension:

```bash
RELEASES="$(ci_scripts/release_dir.sh)/extension"
OUT="$RELEASES/{extensionVersion}"
REFERENCE="$(mktemp -d)"
for browser in chrome firefox; do
  unzip -q "$RELEASES/{publishedVersion}/$browser.zip" -d "$REFERENCE/$browser"
done
mkdir -p "$OUT/evidence"
BrowserExtension/tools/build.sh
env -u NODE_USE_SYSTEM_CA node BrowserExtension/tools/site-sweep/check.mjs --out "$OUT/evidence/site-check" \
  --reference "$REFERENCE" --previous "$RELEASES/{publishedVersion}/evidence/site-check/report.json"
```

Exit code 3 means that `report.md` needs reading:

- **Broken by the extension:** blocks the release until it is fixed.
- **Site changed or unclear:** the published extension has the problem too, or nobody knows yet. Tell the
  owner, who decides whether it waits.
- **Not checked:** never report it as passed. Never answer or work around a bot check.

If the shipped files change afterwards, run it again. `BrowserExtension/TESTING.md` has the details.

## Decide whether to submit

Judge each store separately, against the commit of the package it last published:
`stores.{chrome,firefox}.commitSHA` in the newest `extension/*/release.json` under
`$(ci_scripts/release_dir.sh)` that records a publication there. If none does, submit.

```bash
git diff {published-commit} HEAD -- \
  BrowserExtension/src BrowserExtension/_locales BrowserExtension/images \
  BrowserExtension/manifest.json BrowserExtension/tools/build.sh \
  ':(glob)BrowserExtension/*.html' ':(glob)BrowserExtension/*.css'
```

If nothing but the version differs, there is nothing to submit. If only `build.sh` differs, compare the
built packages. Otherwise every change in the diff must be meant for this release.

## Build and record

1. If the manifest's version was already submitted to either store, raise it: the last number for fixes,
   the middle one for features, the first for a change users must act on. Commit and push.
2. Run `BrowserExtension/tools/ci.sh`, and the test
   [with the latest released app](#test-with-the-latest-release-of-the-other).
3. Run the [check on popular sites](#check-popular-sites).
4. If permissions, hosts, or data flows changed, draft the new store answers now (below) and get the
   owner's approval. A new permission can make browsers ask every user again, so say so.
5. Build from a clean checkout of the pushed commit:
   ```bash
   OUT="$(ci_scripts/release_dir.sh)/extension/{extensionVersion}"
   mkdir -p "$OUT/evidence"
   { BrowserExtension/tools/build.sh \
     && env -u NODE_USE_SYSTEM_CA node BrowserExtension/tools/check-build.mjs; } \
     > "$OUT/evidence/extension-build.log" 2>&1 \
     && cp BrowserExtension/build/chrome.zip BrowserExtension/build/firefox.zip "$OUT/" \
     && (cd "$OUT" && shasum -a 256 chrome.zip firefox.zip > SHA256SUMS)
   ```
6. Record in `$OUT/release.json`: `version`, `commitSHA`, `sourceTree`, both SHA-256 values, the check
   results, the app version tested against, and each store's decision (`submit` or `not needed`) under
   `stores`.

If the shipped files change before submission, rebuild. Once a version is submitted, a change needs a new
version.

## Submit

Verify the packages with `shasum -a 256 -c SHA256SUMS` in `$OUT` first, and that the app they were tested with
is still the latest release.

1. **Chrome Web Store:** upload `chrome.zip` as a new package and submit it for review.
2. **Firefox Add-ons:** upload `firefox.zip` as a new listed version. If it asks about source
   code, answer by its current rules: the shipped files are the repository's own, unminified, and
   `tools/build.sh` only copies them and rewrites `manifest.json`. Give the commit and that script.
3. In both dashboards, compare the listing text, screenshots, permission justifications and privacy
   answers with what the extension does now. They must say that it handles user names and passwords,
   sends the current site's origin to the local KeeForge app, and can hand over a submitted login for
   KeeForge to save; and that it makes no network requests. Agree with
   <https://keeforge.com/privacy> and `data_collection_permissions` in the manifest.

If a store rejects the package, record the reason. A listing problem is fixed in the dashboard. A code
problem is fixed in the repository and released as a new version. Never edit a package by hand.

## Verify and record

- Check that each public listing shows the new version. For Firefox:
  ```bash
  curl -fsS 'https://addons.mozilla.org/api/v5/addons/addon/browser-extension@keeforge.com/' \
    | python3 -c 'import json,sys; v=json.load(sys.stdin)["current_version"]; print(v["version"], v["file"]["status"])'
  ```
- Install each store copy in a fresh browser profile, pair it with the released Mac app, and fill one
  login from a test database. Only this checks the store's own signing and extension ID against a
  release build.
- Record in `release.json`, per store: `commitSHA`, submission and publication times, review state, and the
  check above. The next release's decision reads this.

Until a store publishes, say so when reporting the release: its users still have the old extension, and app
releases are still tested with that one.
