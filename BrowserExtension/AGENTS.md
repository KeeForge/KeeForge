# Browser extension

Owns the Manifest V3 extension for Chrome and Firefox: its UI, field discovery and filling, protocol client, pairing storage, locales, packaging, mock host and Node tests. [DESIGN.md](DESIGN.md) explains the behaviour behind these rules; update it when that behaviour changes.

## Code and permissions

- Plain JavaScript and WebCrypto only: no packages, bundler or remote code. Content scripts are classic, self-contained scripts; extension pages and the background use ES modules.
- Never add a permission or host without need; the Chrome Web Store rejects unused ones. `test/manifest.test.js` pins the exact manifest. Change Firefox's `data_collection_permissions` with any new data flow.
- Only `inline.html` is web accessible, with dynamic URLs on Chrome. The popup and pairing pages must stay off that list.
- The extension's version lives in `manifest.json` and is independent of the app's `MARKETING_VERSION`. Raise it only when preparing a store release. Compatibility goes through the app's `hello`, never through version numbers.
- Keep platform assumptions out of code and copy: the extension depends only on sections 1–8 of `docs/browser-bridge-protocol.md`. Change that doc in the same commit as the wire contract.
- A change in origin handling, here or in the app, updates `../TestFixtures/browser-bridge/origins.json` or the difference list in `test/origin-fixtures.test.js` in the same commit.

## Page isolation

- Discovery sends no background or native request before a trusted click on the key button or on the browser's KeeForge context-menu item. The one exception is a trusted `submit` of a form with a filled password (Saving below).
- Icons never reflect database state, matches or counts. Never alter a field's attributes, styles, padding or wrappers.
- Credential lists render only in extension contexts. Never send metadata, counts or credentials to page scripts or the content script's UI. The menu frame never posts to the page, and its size does not depend on its contents.
- Keep the UI host zero-sized with fixed-position children, inside the fields' top-layer element when there is one. An orphaned copy removes its UI.
- `content.js` holds a test-checked copy of the `images/key.svg` path, because a page-visible extension image URL would expose the extension.
- Cap the inputs examined and the buttons drawn. Traverse only open shadow roots. No host, observer or timer on a document without inputs, and no perpetual animation-frame loop or poll except while a menu is open or a submitted login awaits its outcome.
- Register capture listeners at `document_start`, before any page script.

## Origins and targets

- Origins come only from browser sender data and independent tab and frame inspection. Refuse opaque origins and insecure non-loopback HTTP, except a local network host in the toolbar popup (`localHTTP` in `src/protocol.js`). When Firefox gives no `sender.origin`, check `sender.url` against the inspected document.
- Fill only the chosen frame, after an in-frame origin check, and only for a current popup selection or inline session. Never choose a child frame the user has not touched, and never trust script focus.
- On local network HTTP, every fill needs the user's answer to the popup's question, or their earlier choice there not to be asked again, and the background refuses a fill without the popup's mark of either. Only Fill Anyway may save that choice, and the popup shows it on every list for these pages so that it can be undone. The menu, suggestions and saving stay refused there, and so does a target frame whose origin differs from the tab's. Reach these pages through `activeTab` only, never a host permission.
- Every selection creates an unpredictable per-document pin. Verify it at selection, matching, after credential release and inside filling, as well as `documentId` where available.
- A lost pin reruns selection before showing rows. Never retry a credential action automatically.

## Menu sessions

- A session belongs to one browser-supplied tab, frame, document and origin, and one unpredictable token. A new one replaces the tab's previous one, and closing revokes it. Popup selection closes the menu before replacing the pin.
- Authenticate every menu call by extension ID, exact inline-page URL, tab and token. The first inline document to call owns the session; a call from another closes it.
- Actions require trusted events, a visible document, and 300 ms since opening, since the rows last changed, and of unbroken full visibility (one pixel of tolerance). Require visibility v2's `isVisible` where it exists. One click fills in every browser, by owner decision, although Firefox has no v2.
- Keep the menu frame off screen until its field has been still for a moment, then place it once, at the drawn box around the input: beside it if the viewport has room, else below or above; it never follows the field. That box may be an ancestor only slightly larger than the input, never a form or a group of fields. Never show it over the point of the opening click if the field has moved since, nor over a cursor moved during the wait if the card was carried more than 24 px, nor anywhere but on the card those rules judged: a transform added after the click draws the frame elsewhere. When a transformed ancestor displaces the host, show the host in the top layer rather than correcting coordinates, because a dialog would still clip the card. Undo inherited CSS `zoom` on the host, so that every length we set is a viewport pixel. Close it when it, or once placed its field, moves by more than a pixel, the viewport or URL changes, its host is restyled, or its frame loads a second document. A top-level inline page is inert.
- Inside the menu, refuse mouse and pen clicks until the pointer has moved 8 px there, unless the content script saw it outside the placed card (never from a child frame, which its parent can move). If the cursor was out of sight (in a child frame or another window) while the page carried the card over 24 px, refuse until it is seen outside. The menu asks the background before each such click. A touch contact counts if it began in the settled menu; an empty pointer type (keyboard, assistive technology) needs only the usual gates.
- Accept a right-click fill only against the background's grant: same tab, frame, origin and kind, used once within 10 seconds.
- Opening or clicking the menu with the mouse must not take focus from the field. Only keyboard use moves focus into the frame, and never onto a row: the user picks one with an arrow key or Tab.
- Do not recreate identical rows or disturb keyboard focus on each poll.

