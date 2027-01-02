# Testing the extension

`tools/ci.sh` is the whole automated suite and the `browser-extension` CI job. It runs against `tools/mock-host.mjs`, not the app; the bridge to the signed app is covered by Mac UI tests on the owner's test Mac.

## Checks

| Stage | What it runs |
| --- | --- |
| `versions` | Node 22 or newer, Chrome and Firefox are present |
| `node-tests` | `node --test`; fails if any test is skipped or none ran |
| `sync-content` | The content script's copy of `fillDocument` matches `src/fill.js` |
| `build` | `build.sh` twice, with identical archives |
| `check-build` | Each zip holds exactly the shipped files with the source's bytes, the right version, no development key, and every file it references |
| `icons` | The committed PNGs match the SVGs (at most 0.1% of pixels may differ by more than 8 levels) |
| `fill-chrome` | `browser-check.mjs`: fill and probe against `test/pages/` in real Chrome |
| `inline-chrome` | `inline-browser-check.mjs`: the shipped extension with the mock host, below |
| `inline-aim` | `inline-browser-check.mjs --aim`: pages that try to bring the menu under the cursor, and taps |
| `ui-chrome` | `screenshot-ui.mjs`: every popup, pairing and in-page menu state, below |
| `firefox` | `firefox-check.mjs`: buttons, menu embedding and page isolation in real Firefox |

Independent stages run in parallel; `inline-chrome` and `inline-aim` run one after the other because their timing is the most load-sensitive. `CI_SERIAL=1` runs them one by one, and `tools/ci.sh build inline-chrome firefox` runs only the named stages. Logs and screenshots go to `$CI_OUT` (default `build/ci/`).

`tools/chrome-cdp.mjs` finds the browsers for every tool: Chromium apps in `/Applications` and `~/Applications`, then Chrome for Testing caches, then `PATH`. `CHROME` or `FIREFOX` is used exactly as given, with no fallback. `EXTENSION_DIR` points a check at another extension directory, as `ci.sh` does with the built output. Run single tools as `env -u NODE_USE_SYSTEM_CA node tools/<name>.mjs`.

### Node tests

They use fakes and establish nothing about a real browser. `test/vectors.json` is written by the Swift tests; never edit it from JavaScript work. `test/origin-fixtures.test.js` runs the app's origin cases from `../TestFixtures/browser-bridge/origins.json` and lists each case where the extension deliberately differs.

### Inline check

Loads the shipped manifest in headless Chrome over the debugging pipe, registers the mock host in a temporary profile, serves `test/pages` over loopback HTTP and HTTPS, and drives everything with trusted input. It covers:

- which fields get a button, where it sits, and its colour;
- no background or native traffic before the first click, and untrusted clicks ignored;
- every menu state, with refresh after pairing, unlocking and launching;
- login, code-only, user-name-only and right-click fills;
- suggesting a password, and when a submitted login is or is not offered for saving;
- covered, faded, moved and reloaded menus refusing or closing;
- the password step after a first step (`two-steps.html`), which no live check reaches because it would have to submit a form;
- local copies of the IMDb and Zillow forms (`copy-*.html`), whose live pages show the site sweep a bot check. A copy does not notice when the site changes;
- what a page can frame, fetch or overhear;
- the real toolbar popup at 340 px, and overflow, clipping and contrast in each menu state.

Menu actions wait until the menu itself has been fully visible, with its rows unchanged, for 400 ms, and never less than 700 ms, because a click within 300 ms of a change is refused by design. A second click is allowed at most twice per run and printed, so a menu that refuses settled clicks still fails. Checks that need the page to move during the menu's wait (`REST.limitMs` in `content.js`) time that move in the page and set the scene up again if it came too late, up to eight times; `taskpolicy -b node tools/inline-browser-check.mjs` imitates a slow CI Mac. `SHOTS=<dir>` saves light and dark screenshots.

### UI screenshots

