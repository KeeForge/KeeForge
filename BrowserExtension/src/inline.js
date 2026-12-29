import { message, reason, localizePage } from './i18n.js';
import { loginRow, renderGroups } from './rows.js';
localizePage();
const token = location.hash.slice(1), embedded = window.top !== window;
const status = document.querySelector('#status'), content = document.querySelector('#content'), site = document.querySelector('#site');
const footer = document.querySelector('#footer'), stateBlock = document.querySelector('#state'), stateIcon = document.querySelector('#state-icon'), secure = document.querySelector('#secure');
const opened = performance.now();
// Clickjacking: an action needs the menu fully visible for VISIBLE_MS without a break, and its rows unchanged for SETTLE_MS.
const VISIBLE_MS = 300, SETTLE_MS = 300;
// A page can put the menu under a cursor at rest, so unless the content script knows that the mouse was elsewhere, it must travel
// this far in the visible menu before it may click.
const TRAVEL = 8;
let firstSeen = null, travelled = false, contact = false;
let visibleSince = null, renderedAt = opened, busy = false, current = true, loading = false, last = '', kind = 'login', failure = null;
const visibilityV2 = 'isVisible' in IntersectionObserverEntry.prototype;
const observer = new IntersectionObserver(entries => {
  const entry = entries.at(-1);
  // Sub-pixel frame offsets clip a fraction of a pixel, so allow one pixel rather than an exact ratio of 1.
  const box = entry.boundingClientRect, shown = entry.intersectionRect;
  const visible = entry.isIntersecting && shown.width >= box.width - 1 && shown.height >= box.height - 1 && (!visibilityV2 || entry.isVisible === true);
  if (!visible) { visibleSince = null; firstSeen = null; travelled = contact = false; }
  else if (visibleSince === null) visibleSince = performance.now();
  if (visible) void refresh();
}, { threshold: [0.95, 1], ...(visibilityV2 ? { trackVisibility: true, delay: 100 } : {}) });
// With visibility v2, reports come at least 100 ms apart. One made off screen, where the frame waits to be placed, would delay
// the first that matters, so tracking starts when the frame comes on screen.
const viewport = document.querySelector('#viewport');
if (visibilityV2) new IntersectionObserver((entries, arrival) => { if (entries.at(-1).isIntersecting) { arrival.disconnect(); observer.observe(viewport); } }).observe(viewport);
else observer.observe(viewport);
const settled = () => {
  const now = performance.now();
  return embedded && current && !busy && document.visibilityState === 'visible' && visibleSince !== null
    && now - visibleSince >= VISIBLE_MS && now - opened >= SETTLE_MS && now - renderedAt >= SETTLE_MS;
};
// A press without a move before it, as from a still cursor or pen, may be the first event. A finger has no position until it
// touches: its contact counts if it begins in the settled menu. A pen may hover, so it is held to the mouse's rules.
for (const type of ['pointermove', 'pointerdown']) document.addEventListener(type, ({ isTrusted, pointerType, clientX: x, clientY: y }) => {
  if (!isTrusted) return;
  if (pointerType === 'touch') { if (type === 'pointerdown') contact = settled(); return; }
  if (visibleSince === null) return;
  firstSeen ??= { x, y };
  if (Math.hypot(x - firstSeen.x, y - firstSeen.y) >= TRAVEL) travelled = true;
});
async function allowed(event) {
  if (!event.isTrusted || !settled()) return false;
  // Only a click from the keyboard or assistive technology has an empty pointer type.
  if (event.pointerType === '') return true;
  if (event.pointerType === 'touch') { const began = contact; contact = false; return began; }
  const moved = travelled, { pointer } = await send('pointer').catch(() => ({}));
  return (pointer === 'outside' || (pointer === 'travel' && moved)) && settled();
}
// Nothing is ever posted to the embedding page: size is fixed and closing goes through the background.
const close = refocus => { if (embedded && current && token) chrome.runtime.sendMessage({ type: 'inlineMenu', token, action: 'close', refocus }).catch(() => {}); };
async function send(action, fields = {}) {
  if (!embedded || !current || !token) return { ok: false, error: 'target-required' };
  const reply = await chrome.runtime.sendMessage({ type: 'inlineMenu', token, action, ...fields });
  if (reply.error === 'target-required' || reply.error === 'bad-origin') current = false;
  return reply;
}
const GLYPHS = { locked: 'lock', empty: 'key', 'app-unavailable': 'power', unpaired: 'link', pairing: 'link' };
function showState(state, text) {
  content.replaceChildren(); stateBlock.hidden = false; status.textContent = text;
  stateIcon.className = ['loading', 'confirm'].includes(state) ? 'kf-waiting' : `kf-icon kf-state-icon glyph-${GLYPHS[state] || 'alert'}`;
}
function primary(label, action, fields = {}) {
  const node = document.createElement('button'); node.type = 'button'; node.className = 'kf-primary'; node.textContent = label;
  node.addEventListener('click', event => void act(event, action, fields)); return node;
}
async function act(event, action, fields = {}) {
  if (!await allowed(event)) return;
  if (action === 'state') { failure = null; last = ''; void refresh(); return; }
  busy = true;
  if (action === 'fill') showState('confirm', message('confirm'));
  if (action === 'generate') showState('loading', message('loading'));
  try {
    const reply = await send(action, fields);
    if (reply.ok === false) failure = reply.error;
  } catch { failure = 'unavailable'; }
  finally { busy = false; last = ''; void refresh(); }
}
// One click fills in every browser; Firefox has no visibility tracking, so there an overlay cannot be ruled out (threat model).
function fillButton(node, row, fields) {
  node.addEventListener('click', event => void act(event, 'fill', fields));
}
// A new-password field: the app makes the password and offers to save the login once the form is submitted.
function suggestion() {
  const node = document.createElement('button'); node.type = 'button'; node.className = 'kf-suggest'; node.title = message('suggestPasswordHint');
  const icon = document.createElement('span'); icon.className = 'kf-icon glyph-key'; icon.setAttribute('aria-hidden', 'true');
  const label = document.createElement('span'); label.textContent = message('suggestPassword');
  node.append(icon, label); node.addEventListener('click', event => void act(event, 'generate'));
  return node;
}
function render(reply) {
  renderedAt = performance.now();
  footer.replaceChildren(); footer.hidden = true;
  if (reply.origin) { const url = new URL(reply.origin); site.textContent = url.host; site.title = url.host; secure.hidden = url.protocol !== 'https:'; }
  if (reply.kind) kind = reply.kind;
  if (failure) { showState('error', reason(failure)); content.append(primary(message('tryAgain'), 'state')); return; }
  // The app answers matches with `locked` when no database is unlocked.
  if (reply.ok === false && reply.error === 'locked') { showState('locked', message('locked')); content.append(primary(message('unlock'), 'unlock')); return; }
  if (reply.ok === false) { showState('error', reason(reply.error)); content.append(primary(message('tryAgain'), 'state')); return; }
  if (reply.state && reply.state !== 'ready') {
    showState(reply.state, message({ 'host-missing': 'hostMissing', 'app-unavailable': 'appUnavailable', unpaired: 'notPaired', pairing: 'pairBusy', error: 'unavailable' }[reply.state] || 'loading'));
    if (reply.state === 'app-unavailable') content.append(primary(message('openApp'), 'launchApp'));
    if (reply.state === 'unpaired') content.append(primary(message('pair'), 'pair'));
    if (reply.state === 'error') content.append(primary(message('tryAgain'), 'state'));
    return;
  }
  if (!Array.isArray(reply.entries)) { showState('error', reason('unavailable')); return; }
  const suggest = kind === 'new' && reply.generate === true;
  if (suggest && !(reply.locked && !reply.entries.length)) { footer.append(suggestion()); footer.hidden = false; }
  if (!reply.entries.length) {
    if (reply.locked) { showState('locked', message('locked')); content.append(primary(message('unlock'), 'unlock')); }
    else { showState('empty', message('noLogins', new URL(reply.origin).host)); if (!suggest) content.append(primary(message('openApp'), 'launchApp')); }
    return;
  }
  content.replaceChildren(); stateBlock.hidden = true; status.textContent = '';
  renderGroups(content, reply.entries, (entry, database) => {
    const fields = { entry: entry.entry, db: entry.db };
    const { row, login, code, reveal } = loginRow(entry, { codeOnly: kind === 'code', database });
    fillButton(login, row, fields);
    if (code) fillButton(code, row, { ...fields, totp: true });
    reveal.addEventListener('click', event => void act(event, 'reveal', fields));
    return row;
  }, { databaseHeadings: false });
  if (reply.locked) { const unlock = primary(message('unlock'), 'unlock'); unlock.className = 'kf-secondary'; content.append(unlock); }
}
async function refresh() {
  if (!embedded || !current || busy || loading || visibleSince === null || document.visibilityState !== 'visible') return;
  loading = true;
  try {
    const reply = await send('state');
    delete reply.id;
    const key = JSON.stringify([reply, failure]);
    if (current && !busy && key !== last) { last = key; render(reply); }
    if (!current) { showState('error', reason('target-required')); }
  } catch { showState('error', reason('unavailable')); }
  finally { loading = false; }
}
// A press must not take focus from the page's field: many pages mark an empty field as an error, and moving it closes the menu.
document.addEventListener('mousedown', event => event.preventDefault());
document.addEventListener('keydown', event => {
  if (!event.isTrusted) return;
  if (event.key === 'Escape') { close(true); return; }
  if (event.key !== 'ArrowDown' && event.key !== 'ArrowUp') return;
  const rows = [...content.querySelectorAll('.kf-login')];
  if (!rows.length) return;
  event.preventDefault();
  const index = rows.indexOf(document.activeElement), step = event.key === 'ArrowDown' ? 1 : -1;
  rows[index < 0 ? (step > 0 ? 0 : rows.length - 1) : (index + step + rows.length) % rows.length].focus();
});
// No row takes focus by itself: a page could then ask for Tab, Tab, Enter and Enter, and the last would fill.
window.addEventListener('focus', () => void refresh());
document.addEventListener('visibilitychange', () => void refresh());
if (embedded && token) { showState('loading', message('loading')); void refresh(); setInterval(() => void refresh(), 1000); }
else { current = false; showState('error', reason('target-required')); }
