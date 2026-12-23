# Browser extension releases

The extension has its own version, in `BrowserExtension/manifest.json`, and ships through two stores. It
can be released with the app or on its own; the steps are the same.

| Store | Listing | Package |
| --- | --- | --- |
| Chrome Web Store | <https://chromewebstore.google.com/detail/jlnelpagadpmiinbcoiiakneicmdplda> | `chrome.zip` |
| Firefox Add-ons (AMO) | <https://addons.mozilla.org/firefox/addon/keeforge/> | `firefox.zip` |

## Rules

- **Submit only recorded packages,** built from a pushed commit on `main` or the release branch, with the
  `browser-extension` CI job green on that commit.
- **Never reuse a version.** A store does not accept a published version number again. Until 2.0.0 the
  extension used the app's version, so older listings show 1.24.x.
- **The extension never holds back the app.** Its packages are not manifest gates, and a store review
  that is late or rejected does not delay the app channels.
- **Everyone updates at different times.** The new extension must work with the shipped app and the
  previous one, and a new app with the published extension. Features are negotiated through the app's
  `hello`, never by comparing versions; check this whenever `docs/browser-bridge-protocol.md` changed.
- **Each submission is a public release.** Get the owner's confirmation right before each one, naming
  the store and version. The owner signs in to the dashboards; never handle those credentials.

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
2. Run `BrowserExtension/tools/ci.sh`, and the `ext` item of the
   [release tour](candidate.md#automated-release-tour), which fills in Chrome and Firefox through the
   signed app: the candidate when releasing with the app, the shipped app otherwise.
3. If permissions, hosts, or data flows changed, draft the new store answers now (below) and get the
   owner's approval. A new permission can make browsers ask every user again, so say so.
4. Build from a clean checkout of the pushed commit:
   ```bash
   OUT="$(ci_scripts/release_dir.sh)/extension/{extensionVersion}"
   mkdir -p "$OUT/evidence"
   { BrowserExtension/tools/build.sh \
     && env -u NODE_USE_SYSTEM_CA node BrowserExtension/tools/check-build.mjs; } \
     > "$OUT/evidence/extension-build.log" 2>&1 \
     && cp BrowserExtension/build/chrome.zip BrowserExtension/build/firefox.zip "$OUT/" \
     && (cd "$OUT" && shasum -a 256 chrome.zip firefox.zip > SHA256SUMS)
   ```
5. Record in `$OUT/release.json`: `version`, `commitSHA`, `sourceTree`, both SHA-256 values, the check
   results, the app version tested against, and each store's decision (`submit` or `not needed`) under
   `stores`.

If the shipped files change before submission, rebuild. Once a version is submitted, a change needs a new
version.

## Submit

Verify the packages with `shasum -a 256 -c SHA256SUMS` in `$OUT` first. An extension that needs a new app
version waits for that Mac app to be live in both channels; otherwise submit when ready.

1. **Chrome Web Store:** upload `chrome.zip` as a new package and submit it for review. When it must wait
   for the app, submit while the App Store reviews run, with automatic publishing turned off, and publish
   it once the app is live. An approved submission stays publishable for 30 days, then goes back to a
   draft.
2. **Firefox Add-ons:** upload `firefox.zip` as a new listed version. AMO offers no documented way to hold
   a listed version, so when it must wait for the app, do not submit earlier. If it asks about source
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
- Install each store copy in a fresh browser profile, pair it with the shipped Mac app, and fill one
  login from a test database. Only this checks the store's own signing and extension ID against a
  release build.
- Record in `release.json`, per store: `commitSHA`, submission and publication times, review state, and the
  check above. The next release's decision reads this.

Until a store publishes, say so when reporting the release: its users still have the old extension.