`screenshot-ui.mjs [output-directory]` captures the real popup, pairing and in-page menu pages with stubbed replies, in light and dark and in every language, to `build/screenshots/` by default. It asserts that nothing overflows or clips and that text has at least 4.5:1 contrast (`layout-probe.mjs`). `menu-<locale>-<scheme>.png` shows every menu state at the size `content.js` sets; there it also asserts that no message needs scrolling, that buttons are whole and at least 28 px, that focus rings are not clipped, and how many logins are in view. The menu runs in a temporary copy of the extension whose CSP lets an extension page frame it. It does not compare pixels, because every browser or font update would break reference images. Look at the images before claiming a visual check.

### Firefox check

Installs `build/firefox` over WebDriver BiDi. Firefox reads native-host manifests only from the real per-user folder, so this check covers no pairing or filling; the release tour and the release's browser extension check do.

## Against the app

`KeeForgeMacUITests` and `TourUITests/Mac` run on the owner's test Mac, never in CI. They start these tools through `tools/e2e-client-launcher.sh`, which take one JSON command per line on stdin and answer with one JSON line each.

| Tool | Used by | Drives |
| --- | --- | --- |
| `e2e-client.mjs --host <path>` | `MacBrowserBridgeUITests`, `MacSiteSweepUITests` | The extension's `Connection` against the real host, under Node |
| `site-sweep/sweep.mjs --browser chrome\|firefox --out <dir> --serve --host <path>` | `MacSiteSweepUITests` | The built extension on live login pages, below |
| `e2e-browser.mjs --host <path> [--browser <path>] [--domain <name>] [--installed-manifest]` | `MacBrowserExtensionUITests`, `MacExtensionReleaseUITests`, release tour | The extension in headless Chrome or Brave |
| `e2e-firefox.mjs` | `MacExtensionReleaseUITests`, release tour | The same in Firefox, except `popup` |

- **Commands** (`e2e-browser.mjs`, with an `id`; replies are `{id, done, result}` or `{id, done: false, error, message}`): `probeHost`, `start`, `openLogin`, `clickKey {field}`, `keyboardOpen {field}`, `menuState`, `waitMenu {state, title?, timeout?}`, `menuPair`, `waitPaired`, `menuUnlock`, `menuFill {title}`, `menuSuggest`, `typeInto {field, text}`, `clickButton {button}`, `fields`, `clearFields`, `closeMenu`, `popup`, `screenshot`, `quit`. `fields` reports passwords only as length and SHA-256.
- **Commands of `e2e-client.mjs`** beyond connecting and pairing: `request {type, fields}` sends one protocol request, `menu {entries}` returns the groups the menu and popup make of a `matches` reply, and `build-extension` runs `build.sh`, because the sweep loads `build/chrome`, which is not in the source tree the tests are built from.
- **Menu states:** `unpaired`, `locked`, `app-unavailable`, `empty`, `error`, `loading`, `logins`.
- **Browser:** `--browser` or `KEEFORGE_E2E_BROWSER`, else the search above. With none, `start` fails with `browser-missing`; install one with `npx @puppeteer/browsers install chrome@stable --path ~/Library/Caches/KeeForge-E2E`.
- **Isolation:** the browser and host get only a browser's minimal environment. Chrome's native-host manifest goes in the temporary profile; `--installed-manifest` uses the one KeeForge installed instead, for the release's browser extension check. Firefox's must go in `~/Library/Application Support/Mozilla/NativeMessagingHosts`, so without that flag the driver restores the one it found. The page is served as `https://<domain>` (default `alpha.example.com`) from a loopback port with a throwaway certificate.
- **Without the app:** point `--host` at an executable wrapper of `tools/mock-host.mjs --control <dir>`.

These runs use a five-minute authentication grace period, so they prove release inside it, not the owner prompt.

## Site sweep

`site-sweep/sweep.mjs` opens the built extension on live login pages in headless Chrome or Firefox and records which steps work: finding the fields, placing the key, the menu, its logins and the fill. It never submits a form or answers a bot check, and it fills with the browser offline. It is run by hand, never in CI, and its results change with the sites. Run `tools/build.sh` first.

