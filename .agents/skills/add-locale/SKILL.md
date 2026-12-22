---
name: add-locale
description: >
  Add a shipped language to KeeForge across the app catalogs, browser extension, tests, docs and
  the keeforge.com website. Use when asked to add or finish a new locale. Not for translating new
  strings into languages that already ship, or for App Store listing languages (publish-app-store-version).
---

# Add a locale

A locale ships only when all of this is done, in this repo and the website's:

- All four catalogs are translated, with the AutoFill keys matching the app's. `xcodegen generate`
  adds the locale to `knownRegions` from the catalogs.
- `BrowserExtension/_locales/` has the locale with every key, and `BrowserExtension/test/locales.test.js`
  lists it. Both use Chrome's codes (`zh_TW`), which `git grep zh-Hant` misses.
- `shippedTranslationLocales` in `LocalizationTests.swift` and every shipped-locale list in the docs
  name it; `git grep zh-Hant` finds them.
- `docs/i18n/glossary.md` has a column and a conventions row for it.
- `docs/i18n/` has `README.<locale>.md` and `CONTRIBUTING.<locale>.md`, and the language switcher row in
  the root files and every translation links them.
- `ci_scripts/appstore_captions.json`, `ci_scripts/appstore_creative.json` and `LOCALES` in
  `ci_scripts/make_appstore_screenshots.py` have it, so store art can be drawn.
- The separate `keeforge.com` repo ships the locale in the same release, following "Adding a locale" in
  its README: pages, routing, Feedback Worker, and tests.
- `CHANGELOG.md` notes the locale.

App Store listing locales are a separate owner decision (`publish-app-store-version`).

Finish with `LocalizationTests`, `ci_scripts/check.sh`, and `scripts/render-views.sh` for the new
language to catch truncated text.
