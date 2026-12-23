# KeeForge browser extension

Fills logins and verification codes in Chrome-family browsers and Firefox from the KeeForge Mac app, suggests strong passwords for sign-up forms, and offers new logins to the app to save. It talks only to the app on the same Mac, through the app's native-messaging host, and makes no network requests.

It is a Manifest V3 extension in plain JavaScript, with no packages, bundler or remote code. It needs Chrome 133+ (WebCrypto X25519) or Firefox 140+ (built-in data-collection consent).

| | Store listing | Extension ID |
| --- | --- | --- |
| Chrome | [Chrome Web Store](https://chromewebstore.google.com/detail/jlnelpagadpmiinbcoiiakneicmdplda) | `jlnelpagadpmiinbcoiiakneicmdplda` |
| Firefox | [Firefox Add-ons](https://addons.mozilla.org/firefox/addon/keeforge/) | `browser-extension@keeforge.com` |

## Read next

- [AGENTS.md](AGENTS.md): the rules a change must keep.
- [DESIGN.md](DESIGN.md): how pairing, field discovery, the menu, filling and saving work, and why.
- [TESTING.md](TESTING.md): what each check covers, the mock host, the end-to-end drivers and the manual walkthrough.
- [docs/browser-bridge-protocol.md](../docs/browser-bridge-protocol.md): the wire contract with the app. The app's side is in [KeeForgeMac/SECURITY.md](../KeeForgeMac/SECURITY.md#browser-bridge).
- [Browser extension releases](../.agents/skills/prepare-release/references/browser-extension.md): packaging and submitting to the stores.

## Build and load

You need Python 3 and Node 22 or newer.

```bash
tools/build.sh
```

This writes `build/chrome.zip`, `build/firefox.zip` and an unpacked copy of each, stamped with `MARKETING_VERSION` from `../project.yml`. `tools/build.sh 1` stamps an extension-only release instead, such as 1.24.0.1.

- **Chrome:** open `chrome://extensions`, turn on Developer mode, choose Load unpacked and select this directory. Its manifest `key` gives the copy a fixed ID, `pihelgeaeflnpjjdajbdmfmcpgeoefbf`, which debug builds of KeeForge allow. `build/chrome` has no key, so Chrome gives it another ID that the app does not allow.
- **Firefox:** open `about:debugging#/runtime/this-firefox`, choose Load Temporary Add-on and select `build/firefox/manifest.json`.

Then, in a debug build of KeeForge, turn on Settings ▸ Browsers, set up the browser there, and pair from the extension. To work without the app, use the [mock host](TESTING.md#mock-host).

Release builds of KeeForge allow only the Chrome Web Store ID. Nobody holds the private half of the development key, so it cannot sign a package.

## Test

```bash
env -u NODE_USE_SYSTEM_CA node --test
```

runs the Node tests in seconds.

```bash
tools/ci.sh
```

runs everything the `browser-extension` CI job does, in about two and a half minutes: the Node tests, the package checks, and real headless Chrome and Firefox. Run it before handing off a change. [TESTING.md](TESTING.md) says what each stage covers and what still needs checking by hand.

## Layout

| Path | Holds |
| --- | --- |
| `manifest.json` | The source manifest; `tools/build.sh` derives one per browser |
| `src/background.js` | Target selection, menu sessions, filling, saving, and the extension's message API |
| `src/connection.js`, `protocol.js`, `crypto.js`, `keystore.js` | Native port, wire format, session crypto, pairing record |
| `src/content.js` | Field discovery, the key button and the menu's frame |
| `src/fill.js` | The probe and fill function injected into pages |
| `src/popup.js`, `pair.js`, `inline.js`, `rows.js` | Toolbar popup, pairing tab, in-field menu, and the rows popup and menu share |
| `theme.css` | Shared colours and row, button and status styles |
| `images/`, `_locales/` | Artwork and the nine shipped languages |
| `test/`, `tools/` | Tests, checks and build scripts; never packaged |

After changing `fillDocument` in `src/fill.js`, update its copy in the content script with `env -u NODE_USE_SYSTEM_CA node tools/sync-content.mjs`. After changing `images/icon.svg` (48 and 128 px) or `images/icon-16.svg` (16 and 32 px), re-render the PNGs with `env -u NODE_USE_SYSTEM_CA node tools/render-icons.mjs` and commit them.
