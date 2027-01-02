# How the extension works

What the extension does and why, for people changing it. The rules a change must keep are in [AGENTS.md](AGENTS.md), the wire format is in [docs/browser-bridge-protocol.md](../docs/browser-bridge-protocol.md), and accepted risks are in the [threat model](../docs/threat-model.md).

## Browser differences

One source tree builds both packages. The Firefox build drops the Chrome-only `world` and `use_dynamic_url` manifest keys; Firefox content scripts are isolated by default.

| | Chrome | Firefox |
| --- | --- | --- |
| Background | Service worker | Event page (`background.scripts`) |
| Document targeting | `documentId` | `documentId` from 153; before that, frame id plus the same token and origin checks |
| Menu visibility | IntersectionObserver v2, which sees overlays and transparency | No v2, so a covered or faded menu goes unnoticed (accepted risk) |
| Menu URL | Dynamic; the static URL cannot be framed or fetched by a page | Per-install UUID; a page that knew it could frame `inline.html`, but without a session token |

Support data: [background](https://github.com/mdn/browser-compat-data/blob/main/webextensions/manifest/background.json), [X25519](https://github.com/mdn/browser-compat-data/blob/main/api/SubtleCrypto.json), [scripting](https://github.com/mdn/browser-compat-data/blob/main/webextensions/api/scripting.json).

## Permissions

- **Host access** to all HTTPS sites and to HTTP on `localhost` and `127.0.0.1` lets the content script draw its key button in every matching frame. This is ongoing access, broader than `activeTab`, and the owner approved it for the in-field flow.
- **`activeTab`** keeps the toolbar popup working where the user limits site access, on HTTP pages of the local network, and on `http://[::1]`. That address gets no content script, because a CSP host source cannot name an IPv6 literal and the menu frame could not load.
- **`contextMenus`** adds the right-click fill items, with no install warning. **`scripting`** injects the probe and fill. **`nativeMessaging`** reaches the app.
- There is no `storage` permission: the pairing record lives in IndexedDB, and the Chrome Web Store rejects unused permissions.
- Firefox's `data_collection_permissions` declare `authenticationInfo` and `browsingActivity`, because logins and the current site's origin go to the local app.

## Connection and pairing

The background opens the native port on first use and closes it after 60 seconds without active work. Pairing and pending requests keep it open. A credential request times out after 120 seconds and any other after 10; a timeout closes the session, so a late reply is never accepted. `launchApp` also brings a running app forward, and uses a fresh connection.

Pairing opens its own tab, shows the browser label sent to KeeForge, and shows the comparison code until the app accepts or declines. Browsers that hide their identity, such as Arc and Vivaldi, may appear as Chrome.

The pairing record is one IndexedDB record. Both stored keys are non-extractable; the public half is generated extractable, so it is reimported and its bytes are kept beside it for protocol messages.

## Message API

Extension pages call `chrome.runtime.sendMessage({type, ...fields})`. The popup and pairing APIs accept only those exact page URLs, and the inline and content APIs check the sender and session. Failures are `{ok: false, error: code}`.

| Message | Result |
| --- | --- |
| `getState({reconnect?})`, `launchApp()` | `{state, reason}`; state is `host-missing`, `app-unavailable`, `unpaired`, `pairing`, `ready` or `error` |
| `startPairing({name})` | `{code}`; poll `getState` for the outcome |
| `getTarget()` | The inspected `{tabId, frameId, documentId, origin, token}` |
| `getMatches({tabId, frameId, token})` | Matching logins; the background caches none |
| `fill({tabId, frameId, token, entry, db, totp?})` | `{ok: true}` only; the credential never returns to the popup |
| `reveal({entry, db})`, `unlock({db?})` | Asks the app to show an entry or unlock |
| `openInlineMenu` | Starts a menu session for the clicked field |
| `inlineMenu({token, action, ...ids})` | One menu action: state, launchApp, pair, unlock, reveal, fill or close |

## Choosing and checking the target

The toolbar popup fills the focused frame if it has a visible editable input. The popup can take focus from the page, so otherwise it picks the frame the user last clicked or typed in, while a visible editable input is still that frame's active element, and failing that the top frame. A child frame the user has not touched is never chosen.

The origin always comes from the browser: sender data plus an independent look inside the frame. Nothing a page or UI supplies selects it. Ordinary HTTP, opaque and non-HTTP documents are refused, and frames the extension cannot reach fail closed.

**Local network HTTP.** Routers and home servers often have no HTTPS. The toolbar popup therefore also fills `http` pages on private and link-local addresses and on names under `.local`, `.home.arpa` and `.internal`. Names that public DNS could answer, such as `fritz.box`, `router.lan` or a single label, are not included; those devices work by address. The connection can be read and changed by others on the network, and the same private address is another device on another network, so the popup marks the site Not encrypted and asks before each fill, naming the login. Cancel has the focus, and the second click of a double-click on a login does not count as an answer. Don't ask again for local devices, saved only together with Fill Anyway, turns the question off for every local page in that browser profile, by owner decision; Not encrypted stays, and the login list then shows the ticked box, which brings the question back when cleared. The choice is in the extension's `localStorage`, which needs no permission. The app offers only logins saved for that host itself and ignores URLs saved with `https://`. There is no key button, menu, password suggestion or save offer, because those would need host access to these pages, and no manifest pattern can express private addresses. An app without this rule answers `bad-origin`.

Each selection stores a fresh 256-bit token on the document's isolated-world global, which page JavaScript cannot see. Token, origin and, where available, `documentId` are checked at selection, matching, after authentication and inside the injected fill, so a document that was replaced while Touch ID waited gets nothing. If the background restarts, the popup selects again before showing rows; a credential request is never retried on its own.

The extension clears its references to a credential after injection, even on failure. JavaScript strings and the browser's own message copies cannot be securely zeroed.

**No related domains.** The app matches a page only against the URLs saved in each entry; another host of the same site is shown apart, as a possible match. There is no list of different domains that belong together, by owner decision (2026-12-23): a login used on several domains needs each URL in its entry.

## Finding fields

The content script registers its capture listeners at `document_start`, before any page script, so a page cannot stop them. Everything else waits for the DOM and the first input. Until the user acts, it reads only field types, hints and layout, and contacts neither the background nor the app.

It decorates:

- password fields, including ones that are read-only until focused;
- user-name fields in a login form;
- a lone e-mail or user-name-like field in a form with no password and no other text field (a first step), unless the field, its form or a `role=search` ancestor mentions search, query, newsletter, subscribe, coupon or promo, its label says newsletter, mailing list or subscribe, the form sits in the page's `footer`, or its buttons lead only to a sign-up (Sign up, Subscribe, Join and the like, some shipped languages included);
- a lone text field that only its label or placeholder calls an e-mail or user name, in a form whose button says exactly Continue, Next, Log in or the like (some shipped languages included), or, if no button has text, on a page whose path says log in or sign in. Any other text field, text area or menu in the form rules it out, as do words such as checkout, contact, delivery or newsletter;
- verification-code fields: `autocomplete="one-time-code"`, or a text, phone or number field whose id, name, placeholder or label names a one-time, OTP, 2FA, MFA, verification, authentication or sign-in code. Card, coupon, promo, gift and postal words exclude it.

A newsletter box without those signs is decorated too, because cheap heuristics cannot tell.

Limits keep it cheap: at most 400 inputs examined at most twice a second, 20 buttons, and 100 open shadow roots observed. Geometry follows events: a mutation, scroll, resize or focus change starts a 30-frame burst, and unrelated page animation gets at most four updates a second. Fields in shadow roots attached later appear on the next mutation or when focused.

Not covered: closed shadow roots, sandboxed (opaque-origin) frames, and frames smaller than the menu (256×156 CSS px, margins included), which are left to the toolbar popup.

## The key button

Every site gets the same key glyph, whatever the pairing, database state or matches. Its colour comes from `theme.css`, chosen by the field's background luminance, never the page's text colour. The script hit-tests both ends and the middle of the key's place at the field's trailing edge and moves left of small controls already there, such as a show-password eye, and hides the key if it does not fit. Controls with `pointer-events: none` are not detected. A control the site adds only after a fill makes the key move: nothing on the page announces it beforehand, and keeping room for one in every field would misplace the key everywhere else.

One zero-sized host at the viewport origin holds a closed shadow root with fixed-position children. A viewport-sized overlay, even a transparent one, counts as covering every child frame for visibility tracking, which made menus in frames unusable. A transform on the page or on a dialog, often used to centre one, makes that element the container of our fixed children: it displaces them, and a dialog also clips them. When the host is not at the viewport's origin, it is therefore shown as a manual popover of its own, in the top layer, where no ancestor moves or clips it; an open menu closes first. CSS `zoom` on the page or a dialog is inherited even there, while the boxes the script measures are in viewport pixels, so the host carries the inverse zoom. When a modal dialog, fullscreen element or open popover holds the fields, the host moves inside it, because a modal makes everything outside it inert. After an extension update or removal, the orphaned copy removes its UI.

## The in-field menu

Clicking the key, or pressing Alt+Down (Option+Down on Mac) in the field, opens `inline.html` in a cross-origin frame inside the closed shadow root. The content script keeps the clicked field in its isolated global. The background records tab, frame, document and origin, creates the token, and replaces the tab's previous session. The first menu document to call owns the session; a call from another closes it.

**What the page can learn.** Titles, user names, matches and counts stay inside the extension frame. The frame is a fixed 280×160 CSS px card, whatever the rows or state and smaller only when the viewport is, and never posts to the page; closing goes through the background. The page can detect or remove the host, see where the button and card are, and see when the menu opens and closes. It cannot reach the shadow root, the frame's URL or its contents, and `window.frames` omits it. After a fill, the page can read the value, as with any password manager.

**Resisting clickjacking.** Actions need a trusted event, a visible document, and the menu fully visible without a break for 300 ms, 300 ms after opening and after the rows last changed. One pixel of clipping is tolerated, because sub-pixel frame offsets clip a fraction. In Chrome, an overlay with `pointer-events: none`, a transparent host and a nearly transparent page all stopped trusted clicks and Enter from filling. Firefox cannot see those, and the owner chose one-click filling there anyway.

Focus alone makes many pages move a field: a label floats, a border thickens, an error appears. The frame therefore loads far off screen, where the menu page never counts as visible and so loads no rows and accepts nothing. It is placed once, when the field's box has not changed at all for 40 ms and three frames, or after 600 ms. An animation of the field that is still pending counts as movement, because a busy browser can take longer than that to start it. Opened with the mouse, that time runs from the click, alongside the background's answer and the frame's load; opened from the keyboard, it runs from the load, because the frame then takes focus. Chrome reports visibility v2 at most every 100 ms, so the menu page starts tracking it only once the frame is on screen. A field still moving then closes the menu on its next move, as below. A waiting frame that moves or shows on screen closes too.

The wait would also let a page choose, after the click, where the card appears: moving the field could put a row under a cursor still resting on the key, ready for a second click. So the script remembers the click and the field's box as of when the key was drawn. If the card would cover that point, give or take 8 px, and the field has moved more than a pixel since, the menu closes instead of showing. A field that stayed put may have the card there, which happens only in a viewport with room neither above nor below it. A right-click fill remembers the right-click in the same way; an opening from the keyboard has no point. A cursor that moves during the wait is remembered too, only until the menu is placed or closed. It may simply be heading for the menu, so the menu closes only if the card would cover it and lies more than 24 px from where the click would have put it. A page can lay a child frame over itself after the click, where this script cannot follow the cursor. It does notice the cursor going in: that fires `pointerover` in this document without the `pointermove` that follows everywhere else, also when the frame is in a closed shadow root. From then on the position counts as unknown, as it does while the window has no focus.

The menu page therefore has a rule of its own, which the site cannot reach. Unless the mouse is known to have been elsewhere, it notes where it first sees the mouse once it is fully visible, and accepts mouse clicks only after 8 px of travel from there. A second click with a hand at rest then does nothing. Losing full visibility starts the count again.

A pen can hover, so it is held to the mouse's rules here. The content script knows that the mouse was elsewhere if the last position it saw is outside the placed card, or if it sees the mouse move outside the card later. The card never moves in the viewport after that, so the mouse has normally come in from outside, even if a tool made it jump. The exception is a popup window opened by script, which can move itself, and the card with it, under a still cursor. The script tells the background, for that session only, and the menu asks the background before it acts on a mouse click. If the position was unknown and the page carried the card more than 24 px, travel in the menu proves nothing, because the page may have aimed the card at a moving hand: the menu then refuses mouse clicks until the script has seen the mouse outside it. In a child frame the script never says that the mouse was elsewhere, because the parent page can move the frame under a still cursor; there, being seen outside only restores the 8 px rule.

A finger has no position until it touches, so its click counts if the contact began while the menu already met the 300 ms rules. A pen without hover works like a tool that makes the mouse jump: it can click at once if it opened the menu from the key in a top-level page. Enter, Space and assistive technology click with an empty pointer type and are held to those rules alone; a mouse, pen or touch never has one. What remains is a moving cursor under a card that the page carried at most 24 px: once it has travelled 8 px more, only the 300 ms delays stand in the way. A native picker or menu that the page opens over itself also hides the cursor, without a sign.

These rules judge the card's intended box. A page can draw the frame elsewhere, for example by transforming or zooming `<html>` while keeping the field in place, so the menu closes at once if the placed frame's own box is more than a pixel off.

A page could also slide a row under the cursor, so once placed the menu closes if its field or frame moves by more than a pixel, the viewport or URL changes, its host is restyled, or its frame loads a second document. A move and a click in the same animation frame remain a theoretical gap. The app's origin matching and device-owner gate still apply.

**Placement.** The menu opens beside the field as the user sees it, level with its top and 8 px from the edge that holds the key, so that it hides neither the password field nor the button under it. Only where the viewport has no room there does it open 6 px below or above, and then it covers what is below or above the field. Many sites put a bare input inside a wrapper that draws the border or background, so an input with no border or shadow of its own takes the nearest ancestor that draws one, if it is at most 72 px wider on a side, 36 px taller on an edge and 80 px high, holds no other visible field and is not a form. An undrawn wrapper on the way may be a little narrower than the input. Otherwise the input is used. This decides placement only: the movement guard still watches the input.

**Fitting the card.** Every message shows whole with its button, in every language; only a list scrolls. A list shows two whole logins. With several databases open, each row names its own at the end of its title, because a heading for each would push the second login out of view; the toolbar popup keeps the headings. Unlock and the password suggestion stay in view below the list, with at least one whole login above them. Only a host name far longer than usual can make the empty state scroll.

**Focus.** With the mouse, the field keeps focus throughout: pressing the key button or a row does not move it, because many pages mark an empty field as an error once it loses focus. Opened from the keyboard, the frame takes focus as soon as it loads, before the field is measured. No login is selected: Enter does nothing until the user presses an arrow key or Tab in the menu. Otherwise a page could ask for keys that seem to move through its own form, and the last Enter would fill. In a menu opened with the mouse, Up or Down closes the menu and opens it again as from the keyboard, so a field that moves on losing focus comes to rest first. Tab closes the menu, and Escape closes it without reaching the page. A menu opened by right-click cannot be reopened, because its grant is spent: there the arrow key moves focus into the open menu, which closes if that moves the field. Whenever the menu closes while it has focus, the field gets the focus back.

**State.** While visible, the menu polls once a second and on focus, so unlocking, pairing or starting the app shows up without another click. A successful fill closes it and returns focus to the field, as does Escape. Opening the toolbar popup closes it. A background restart loses the session, and the menu must be reopened.

**CSP.** The manifest CSP applies to every extension page and cannot be relaxed per page. With `frame-ancestors 'none'` Chrome refuses the menu frame, so the manifest allows HTTPS and loopback HTTP ancestors. `popup.html` and `pair.html` are not web accessible, so pages still cannot frame or fetch them. The menu loads even on a page whose own CSP is `default-src 'none'; frame-src 'none'` with Trusted Types.

## Filling

Probe and fill share one self-contained function, so visibility is judged the same way both times. It rejects fields that are thinner than 4 px, hidden, inert, in closed details, fully clipped, masked or scrolled out of an ancestor. An empty box that does not clip, such as a `display: contents` wrapper, hides nothing. It errs towards refusing: a partly clipped or masked field may be refused.

Every write rechecks type, visibility, connection, owner document, token and origin. A failed check stops further writes and reports not filled; a user name already written stays. Passwords go only into `type=password` inputs. Nothing is ever submitted.

| Field | What is requested | What enters the page |
| --- | --- | --- |
| Login | User name and password | Both |
| User-name step | The full login, because the protocol has no user-name request | User name only |
| Verification code | Code only | Code only |

**Right-click fill.** Where discovery misses a field, the browser's context menu offers KeeForge ▸ Fill username, Fill password and Fill verification code. The click, which only the user can make, grants that tab, frame, origin and kind one use within 10 seconds. The menu opens at the last field the user right-clicked and writes exactly one value. That field is checked only for its own state, not its ancestors, because the point is a field discovery rejected. One that fails gets a menu that only says so.

## Suggesting and saving logins

A new-password field is one hinted `new-password`, or one of the last two password fields of a form with two or three. Its menu adds Suggest a strong password in the footer when the app's `hello` lists `generate`. The app makes the password with the user's generator settings, and only while an unlocked database could save the login. It goes into that field and the form's other new-password fields, never a current password.

Saving is the one place the content script reads a field's value:

1. A trusted `submit` counts only within a second of the user's own click on one of the form's buttons, or Enter in one of its fields, because page script can raise trusted submits too.
2. The script reads that form's user name and password and hands them to the background. It never reads another form or frame, or a change-of-password form.
3. The background keeps them in memory for at most 15 seconds, and drops them at once if the profile is unpaired.
4. The script reports one outcome: success if the page navigates or the password field goes away, failure if the field is still shown after 10 seconds.
5. A typed password is offered to the app only after success. A generated one is offered either way, since losing it would lock the user out.
6. The app shows its own alert and writes nothing until the user picks Save and passes the device-owner gate. A login already saved for that site and user name gets no alert.

The page learns nothing about the save. There is no offer for forms inside shadow roots, script sign-ins without a form `submit`, or submits more than a second after the click. A sign-in that fails after a page load still gets one.

## Popup and appearance

Exact matches come before possible ones, and each database gets its own heading. Enter fills the first login, Up and Down select, and Tab reaches the code and reveal actions. Ctrl+Shift+L (Command+Shift+L on Mac) opens the popup and never fills by itself; the user may have to assign it if another shortcut conflicts. While the app asks for Touch ID the popup says Confirm in KeeForge, but the browser may close it when focus moves to another app.

`theme.css` holds the shared light and dark tokens and the `kf-` classes; `popup.css`, `inline.css` and `pair.css` hold only layout. The toolbar icons simplify the app's gold key. Other glyphs in `images/` are CSS masks with `background: currentColor`, because an `<img>` does not inherit the text colour.
