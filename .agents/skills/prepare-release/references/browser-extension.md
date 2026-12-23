# Browser extension releases

The extension ships through two stores, separately from the three app channels. Its packages come
from the RC commit and carry the app's `MARKETING_VERSION`. Between app releases, use an
[extension-only release](#extension-only-release).

| Store | Listing | Package |
| --- | --- | --- |
| Chrome Web Store | <https://chromewebstore.google.com/detail/jlnelpagadpmiinbcoiiakneicmdplda> | `chrome.zip` |
| Firefox Add-ons (AMO) | <https://addons.mozilla.org/firefox/addon/keeforge/> | `firefox.zip` |

## Rules

- **Submit only the accepted candidate's recorded packages.** Never upload a build from `main`, or an
  early build of the version. A store does not accept a published version number again, so an early
  upload leaves its users on old code until a higher version ships.
- **The extension never holds back the app.** Its packages are not manifest gates, and a store review
  that is late or rejected does not delay the app channels. The `browser-extension` CI job must pass on
  the RC commit before either package is submitted; with it red, ship the app and leave the stores.
- **Stores update people at different times.** The new extension must work with the previous Mac app,
  and the new app with the previous extension. Features are negotiated through the app's `hello`; check
  this whenever `docs/browser-bridge-protocol.md` changed.
- **Each submission is a public release.** Get the owner's confirmation right before each one, naming
  the store and version. The owner signs in to the dashboards; never handle those credentials.

## Decide whether to submit

Judge each store separately, against the commit of the package it last published. That commit is
`artifacts.browserExtension.stores.{chrome,firefox}.commitSHA` in the most recent manifest or extension-only
`release.json` that records a publication. If no manifest records one, submit.

```bash
git diff --stat {published-commit} rc/{version}-b{repoBuild} -- \
  BrowserExtension/src BrowserExtension/_locales BrowserExtension/images \
  BrowserExtension/manifest.json BrowserExtension/tools/build.sh \
  ':(glob)BrowserExtension/*.html' ':(glob)BrowserExtension/*.css'
```

If only `build.sh` differs, compare the built packages instead. No difference means nothing to submit: record `not needed` for that store and leave its listing at the
older version. The app and extension versions do not have to match.

## Candidate time: build and record

From a clean checkout of the RC tag:

```bash
CANDIDATE="$(ci_scripts/release_dir.sh {version}-b{repoBuild})"
mkdir -p "$CANDIDATE/extension" "$CANDIDATE/evidence"
{ BrowserExtension/tools/build.sh && env -u NODE_USE_SYSTEM_CA node BrowserExtension/tools/check-build.mjs; } \
  > "$CANDIDATE/evidence/extension-build.log" 2>&1
echo "exit=$?"
```

Continue only on `exit=0`:

```bash
cp BrowserExtension/build/chrome.zip BrowserExtension/build/firefox.zip "$CANDIDATE/extension/"
(cd "$CANDIDATE/extension" && shasum -a 256 chrome.zip firefox.zip | tee SHA256SUMS)
```

1. Read the `browser-extension` job of the RC tag's `tests.yml` run and record its URL and conclusion.
2. Run the `ext` item of the [release tour](candidate.md#automated-release-tour), which fills in Chrome
   and Firefox through the signed app.
3. If permissions, hosts, or data flows changed, draft the new store answers now (below) and include
   them in the [release-content preview](shared.md#release-content-preview-before-commit). A new
   permission can make browsers ask every user again, so say so.
4. Record the result in the manifest, under `artifacts.browserExtension`: `version`, `commitSHA`,
   `sourceTree`, both SHA-256 values, the CI job URL, and per store the decision (`submit` or
   `not needed`). The validator does not check this record, so read it back yourself.

A respin rebuilds both packages from its own RC commit.

## Ship time: submit

Verify the packages with `shasum -a 256 -c SHA256SUMS` in `$CANDIDATE/extension/` first.

1. **Chrome Web Store:** once the candidate is accepted for shipping, upload `chrome.zip` as a new
   package and submit it for review with automatic publishing turned off. Review can take days, so do
   this while the App Store reviews run. An approved submission stays publishable for 30 days, then
   goes back to a draft. Publish it once the Mac app is live in both channels.
2. **Firefox Add-ons:** upload `firefox.zip` as a new listed version once the Mac app is live. AMO
   offers no documented way to hold a listed version, so do not submit earlier. If it asks about source
   code, answer by its current rules: the shipped files are the repository's own, unminified, and
   `tools/build.sh` only copies them and rewrites `manifest.json`. Give the RC tag and that script.
3. In both dashboards, compare the listing text, screenshots, permission justifications and privacy
   answers with what the extension does now. They must say that it handles user names and passwords,
   sends the current site's origin to the local KeeForge app, and can hand over a submitted login for
   KeeForge to save; and that it makes no network requests. Agree with
   <https://keeforge.com/privacy> and `data_collection_permissions` in the manifest.

If a store rejects the package, record the reason. A listing problem is fixed in the dashboard. A code
problem is fixed on the release branch: respin if the version has not shipped, otherwise make an
[extension-only release](#extension-only-release). Never edit a package by hand.

## Extension-only release

Use this when a store needs new extension code and the app does not need a release. The version is the
shipped app version plus a revision, such as 1.24.0.1, which sorts below the next app version.

1. Use a clean, pushed commit whose `project.yml` still has the shipped `MARKETING_VERSION`: `main`, or
   the release branch once `main` has moved on. Run the diff [above](#decide-whether-to-submit) from
   `v{version}` to that commit; it must hold only changes meant for this release, and each must work
   with the shipped app.
2. Run `BrowserExtension/tools/ci.sh`. If the diff is not empty, also run the tour's `ext` item against
   the shipped app.
3. Build with the next unused revision, keeping the packages apart from the candidate's:
   ```bash
   OUT="$(ci_scripts/release_dir.sh {version})/extension-{revision}"
   mkdir -p "$OUT"
   BrowserExtension/tools/build.sh {revision} && env -u NODE_USE_SYSTEM_CA node BrowserExtension/tools/check-build.mjs {revision} \
     && cp BrowserExtension/build/chrome.zip BrowserExtension/build/firefox.zip "$OUT/" \
     && (cd "$OUT" && shasum -a 256 chrome.zip firefox.zip > SHA256SUMS)
   ```
4. Record `version`, `commitSHA`, `sourceTree`, both SHA-256 values, the check results and each store's
   decision in `$OUT/release.json`, with the same fields as `artifacts.browserExtension`. The next
   release's decision reads the newest of these records.
5. Submit only to the stores that need it, then [verify and record](#verify-and-record). The Mac app is
   already live, so nothing waits on it.

## Verify and record

- Check that each public listing shows the new version. For Firefox:
  ```bash
  curl -fsS 'https://addons.mozilla.org/api/v5/addons/addon/browser-extension@keeforge.com/' \
    | python3 -c 'import json,sys; v=json.load(sys.stdin)["current_version"]; print(v["version"], v["file"]["status"])'
  ```
- Install each store copy in a fresh browser profile, pair it with the shipped Mac app, and fill one
  login from a test database. Only this checks the store's own signing and extension ID against a
  release build.
- Record in the manifest (or `release.json`), per store: `commitSHA`, version, submission and publication times, review
  state, and the check above. The next release's decision reads this.

Until a store publishes, say so when reporting the release: its users still have the old extension.