## Filling

- Never submit a form. Passwords go only into password inputs. Before each write, recheck the input's type, visibility, connection and owner document; a failure stops further writes and reports not filled.
- A code-only fill rejects a reply with a user name or password, and a login fill rejects a code. A user-name step injects only the user name.
- Inline filling keeps the original field reference and refuses a removed field or a changed kind.
- Probe, fill and discovery share one function body, `fillDocument`. After changing it, run `node tools/sync-content.mjs`; the build and tests reject drift. Read ancestor DOM members through the element prototypes, because a form's named controls shadow its own properties.
- Keep the visibility checks conservative: refusing a visible field is better than filling a hidden one.

## Suggesting and saving

- Offer Suggest a strong password only when the app's `hello` lists `generate`; an app without it closes the connection on the request. The password goes only into the form's new-password fields, never a current one.
- Count a `submit` only within 1 second of the user's own trusted click on that form's button or Enter in one of its fields, since page script raises trusted submits too. Never read another form or frame, a change-of-password form, or a value that fails `savableValue`.
- Check the sender against the inspected document. When the page has already navigated, tell the documents apart by `documentId`, never by frame ID alone, and use the browser's sender record.
- Send `save` only after the outcome and only when the app lists it: a typed password after success, a generated one either way. Never start the native host for an unpaired profile.

## Secrets

- Never retain credentials or generated passwords after injection, keep a submitted login past its outcome or 15 seconds, cache matches between openings, or log site, vault or secret data.
- Keep the client private key non-extractable in IndexedDB. Discard session state on a protocol error. Serialize inbound and outbound crypto independently.

## UI

- `theme.css` owns shared colours, rows, buttons and status styles; popup, menu and pairing styles own only layout. Popup and menu share `src/rows.js`. Keep the `body` font reset in `inline.css`: Chrome's extension stylesheet sets it to 75%.
- Render entry metadata through `textContent`, and keep native button keyboard behaviour.
- After changing `images/icon.svg` or `images/icon-16.svg`, run `tools/render-icons.mjs` and commit the PNGs.

## Tests

- Run `tools/ci.sh` before handing off; [TESTING.md](TESTING.md) maps its stages. Changes to the menu, content script, manifest or CSP must pass `inline-chrome`, `inline-aim` and `firefox`: Node tests do not establish real-browser behaviour.
- Each release also sets up, pairs and fills in real Chrome, Firefox and Brave, in a disposable VM and never in CI: `../scripts/extension-check/run.py`, described in `../KeeForgeMacUITests/AGENTS.md`.
- Keep browser discovery and shared Chrome helpers in `tools/chrome-cdp.mjs`, driver code in `tools/e2e-driver.mjs`, and the drivers' command list in TESTING.md. Keep the tools `ci.sh` runs free of macOS-only paths.
- Browser launchers must close Chrome's stdio pipes after it exits: its crash handler and updater inherit stderr and outlive it, which hangs Node.
- The end-to-end tools never return a password, only its length and SHA-256, and write native-host manifests only to a temporary profile, or restore what they replaced.

## See also

- [README.md](README.md): build, load and layout
- [DESIGN.md](DESIGN.md): how it works and why
- [TESTING.md](TESTING.md): checks, mock host, drivers and the manual walkthrough
- [Browser extension releases](../.agents/skills/prepare-release/references/browser-extension.md)
- [Bridge protocol](../docs/browser-bridge-protocol.md) and [threat model](../docs/threat-model.md)