- `node tools/site-sweep/sweep.mjs --browser chrome --out <dir> [--sites a,b]` visits the sites in `sites.json` with a mock host that serves `entries.json`. `<dir>` gets `results.jsonl` and screenshots; keep it in the main checkout's `scratch/`.
- `--window` opens ordinary browser windows. Use it for any result that counts: many sites refuse a headless browser outright. The Mac's screen may be locked, but someone must be logged in.
- `--browser brave` needs Brave (`BRAVE` or `/Applications`). Brave reads native hosts from Chrome's own folder, so the run borrows that manifest and puts it back.
- `--host <path>` uses the real host. Someone must then press Allow in the app, and `entries.json` must describe its open databases. `--serve` takes commands on stdin, as `MacSiteSweepUITests` does.
- A site that fails is a lead, not a test. Reproduce the cause as a page in `test/pages/` with a check in the suite above. The [spec](../docs/specs/2026-12-22-extension-site-sweep.md) has the design.

### Check before each release

`site-sweep/check.mjs` runs the sweep in ordinary windows over the same 50 sites for every browser, all browsers at once, and says what needs attention. It takes about 20 minutes. It runs before each extension release, not on a schedule; the [release steps](../.agents/skills/prepare-release/references/browser-extension.md#check-popular-sites) say how.

- `node tools/site-sweep/check.mjs --out <new dir> --reference <builds> [--browsers chrome,firefox,brave] [--previous <report.json>]`. `<builds>` is the `build/` folder of an extension known to work, such as the last release.
- A site that fails is visited again, then with the reference build. If only the new build fails, the extension broke it; if both fail, the site changed. Exit code 3 means that `report.md` needs reading.
- A site that shows a bot check or does not load is not checked, never passed. It is reported when that happens twice in a row (`--previous`).
- `unchecked` in `sites.json` names the sites a browser does not visit, and why: no bot check is answered or worked around. Try them now and then with `--all`.
- After changing `sites.json`, run `make-databases.mjs` (`../TestFixtures/README.md`).

## Mock host

`tools/mock-host.mjs` is a real native-messaging host backed by `test/mock-app.js`. It allows pairing by itself, serves disposable demo logins and does no network I/O. Never use it with real vault data.

| Option | Effect |
| --- | --- |
| `--decline`, `--busy`, `--pending` | Pairing is declined, busy, or never answered |
| `--locked` | Matches and credentials answer `locked`, as the app does with no database unlocked |
| `--partly-locked` | Rows plus a locked database |
| `--empty`, `--mixed` | No logins, or several databases with exact and possible matches |
| `--hold-credential` | A credential request waits until it times out |
| `--unavailable` | The app is not running until `launch` |
| `--control <dir>` | Keeps pairings in `identity.json`, reads `state.json` (`available`, `scenario`, `credentialDelay`) on every frame so a test can change state live, and logs every request to `log.jsonl` |

Without `--control`, pairings last only as long as the host process. `unlock` is acknowledged but unlocks nothing.

To use it in your own browser, write an executable wrapper with absolute paths to Node and `tools/mock-host.mjs`, then save this as `com.keevault.browser.json` in `~/Library/Application Support/Google/Chrome/NativeMessagingHosts/` or `~/Library/Application Support/Mozilla/NativeMessagingHosts/`. This replaces the registration KeeForge's own Settings ▸ Browsers writes, so set the browser up there again afterwards.

```json
{
  "name": "com.keevault.browser",
  "description": "KeeForge development mock",
  "path": "/absolute/path/to/mock-wrapper",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://YOUR_UNPACKED_CHROME_ID/"]
}
```

For Firefox, replace `allowed_origins` with `"allowed_extensions": ["browser-extension@keeforge.com"]`.

## Owner browser walkthrough

Still checked only by hand: the Touch ID or password prompt on screen, registration through Settings with the browser's real profile, a verification-code fill through the app, and store-installed copies with a distribution-signed app.

Run this list in both real Chrome and Firefox, with the mock host unless an item says otherwise.

- [ ] Load both build outputs; check manifest/CSP errors, popup styling, key glyph, light/dark mode, 200% zoom, screen-reader names, focus visibility, and every locale.
- [ ] Before installing the host registration, open the popup: setup instructions appear with no ineffective setup button.
- [ ] Start the host with `--unavailable`: Open KeeForge reconnects; Pair with KeeForge opens a tab and closes the popup. Confirm browser label and a six-digit code, then success. The mock allows immediately, so the comparison-code screen may be brief.
- [ ] Re-register/restart with `--decline`, `--busy`, and `--pending`: verify declined, busy, and 120-second timeout reasons. A fresh mock process forgets clients; use the pairing tab directly or clear the extension's development IndexedDB before each new mock process.
- [ ] On an HTTPS disposable form, open the menu from the key button (and with Option+Down) in user-name, first-step, password and code fields: rows, code-only and user-name-only fills, refresh after pairing, unlock and launch, close-on-fill and focus return. With the real app, verify Touch ID through the menu, a page entering the back/forward cache and a background restart while Touch ID waits, the menu inside a modal dialog, and right-to-left pages.
- [ ] On an HTTPS disposable form, open the popup, click a login, then test Enter, Up/Down, Tab, code-only filling and Show in KeeForge. The mock supports `--mixed`, `--empty`, `--locked` and `--partly-locked` for grouping, no-logins, Unlock in KeeForge, and rows with a locked database. Like the app, `--locked` answers matches and credentials with a `locked` error (no database unlocked), and `--partly-locked` returns rows plus a `locked` count. Unlock and reveal only acknowledge; with `--control`, `state.json` switches the scenario. Verify actual window selection with the real app later.
- [ ] With `--hold-credential`, verify Confirm in KeeForge remains while the request waits and eventually times out. With the real app, verify Touch ID success/cancellation and popup behavior when the OS moves focus.
- [ ] Try autocomplete hints, multiple forms, framework-controlled inputs, hidden/disabled/read-only/off-screen inputs, and code fallback to a focused input. Values update without form submission.
- [ ] Focus inputs in top, same-origin child, and cross-origin child frames; confirm displayed origin and selected frame. Cross-origin matching frames use their own origin; inaccessible frames must fail closed. An unfocused child must never receive values.
- [ ] Navigate while a credential is pending, including same-origin reload and frame replacement; all browsers must refuse replacement. Repeat on Firefox without documentId and replace the document again between post-authentication inspection and injection.
- [ ] Stop/restart the background between selection and matches, and between matches and filling; idle for 60 seconds too. The popup must select again and show fresh rows, with no automatic credential retry. A popup with a superseded selection must not fill.
- [ ] Add text inputs with current-password autocomplete; no password may reach them. In the username input/change handler, change the selected password's type, hide/clip it, remove it or adopt it into another document. The password must stay untouched and filling must report failure.
- [ ] Test clip-path, legacy clip, CSS masks, zero-size and overflow-clipped ancestors, visibility/content-visibility, inert, closed details and shadow hosts with these styles. Probe and fill must both refuse invisible targets. Partially clipped/masked targets may be refused conservatively.
- [ ] Fill login and code fields in nested open shadow roots, focus the deepest input, and verify host/ancestor visibility checks. Closed roots must remain untouched.
- [ ] Disconnect the native port or let a request time out, then reopen the popup and use Try Again; the connection and target selection must recover. While pairing, verify polling still shows decline, busy and timeout outcomes.
- [ ] On a router or home server at `http://192.168.x.x` or `http://<name>.local`, the popup says Not encrypted and lists only logins saved for that host without `https://`. Clicking one, Enter, and the code button each ask first; Cancel and a second Enter fill nothing, and Fill Anyway fills. With Don't ask again for local devices ticked, Cancel saves nothing and Fill Anyway saves it: later fills on any local page skip the question, also after a browser restart, until the box under the list is cleared. No key button appears on the page. `http://fritz.box` and public HTTP sites stay refused.
- [ ] Browser pages, file URLs, ordinary HTTP, and pages without editable fields show a one-line reason. Loopback HTTP remains allowed by the protocol.
- [ ] Assign/test the shortcut in each browser. It opens a visible popup and never fills on its own.
