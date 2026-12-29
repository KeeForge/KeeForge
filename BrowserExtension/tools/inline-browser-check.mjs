#!/usr/bin/env node
// Development only: loads the shipped manifest into a disposable headless Chrome with a disposable mock native host,
// drives test/pages over loopback HTTP and HTTPS with trusted CDP input, and saves screenshots to $SHOTS.
import { createServer } from 'node:http';
import { createServer as createHttpsServer } from 'node:https';
import { mkdtemp, mkdir, readFile, writeFile, chmod, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import assert from 'node:assert/strict';
import { root, sleep, chromePath, extensionDir, makeCertificate, pagesHandler as handler, listen, chromeArgs, startChrome, pageTools, removeProfile } from './chrome-cdp.mjs';
import { layoutProbe } from './layout-probe.mjs';
import { MENU } from './menu-size.mjs';
const shots = process.env.SHOTS;
if (!shots) throw Error('Set SHOTS to a screenshot output directory (the main checkout scratch directory)');
const profile = await mkdtemp(join(tmpdir(), 'keeforge-inline-'));
const control = join(profile, 'control');
await mkdir(control); await mkdir(shots, { recursive: true });
const tls = await makeCertificate(profile, ['localhost']);
const servers = [createServer(handler), createHttpsServer(tls, handler)];
await listen(servers[0], '127.0.0.1'); await listen(servers[1], '127.0.0.1');
const port = servers[0].address().port, httpsPort = servers[1].address().port;
// Chrome may resolve localhost to ::1 first.
for (const [i, p] of [[0, port], [1, httpsPort]]) { const v6 = i ? createHttpsServer(tls, handler) : createServer(handler); await listen(v6, '::1', p); servers.push(v6); }
const secure = `https://localhost:${httpsPort}`;
const chrome = startChrome(chromePath(), [...chromeArgs(profile),
  '--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE 127.0.0.1', '--ignore-certificate-errors', '--force-device-scale-factor=2', '--window-size=1100,760']);
const { send } = chrome;
const results = [];
function check(name, value, detail = '') { assert.ok(value, name + (detail ? ': ' + detail : '')); results.push(name); console.log('PASS ' + name + (detail ? ` (${detail})` : '')); }
let theme = 'light';
async function applyTheme(session) { await send('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: theme }] }, session).catch(() => {}); }
const { evaluate, waitFor, attach, attachWorker, tab, click, key, nodes, ui, visibleButtons, rect, buttonFor, menus, openMenu, text, clickInside, menuClick, values } = pageTools(send, { onAttach: applyTheme });
// A click inside the 300 ms visibility window is refused by design, so actions first wait past it. A second click is
// allowed only within a small per-run budget: a menu that systematically ignores a settled click fails the run.
const settle = 700, retryBudget = 2;
let retries = 0;
async function retried(label) {
  if (++retries > retryBudget) throw Error(`retry budget (${retryBudget}) exhausted at ${label}: settled clicks are being refused`);
  console.log(`  note: ${label} needed a second click (${retries}/${retryBudget})`);
}
// The menu's own conditions for acting on input, seen from inside it: fully visible, and its rows unchanged, for longer than it asks.
// A fixed pause alone falls short on a busy machine, where the menu can become visible or draw its rows well into it.
async function ready(menu) {
  await sleep(settle);
  const since = await evaluate(menu, `new Promise(done => {
    const started = performance.now(), v2 = 'isVisible' in IntersectionObserverEntry.prototype; let visible = null, changed = started;
    new MutationObserver(() => { changed = performance.now(); }).observe(document.body, { subtree: true, childList: true, characterData: true });
    new IntersectionObserver(entries => { const e = entries.at(-1), seen = e.intersectionRatio >= .99 && (!v2 || e.isVisible); visible = seen ? visible ?? performance.now() : null; }, { threshold: [.95, 1], ...(v2 ? { trackVisibility: true, delay: 100 } : {}) }).observe(document.documentElement);
    const poll = setInterval(() => { const now = performance.now(), over = now - started > 10000; if (over || visible !== null && now - visible >= 400 && now - changed >= 400) { clearInterval(poll); done(over ? 'visible: ' + (visible !== null) + ', rows last changed after ' + Math.round(changed - started) + ' ms' : ''); } }, 50);
  })`);
  if (since) throw Error('the menu never came to rest (' + since + ')');
}
// Some scenes need the page's move to come within the menu's wait (REST.limitMs in content.js). On a busy machine it can come later,
// to a menu that already stands: then the scene never took place, so it is set up again instead of being judged.
async function inTime(scene, label) {
  const late = [];
  while (late.length < 8) {
    const page = await scene(), after = await evaluate(page.session, 'window.aimedAfter');
    if (after < 580) return page;
    late.push(Math.round(after)); await send('Target.closeTarget', { targetId: page.targetId });
    await waitFor(async () => (await menus()).length === 0, 'the late menu to go');
  }
  throw Error(`${label} never came within the menu's wait: ${late.join(', ')} ms after the click`);
}
// A click whose events are all sent at once, in order, for a scene that cannot wait for a slow browser to acknowledge each.
const clickSoon = (page, x, y, pointerType = 'mouse') => [...(pointerType === 'pen' ? [] : ['mouseMoved']), 'mousePressed', 'mouseReleased']
  .map(type => send('Input.dispatchMouseEvent', { type, x, y, pointerType, ...(type === 'mouseMoved' ? {} : { button: 'left', clickCount: 1 }) }, page.session));
async function menuAct(page, menu, selector, done, label) {
  await ready(menu);
  for (let attempt = 1; attempt <= 2; ++attempt) {
    if (attempt > 1) await retried(label);
    await menuClick(page, menu, selector);
    for (let i = 0; i < 15; ++i) { if (await done().catch(() => false)) return; await sleep(100); }
  }
  throw Error('menu action had no effect: ' + label);
}
// The toolbar popup sizes its viewport from its content: 340 px wide, nothing past the right edge, no text clipped
// except where it is ellipsized on purpose.
async function popupLayout(session, state) {
  const layout = await evaluate(session, `(() => {
    const width = document.documentElement.clientWidth, past = [], clipped = [];
    for (const e of document.querySelectorAll('body *')) {
      const r = e.getBoundingClientRect(), s = getComputedStyle(e);
      if (!r.width) continue;
      if (r.right > width + 0.5 || r.left < -0.5) past.push(e.id || e.className || e.tagName);
      if (e.scrollWidth > e.clientWidth + 1 && s.textOverflow !== 'ellipsis' && !['auto', 'scroll'].includes(s.overflowX) && e.clientWidth) clipped.push(e.id || e.className || e.tagName);
    }
    return { width, inner: innerWidth, innerHeight, scrollHeight: document.documentElement.scrollHeight, scroll: document.documentElement.scrollWidth, past, clipped };
  })()`);
  check(`real toolbar popup (${state}) is 340 px wide with nothing overflowing or clipped`, layout.width === 340 && layout.scroll <= 340 && !layout.past.length && !layout.clipped.length, JSON.stringify(layout));
}
const log = async () => (await readFile(join(control, 'log.jsonl'), 'utf8').catch(() => '')).split('\n').filter(Boolean).map(line => JSON.parse(line));
const requests = async type => (await log()).filter(entry => entry.request === type);
const setMock = state => writeFile(join(control, 'state.json'), JSON.stringify(state));
async function shot(session, name, clip, extra = []) {
  for (const t of ['light', 'dark']) {
    theme = t; for (const s of [session, ...extra]) await applyTheme(s);
    await sleep(350);
    const { data } = await send('Page.captureScreenshot', { format: 'png', ...(clip ? { clip: { ...clip, scale: 1 } } : {}) }, session);
    await writeFile(join(shots, `${name}-${t}.png`), Buffer.from(data, 'base64'));
    for (const s of extra) { const problems = await evaluate(s, layoutProbe); check(`${name} (${t}) menu: nothing overflows or is clipped, text contrast at least 4.5:1`, !problems.length, problems.join('; ')); }
  }
  theme = 'light'; for (const s of [session, ...extra]) await applyTheme(s);
}
async function menuClip(page, field) {
  const r = await rect(page.session, field), [frame] = await ui(page.session, 'IFRAME');
  const left = Math.min(r.left, frame.left) - 24, top = Math.min(r.top, frame.top) - 24;
  return { x: left, y: top, width: Math.max(r.right, frame.right) - left + 24, height: Math.max(r.bottom, frame.bottom) - top + 30 };
}
// A viewport with no room beside the fixtures' fields, where the menu opens below or above them.
const narrow = async (page, width = 700, height = 900) => { await send('Emulation.setDeviceMetricsOverride', { width, height, deviceScaleFactor: 2, mobile: false }, page.session); await sleep(700); };
// CDP's pen: a tap sends no hover first, as from a pen that cannot hover.
const penOn = page => {
  const event = (type, x, y, more) => send('Input.dispatchMouseEvent', { type, x, y, pointerType: 'pen', ...more }, page.session);
  return {
    hover: (x, y) => event('mouseMoved', x, y),
    tap: async (x, y) => { for (const type of ['mousePressed', 'mouseReleased']) await event(type, x, y, { button: 'left', clickCount: 1 }); },
  };
};
// Where a page can bring the menu, run alone with --aim (the inline-aim stage).
async function aimChecks() {
  let menu;
  // How far below the card's top the first login's centre lies, which is where a page would aim.
  const plain = await tab(`${secure}/inline-spy.html`);
  menu = await openMenu(plain, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), 'rows to measure');
  const row = await rect(menu, '.login'), aim = (row.top + row.bottom) / 2;
  await send('Target.closeTarget', { targetId: plain.targetId });
  // A page that moves the field after the key click so that the card's first login lands under the resting cursor.
  for (const beside of [false, true]) for (const delay of ['capture', 0, 40, 60, 200, 500]) {
    const hostile = await tab(`${secure}/inline-spy.html`); if (!beside) await narrow(hostile);
    await evaluate(hostile.session, `document.body.style.marginTop = '300px'`); await sleep(700);
    const key = await buttonFor(hostile.session, '#u'), field = await rect(hostile.session, '#u'), x = (key.left + key.right) / 2, y = (key.top + key.bottom) / 2;
    await evaluate(hostile.session, `addEventListener('click', () => { const move = () => { document.getElementById('f').style.transform = 'translate(${beside ? x - field.right - MENU.margin - 100 : x - field.left - 100}px, ${beside ? y - field.top - aim : y - field.bottom - MENU.gap - aim}px)'; }; ${delay === 'capture' ? 'move()' : `setTimeout(move, ${delay})`}; }, { capture: true, once: true })`);
    const credentials = (await requests('credential')).length;
    await click(hostile.session, x, y); await sleep(1100);
    const [card] = await ui(hostile.session, 'IFRAME');
    await click(hostile.session, x, y); await sleep(400);
    const spent = (await requests('credential')).length - credentials, got = (await values(hostile.session)).p;
    check(`a field moved ${delay === 'capture' ? 'in the page\'s own click listener' : delay + ' ms after the click'} does not put a login under the resting cursor (menu ${beside ? 'beside' : 'below'} it)`, !card && !spent && got === '', `card ${card ? 'shown' : 'closed'}, ${spent} credentials, ${got ? 'filled' : 'not filled'}`);
    await send('Target.closeTarget', { targetId: hostile.targetId });
  }
  // The cursor moves during the wait and the page moves the field after it; [field's move, cursor below the first card's bottom].
  // Until the cursor has moved, the page shifts the field by parts of a pixel, so that the wait cannot end first on a slow machine.
  for (const [by, below, kept] of [[40, 28, false], [100, 60, false], [300, 200, false], [8, -100, true], [0, -100, true]]) {
    const aimed = await inTime(async () => {
      const page = await tab(`${secure}/inline-spy.html`);
      await narrow(page);
      const key = await buttonFor(page.session, '#u'), field = await rect(page.session, '#u'), x = (key.left + key.right) / 2, y = (key.top + key.bottom) / 2;
      await evaluate(page.session, `addEventListener('click', () => {
        const f = document.getElementById('f'), clicked = performance.now(); let over = false, odd = false;
        const hold = () => { if (over) return; f.style.marginLeft = ((odd = !odd) ? .3 : .6) + 'px'; requestAnimationFrame(hold); }; hold();
        addEventListener('pointermove', () => { over = true; window.aimedAfter = performance.now() - clicked; f.style.transform = 'translateY(${by}px)'; }, { once: true });
      }, { capture: true, once: true })`);
      // Sent together, so that the time between the click and the move is the browser's alone.
      await Promise.all([...clickSoon(page, x, y), send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: field.left + 100, y: field.bottom + MENU.gap + MENU.height + below }, page.session)]);
      await sleep(1200);
      return page;
    }, `the cursor's move during the wait (${by} px)`);
    const [card] = await ui(aimed.session, 'IFRAME');
    check(`a field moved ${by} px during the wait, with the card then over a cursor that also moved, ${kept ? 'keeps its' : 'gets no'} menu`, !!card === kept && (!card || card.top > 0), card ? 'shown' : 'closed');
    await send('Target.closeTarget', { targetId: aimed.targetId });
  }
  // As above, but the password field also slides under the still cursor. Chrome then fires pointerover alone, as for a cursor lost in
  // a child frame, so the menu shows and refuses the mouse.
  const under = await tab(`${secure}/inline-spy.html`), spentBefore = (await requests('credential')).length;
  await narrow(under);
  const underKey = await buttonFor(under.session, '#u'), underField = await rect(under.session, '#u'), underAt = [underField.left + 100, underField.bottom + MENU.gap + 300 + aim];
  await evaluate(under.session, `addEventListener('click', () => setTimeout(() => { document.getElementById('f').style.transform = 'translateY(300px)'; }, 20), { capture: true, once: true }); document.getElementById('p').style.height = '200px'`);
  await click(under.session, (underKey.left + underKey.right) / 2, (underKey.top + underKey.bottom) / 2);
  await send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: underAt[0], y: underAt[1] }, under.session); await sleep(1500);
  for (let i = 0; i < 2; ++i) { await click(under.session, ...underAt); await sleep(400); }
  check('nor does a card that lands on a cursor with another field sliding under it fill', (await requests('credential')).length === spentBefore && (await values(under.session)).p === '', (await ui(under.session, 'IFRAME')).length ? 'shown' : 'closed');
  await send('Target.closeTarget', { targetId: under.targetId });
  // Touch, and a tool that sets the cursor on a login without moving it there.
  const tapped = await tab(`${secure}/inline-spy.html`);
  const tap = (x, y) => send('Input.synthesizeTapGesture', { x, y, gestureSourceType: 'touch' }, tapped.session);
  const tapKey = await buttonFor(tapped.session, '#u'); await tap((tapKey.left + tapKey.right) / 2, (tapKey.top + tapKey.bottom) / 2);
  menu = await attach((await waitFor(async () => (await menus())[0], 'menu from a tap')).targetId);
  const firstLogin = async page => { await waitFor(async () => (await text(menu)).includes('Example'), 'rows'); await ready(menu); const [card] = await ui(page.session, 'IFRAME'), r = await rect(menu, '.login'); return [card.left + (r.left + r.right) / 2, card.top + (r.top + r.bottom) / 2]; };
  await tap(...await firstLogin(tapped)); await waitFor(async () => (await values(tapped.session)).p === 'mock-password', 'fill from a tap');
  check('taps open the menu and fill', true);
  await evaluate(tapped.session, `document.getElementById('f').reset()`);
  menu = await openMenu(tapped, '#u'); await click(tapped.session, ...await firstLogin(tapped));
  await waitFor(async () => (await values(tapped.session)).p === 'mock-password', 'fill from a cursor that jumped');
  check('a cursor that jumps from the key onto a login fills', true);
  // A pen that taps without hovering first, then one that hovers in from outside.
  for (const hovers of [false, true]) {
    await evaluate(tapped.session, `document.getElementById('f').reset()`);
    const pen = penOn(tapped), key = await buttonFor(tapped.session, '#u'), x = (key.left + key.right) / 2, y = (key.top + key.bottom) / 2;
    if (hovers) await pen.hover(x, y);
    await pen.tap(x, y); menu = await attach((await waitFor(async () => (await menus())[0], 'menu from a pen')).targetId);
    const login = await firstLogin(tapped); if (hovers) await pen.hover(...login);
    await pen.tap(...login); await waitFor(async () => (await values(tapped.session)).p === 'mock-password', 'fill from a pen');
    check(`a pen ${hovers ? 'that hovers into the menu' : 'without hover'} opens the menu and fills`, true);
  }
  await send('Target.closeTarget', { targetId: tapped.targetId });
  // The page transforms <html>, and with it the card, but keeps the field where it was.
  for (const mode of ['root', 'zoom', 'side']) for (const delay of [-1, 0, 60, 300]) {
    const shifted = await tab(`${secure}/inline-aim.html#${mode},${delay}`); if (mode !== 'side') await narrow(shifted);
    const before = (await requests('credential')).length;
    const key = await buttonFor(shifted.session, '#u'), field = await rect(shifted.session, '#u'), x = (key.left + key.right) / 2, y = (key.top + key.bottom) / 2;
    await click(shifted.session, x, y); await sleep(1100);
    const [card] = await ui(shifted.session, 'IFRAME'), after = await rect(shifted.session, '#u');
    await click(shifted.session, x, y); await sleep(300);
    check(`a page ${mode === 'zoom' ? 'zoomed' : 'transformed'} ${delay < 0 ? 'in its own click listener' : delay + ' ms after the click'} does not carry the card under the cursor (${mode})`, await evaluate(shifted.session, 'aimed') && Math.abs(after.left - field.left) < 0.1 && Math.abs(after.top - field.top) < 0.1 && !card && (await requests('credential')).length === before, card ? 'shown' : 'closed');
    await send('Target.closeTarget', { targetId: shifted.targetId });
  }
  for (const delay of [-1, 0, 60, 300]) {
    const bare = await tab(`${secure}/inline-aim.html#bare,${delay}`); await narrow(bare); const before = (await requests('credential')).length;
    const key = await buttonFor(bare.session, '#u'), x = (key.left + key.right) / 2, y = (key.top + key.bottom) / 2;
    await click(bare.session, x, y); await sleep(1100);
    const [card] = await ui(bare.session, 'IFRAME');
    await click(bare.session, x, y); await sleep(300);
    check(`nor does one that carries the field along (${delay < 0 ? 'in the click listener' : delay + ' ms'})`, await evaluate(bare.session, 'aimed') && !card && (await requests('credential')).length === before, card ? 'shown' : 'closed');
    await send('Target.closeTarget', { targetId: bare.targetId });
  }
  // Far moves are fine while the cursor rests on the key.
  const slid = await tab(`${secure}/inline-aim.html#slide`); await narrow(slid); menu = await openMenu(slid, '#u'); const slidLogin = await firstLogin(slid), [slidCard] = await ui(slid.session, 'IFRAME');
  await click(slid.session, ...slidLogin); await waitFor(async () => (await values(slid.session)).p === 'mock-password', 'fill beside a field that slid');
  check('a menu carried 157 px while the cursor rests on the key stays and fills', slidCard.left === 257);
  await send('Target.closeTarget', { targetId: slid.targetId });
  // The page follows the cursor through its own frame, which the content script cannot see into, and aims the card at it.
  for (const [pointer, delay] of [['mouse', 300], ['mouse', 450], ['pen', 300], ['pen', 450]]) {
    const [x, y] = [800, 350], before = (await requests('credential')).length;
    let pen, move, press;
    const blind = await inTime(async () => {
      const page = await tab(`${secure}/inline-aim.html#frame,${delay},${aim},${x}`);
      pen = penOn(page);
      move = pointer === 'pen' ? pen.hover : (toX, toY) => send('Input.dispatchMouseEvent', { type: 'mouseMoved', x: toX, y: toY }, page.session);
      press = pointer === 'pen' ? pen.tap : (toX, toY) => click(page.session, toX, toY);
      const key = await buttonFor(page.session, '#u'); const sent = clickSoon(page, (key.left + key.right) / 2, (key.top + key.bottom) / 2, pointer);
      await sleep(150); for (const step of [60, 30, 10, 0]) { sent.push(move(x - step, y)); await sleep(16); }
      await Promise.all(sent);
      await waitFor(() => evaluate(page.session, 'window.aimed'), "the page's aim");
      return page;
    }, `the page's aim through its frame (${pointer}, ${delay} ms)`);
    const spent = async () => (await requests('credential')).length - before;
    menu = await attach((await waitFor(async () => (await menus())[0], 'the waiting menu')).targetId);
    await waitFor(async () => (await text(menu)).includes('Example'), 'rows under the cursor'); await ready(menu);
    const [card] = await ui(blind.session, 'IFRAME');
    for (let i = 0; i < 2; ++i) { await press(x, y); await sleep(300); }
    // A hand that keeps drifting: the page aimed at where it was, so 20 px in the menu are no proof that it came by itself.
    for (let step = 4; step <= 20; step += 4) { await move(x + step, y); await sleep(16); }
    await press(x + 20, y); await sleep(500);
    check(`a menu aimed at a ${pointer} in the page's own frame refuses its clicks, at rest and after a 20 px drift (${delay} ms)`, card.left < x && card.right > x && card.top < y && card.bottom > y && await spent() === 0 && (await values(blind.session)).p === '', `${await spent()} credentials`);
    await move(card.right + 40, y); await sleep(50); await move(x, y); await press(x, y);
    await waitFor(async () => (await values(blind.session)).p === 'mock-password', 'fill once the cursor has left the menu and come back');
    await send('Target.closeTarget', { targetId: blind.targetId });
  }
  check('the same menu accepts a click once the cursor was seen outside it', true);
}
const report = () => console.log(`${results.length} checks passed (${retries}/${retryBudget} click retries); screenshots in ${shots}`);
checks: try {
  console.log((await send('Browser.getVersion')).product);
  const loaded = extensionDir(root);
  const { id } = await send('Extensions.loadUnpacked', { path: loaded });
  check('shipped manifest loads through Extensions.loadUnpacked', !!id, `${id} from ${loaded}`);
  const extension = `chrome-extension://${id}/`;
  const wrapper = join(profile, 'mock-host'), quote = value => "'" + value.replaceAll("'", "'\\''") + "'";
  await writeFile(wrapper, `#!/bin/sh\nexec ${quote(process.execPath)} ${quote(join(root, 'tools/mock-host.mjs'))} --control ${quote(control)}\n`); await chmod(wrapper, 0o700);
  await mkdir(join(profile, 'NativeMessagingHosts'), { recursive: true });
  await writeFile(join(profile, 'NativeMessagingHosts/com.keevault.browser.json'), JSON.stringify({ name: 'com.keevault.browser', description: 'Disposable KeeForge mock', path: wrapper, type: 'stdio', allowed_origins: [extension] }));
  await setMock({ scenario: 'locked' });
  // Watch every runtime message the background receives.
  const sw = await attachWorker(extension);
  await evaluate(sw, `globalThis.__seen = []; chrome.runtime.onMessage.addListener(m => { globalThis.__seen.push(m?.type); })`);

  // In-field buttons on an HTTPS page.
  const page = await tab(`${secure}/inline.html`);
  // The first page of a fresh browser can take longer than the pause in tab() to get its buttons.
  await waitFor(async () => (await visibleButtons(page.session)).length, 'the first buttons'); await sleep(300);
  const initial = await visibleButtons(page.session);
  const forField = async id => !!(await buttonFor(page.session, '#' + id));
  check('buttons in user-name, password and one-time-code fields only (not the text decoy or display:none field)', initial.length === 3 && await forField('u') && await forField('p') && await forField('c') && !(await forField('decoy')), `${initial.length} buttons`);
  const u = await rect(page.session, '#u'), ub = await buttonFor(page.session, '#u');
  check('button is 20 px, vertically centred at the trailing edge', ub.right - ub.left === 20 && Math.abs((ub.top + ub.bottom) / 2 - (u.top + u.bottom) / 2) < 1 && u.right - ub.right <= 6 && u.right - ub.right >= 2);
  check('UI lives in one closed shadow root', (await nodes(page.session)).filter(n => n.shadowRootType === 'closed').length === 1);
  check('page attributes and padding unchanged', await evaluate(page.session, `[...document.querySelectorAll('input')].every(i => i.getAttributeNames().every(n => ['id','autocomplete','placeholder','type','style'].includes(n))) && getComputedStyle(document.getElementById('u')).paddingRight === '8px'`));
  check('main world cannot reach the shadow root, iframe, pin or field reference', await evaluate(page.session, `document.documentElement.lastElementChild.shadowRoot === null && !document.querySelector('iframe') && window.__keeforgeDocumentPin === undefined && window.__keeforgeInlineField === undefined`));
  // CDP reaches into the closed root only to dispatch an untrusted DOM click from the main world.
  const { object } = await send('DOM.resolveNode', { backendNodeId: initial[0].id }, page.session);
  await send('Runtime.callFunctionOn', { objectId: object.objectId, functionDeclaration: 'function(){this.click();this.dispatchEvent(new MouseEvent("click",{bubbles:true}))}' }, page.session);
  await sleep(500);
  check('synthetic (untrusted) click does not open the menu', (await menus()).length === 0);
  await click(page.session, u.left + 20, (u.top + u.bottom) / 2); await sleep(300);
  check('nothing reaches the background or native host before the first button click', (await evaluate(sw, 'globalThis.__seen.length')) === 0 && (await log()).length === 0);
  await shot(page.session, 'button-login', { x: u.left - 30, y: u.top - 70, width: 400, height: 250 });

  // Unpaired -> pairing tab -> locked -> unlock refresh -> logins.
  let menu = await openMenu(page, '#u');
  await waitFor(async () => (await text(menu)).includes(await evaluate(sw, `chrome.i18n.getMessage('notPaired')`)), 'unpaired state');
  check('trusted click embeds inline.html under the shipped CSP on an HTTPS page; not-paired state shown', true);
  check('first native traffic happens only after the click', (await log()).length > 0);
  await sleep(300); await shot(page.session, 'menu-not-paired', await menuClip(page, '#u'), [menu]);
  await sleep(600);
  await menuAct(page, menu, '#content button', async () => (await send('Target.getTargets')).targetInfos.some(t => t.url === extension + 'pair.html'), 'Pair');
  const pairTarget = await waitFor(async () => (await send('Target.getTargets')).targetInfos.find(t => t.type === 'page' && t.url === extension + 'pair.html'), 'pairing tab');
  const pair = await attach(pairTarget.targetId);
  await waitFor(async () => (await text(pair)).includes('KeeForge'), 'pairing complete');
  await send('Target.activateTarget', { targetId: page.targetId });
  const lockedText = await evaluate(sw, `chrome.i18n.getMessage('locked')`);
  await waitFor(async () => (await text(menu)).includes(lockedText), 'locked state after pairing');
  check('pairing in its own tab, then the open menu shows locked by itself', true);
  await sleep(400);
  await shot(page.session, 'menu-locked', await menuClip(page, '#u'), [menu]);
  await menuAct(page, menu, '#content .kf-primary', async () => (await requests('unlock')).length >= 1, 'Unlock');
  await sleep(1500);
  check('unlock request sent once; menu still locked while the app is', (await requests('unlock')).length === 1 && (await text(menu)).includes(lockedText));
  await setMock({ scenario: 'mixed' });
  await waitFor(async () => (await text(menu)).includes('Example'), 'logins after unlock', 40);
  check('menu lists the logins after unlock without another click', (await text(menu)).includes('demo') && (await text(menu)).includes('Work login'));
  check('matches asked only for the page origin', (await requests('matches')).every(r => r.origin === secure));
  await sleep(400);
  await shot(page.session, 'menu-logins', await menuClip(page, '#u'), [menu]);
  await menuAct(page, menu, '.login', async () => (await values(page.session)).p === 'mock-password', 'login fill');
  const filled = await values(page.session);
  check('login fills user name and password, not the code field', filled.u === 'demo' && filled.c === '' && (await requests('credential')).at(-1).totp === undefined);
  await waitFor(async () => (await menus()).length === 0, 'close on fill');
  check('menu closes after a successful fill', true);

  if (process.argv.includes('--aim')) { await aimChecks(); report(); break checks; }
  // One-time-code field: code only.
  await evaluate(page.session, `document.querySelectorAll('input').forEach(i => i.value = '')`);
  menu = await openMenu(page, '#c');
  await waitFor(async () => (await text(menu)).includes('Example'), 'code rows');
  check('code field offers only entries with a code', !(await text(menu)).includes('Work login'));
  await menuAct(page, menu, '.login', async () => (await values(page.session)).c === '123456', 'code fill');
  check('code field fills the code only (totp request, user name/password untouched)', (await values(page.session)).u === '' && (await values(page.session)).p === '' && (await requests('credential')).at(-1).totp === true);

  // Confirm state while the app holds the credential request.
  await evaluate(page.session, `document.querySelectorAll('input').forEach(i => i.value = '')`);
  await setMock({ scenario: 'mixed', credentialDelay: 5000 });
  menu = await openMenu(page, '#p');
  await waitFor(async () => (await text(menu)).includes('Example'), 'rows for confirm');
  const confirmText = await evaluate(sw, `chrome.i18n.getMessage('confirm')`);
  await menuAct(page, menu, '.login', async () => (await text(menu)).includes(confirmText), 'confirm state');
  await shot(page.session, 'menu-confirm', await menuClip(page, '#p'), [menu]);
  await waitFor(async () => (await values(page.session)).p === 'mock-password', 'fill after confirm', 80);
  check('"Confirm in KeeForge" shown while the app authenticates, then fills', true);
  await setMock({ scenario: 'mixed' });

  // Clickjacking: occluded and transparent menus refuse trusted clicks and keyboard activation.
  await evaluate(page.session, `document.querySelectorAll('input').forEach(i => i.value = '')`);
  menu = await openMenu(page, '#p');
  await waitFor(async () => (await text(menu)).includes('Example'), 'rows for clickjacking');
  check('Chrome exposes IntersectionObserver visibility tracking in the menu', await evaluate(menu, `'isVisible' in IntersectionObserverEntry.prototype`));
  for (const [mode, setup] of [
    ['occluded (overlay with pointer-events:none)', `(() => { const d = document.createElement('div'); d.id = 'cover'; d.style.cssText = 'position:fixed;inset:0;background:#fff;opacity:.98;pointer-events:none;z-index:2147483647'; document.documentElement.append(d); })()`],
    ['transparent (host opacity 0)', `[...document.querySelectorAll('html > div')].at(-1).style.setProperty('opacity', '0', 'important')`],
    ['transparent (html opacity 0.1)', `document.documentElement.style.opacity = '0.1'`]
  ]) {
    if (!(await menus()).length) { menu = await openMenu(page, '#p'); await waitFor(async () => (await text(menu)).includes('Example'), 'rows again'); }
    await evaluate(page.session, setup);
    await sleep(800);
    // Restyling our host closes the menu outright; either way nothing may fill.
    if ((await menus()).length) { await menuClick(page, menu, '.login'); await evaluate(menu, `document.querySelector('.login').focus()`).catch(() => {}); await key(menu, 'Enter').catch(() => {}); }
    await sleep(700);
    check(`${mode} menu does not fill on trusted click or Enter`, (await values(page.session)).p === '');
    await evaluate(page.session, `document.getElementById('cover')?.remove(); for (const d of document.querySelectorAll('html > div')) d.style.removeProperty('opacity'); document.documentElement.style.opacity = ''`);
  }
  if (!(await menus()).length) { menu = await openMenu(page, '#p'); await waitFor(async () => (await text(menu)).includes('Example'), 'rows again'); }
  await menuAct(page, menu, '.login', async () => (await values(page.session)).p === 'mock-password', 'fill once visible again');
  check('the same menu fills once it has been fully visible again', true);

  // Empty state; Escape closes and returns focus to the field.
  await setMock({ scenario: 'empty' });
  menu = await openMenu(page, '#u');
  await waitFor(async () => (await text(menu)).includes(`localhost:${httpsPort}`) && !(await text(menu)).includes(await evaluate(sw, `chrome.i18n.getMessage('loading')`)), 'empty state');
  await sleep(300);
  await shot(page.session, 'menu-empty', await menuClip(page, '#u'), [menu]);
  await key(menu, 'Escape');
  await waitFor(async () => (await menus()).length === 0, 'Escape closes');
  check('no-logins state; Escape closes the menu and returns focus to the field', await evaluate(page.session, `document.activeElement.id === 'u'`));
  menu = await openMenu(page, '#u'); await sleep(300);
  await click(page.session, 900, 600);
  await waitFor(async () => (await menus()).length === 0, 'outside click closes');
  check('a click elsewhere closes the menu', true);

  // App not running, then started from the menu.
  await setMock({ scenario: 'mixed', available: false });
  for (const pid of new Set((await log()).map(entry => entry.pid))) { try { process.kill(pid); } catch {} }
  await sleep(500);
  menu = await openMenu(page, '#u');
  const notRunning = await evaluate(sw, `chrome.i18n.getMessage('appUnavailable')`);
  await waitFor(async () => (await text(menu)).includes(notRunning), 'not-running state');
  await sleep(300);
  await shot(page.session, 'menu-not-running', await menuClip(page, '#u'), [menu]);
  await menuAct(page, menu, '#content .kf-primary', async () => (await log()).some(entry => entry.cmd === 'launch'), 'Open KeeForge');
  await setMock({ scenario: 'mixed', available: true });
  await waitFor(async () => (await text(menu)).includes('Example'), 'logins after launch', 60);
  check('app-not-running state; Open KeeForge sends launch and the menu shows logins once the app runs', true);
  await key(menu, 'Escape'); await waitFor(async () => (await menus()).length === 0, 'close');

  // Main world after a menu has been opened.
  menu = await openMenu(page, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), 'rows');
  check('page cannot reach the menu window, token, text or shadow root while the menu is open', await evaluate(page.session, `(() => { const host = [...document.querySelectorAll('html > div')].at(-1); return window.length === 0 && frames[0] === undefined && host.shadowRoot === null && host.childNodes.length === 0 && !document.querySelector('iframe') && !document.documentElement.innerHTML.includes('inline.html') && !document.body.innerText.includes('Example') && Object.keys(window).every(k => !k.startsWith('__keeforge')) && performance.getEntries().every(e => !e.name.startsWith('chrome-extension:')); })()`));
  await key(menu, 'Escape'); await waitFor(async () => (await menus()).length === 0, 'close');

  // A page listening for every message hears nothing; the frame size does not depend on the rows.
  const spy = await tab(`${secure}/inline-spy.html`);
  const rowsOf = async (session, label) => waitFor(async () => (await text(session)).includes('Example'), label);
  menu = await openMenu(spy, '#u'); await rowsOf(menu, 'spy rows');
  check('with only inline.html web accessible, its script, stylesheets, images and glyph masks still load', await evaluate(menu, `(async () => { const icon = document.querySelector('.brand'); await icon.decode(); const mask = getComputedStyle(document.querySelector('.kf-icon-button .kf-icon')).maskImage; return getComputedStyle(document.querySelector('#viewport')).borderTopLeftRadius === '10px' && getComputedStyle(document.querySelector('.kf-row')).borderTopLeftRadius === '6px' && icon.naturalWidth > 0 && mask.includes('images/') && await new Promise(done => { const image = new Image(); image.onload = () => done(true); image.onerror = () => done(false); image.src = mask.match(/url\\("?([^")]+)/)[1]; }); })()`));
  const size = frame => [Math.round(frame.right - frame.left), Math.round(frame.bottom - frame.top)];
  const withRows = size((await ui(spy.session, 'IFRAME'))[0]);
  await setMock({ scenario: 'empty' }); await waitFor(async () => !(await text(menu)).includes('Example'), 'spy empty');
  const withoutRows = size((await ui(spy.session, 'IFRAME'))[0]);
  check('menu frame size does not depend on the rows', withRows.join() === [MENU.width, MENU.height].join() && withoutRows.join() === withRows.join(), `${withRows} vs ${withoutRows}`);
  await setMock({ scenario: 'locked' }); await waitFor(async () => (await text(menu)).includes(lockedText), 'spy locked');
  await setMock({ scenario: 'mixed' }); await rowsOf(menu, 'spy rows again');
  await key(menu, 'Escape'); await waitFor(async () => (await menus()).length === 0, 'spy Escape');
  menu = await openMenu(spy, '#u'); await rowsOf(menu, 'spy rows for fill');
  await menuAct(spy, menu, '.login', async () => (await values(spy.session)).p === 'mock-password', 'spy fill');
  await waitFor(async () => (await menus()).length === 0, 'spy close on fill');
  check('focus returns to the field after a fill', await evaluate(spy.session, `document.activeElement.id === 'u'`));
  // Alt+Down from the focused field opens the menu without reaching the button.
  await evaluate(spy.session, `document.querySelectorAll('input').forEach(i => i.value = ''); document.getElementById('p').focus()`);
  const menusBefore = new Set((await menus()).map(t => t.targetId));
  for (const type of ['keyDown', 'keyUp']) await send('Input.dispatchKeyEvent', { type, key: 'ArrowDown', code: 'ArrowDown', windowsVirtualKeyCode: 40, modifiers: 1 }, spy.session);
  menu = await attach((await waitFor(async () => (await menus()).find(t => !menusBefore.has(t.targetId)), 'Alt+Down menu')).targetId);
  await rowsOf(menu, 'Alt+Down rows');
  check('Alt+Down in a decorated field opens the menu', true);
  // A second load of the frame (navigated or replaced) closes the menu.
  await evaluate(menu, `location.href = 'about:blank'`).catch(() => {});
  await waitFor(async () => (await ui(spy.session, 'IFRAME')).length === 0, 'close on second load');
  check('the menu closes when its frame loads a second document', true);
  check('a page listening for every message receives nothing through open, state changes, Escape, fill and reload', (await evaluate(spy.session, 'window.__msgs.length')) === 0, JSON.stringify(await evaluate(spy.session, 'window.__msgs')));

  // Moving the form or the whole page after the menu has been visible closes it before a click can land on a row.
  for (const [label, move, undo] of [
    ['form transform', `document.getElementById('f').style.transform = 'translate(60px, 40px)'`, `document.getElementById('f').style.transform = ''`],
    ['page transform', `document.documentElement.style.transform = 'translate(0, 40px)'`, `document.documentElement.style.transform = ''`]
  ]) {
    await evaluate(spy.session, `document.querySelectorAll('input').forEach(i => i.value = '')`);
    menu = await openMenu(spy, '#p'); await rowsOf(menu, 'rows before move'); await sleep(1200);
    const credentialsBefore = (await requests('credential')).length;
    const [frame] = await ui(spy.session, 'IFRAME');
    const point = await evaluate(menu, `(() => { const r = document.querySelector('.login').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()`);
    await evaluate(spy.session, move); await sleep(80);
    await clickInside(spy.session, { left: frame.left + (label === 'form transform' ? 60 : 0), top: frame.top + 40 }, point);
    await sleep(1200);
    check(`${label} under an open menu closes it; a click 80 ms later fills nothing`, (await requests('credential')).length === credentialsBefore && (await values(spy.session)).p === '' && (await menus()).length === 0);
    await evaluate(spy.session, undo); await sleep(300);
  }

  // The page cannot hide the button by making the field's text transparent.
  await evaluate(spy.session, `document.getElementById('u').style.color = 'transparent'`); await sleep(700);
  const invisible = await buttonFor(spy.session, '#u');
  const { object: keyButton } = await send('DOM.resolveNode', { backendNodeId: invisible.id }, spy.session);
  const colour = (await send('Runtime.callFunctionOn', { objectId: keyButton.objectId, functionDeclaration: 'function(){ const s = getComputedStyle(this); return [s.color, s.opacity]; }', returnByValue: true }, spy.session)).result.value;
  const [cr, cg, cb, ca = 1] = colour[0].match(/[\d.]+/g).map(Number);
  check('key button keeps its own visible colour on a transparent-text field', ca === 1 && Number(colour[1]) === 1 && 0.2126 * cr + 0.7152 * cg + 0.0722 * cb < 140, colour.join(' '));
  await shot(spy.session, 'button-transparent-text', await (async () => { const r = await rect(spy.session, '#u'); return { x: r.left - 30, y: r.top - 30, width: 400, height: 110 }; })());
  await send('Target.closeTarget', { targetId: spy.targetId });

  // A page that stops every capture listener it can still cannot keep the menu open.
  const blocking = await tab(`${secure}/inline-block.html`);
  menu = await openMenu(blocking, '#u'); await rowsOf(menu, 'blocking rows'); await sleep(300);
  await click(blocking.session, 900, 600);
  await waitFor(async () => (await menus()).length === 0, 'outside click on blocking page');
  menu = await openMenu(blocking, '#u'); await rowsOf(menu, 'blocking rows again');
  await key(menu, 'Escape');
  await waitFor(async () => (await menus()).length === 0, 'Escape on blocking page');
  check('a page stopping pointerdown/keydown/message/DOMContentLoaded listeners still gets buttons, and outside click and Escape close the menu', await evaluate(blocking.session, `document.activeElement.id === 'u'`));
  await send('Target.closeTarget', { targetId: blocking.targetId });

  // Toolbar popup still works.
  await evaluate(page.session, `document.querySelectorAll('input').forEach(i => i.value = '')`);
  menu = await openMenu(page, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), 'menu before popup');
  await send('Target.activateTarget', { targetId: page.targetId });
  check('toolbar popup opens', (await evaluate(sw, `chrome.action.openPopup().then(() => true)`)) === true);
  await waitFor(async () => (await menus()).length === 0, 'popup selection closes the inline menu');
  check('opening the popup closes an open inline menu instead of leaving it broken', true);
  const popup = await attach((await waitFor(async () => (await send('Target.getTargets')).targetInfos.find(t => t.url === extension + 'popup.html'), 'popup')).targetId);
  await waitFor(async () => (await text(popup)).includes('Example'), 'popup rows');
  await popupLayout(popup, 'logins');
  await evaluate(popup, `document.querySelector('.login').click()`);
  await waitFor(async () => (await values(page.session)).p === 'mock-password', 'popup fill');
  check('toolbar popup lists logins and fills the page', (await values(page.session)).u === 'demo');

  // The real toolbar popup (not a 340 px tab) in each state the mock can drive.
  const killHosts = async () => { for (const pid of new Set((await log()).map(entry => entry.pid))) { try { process.kill(pid); } catch {} } await sleep(500); };
  async function popupIn(state, expected) {
    await send('Target.activateTarget', { targetId: page.targetId });
    await evaluate(sw, `chrome.action.openPopup()`);
    const target = await waitFor(async () => (await send('Target.getTargets')).targetInfos.find(t => t.url === extension + 'popup.html'), 'popup ' + state);
    const session = await attach(target.targetId);
    const wanted = await evaluate(sw, `chrome.i18n.getMessage(${JSON.stringify(expected)})`);
    await waitFor(async () => (await text(session)).includes(wanted), `popup ${state} state`);
    await popupLayout(session, state);
    return { session, targetId: target.targetId };
  }
  const closePopup = async p => { await send('Target.closeTarget', { targetId: p.targetId }); await waitFor(async () => !(await send('Target.getTargets')).targetInfos.some(t => t.url === extension + 'popup.html'), 'popup closed'); };
  await setMock({ scenario: 'locked' }); await closePopup(await popupIn('locked', 'locked'));
  await setMock({ scenario: 'empty' }); await closePopup(await popupIn('empty', 'noLogins'));
  await setMock({ scenario: 'mixed', available: false }); await killHosts();
  const stopped = await popupIn('app-unavailable', 'appUnavailable');
  await evaluate(stopped.session, `document.querySelector('#content .kf-primary').click()`);
  await waitFor(async () => (await log()).some(entry => entry.cmd === 'launch'), 'popup launch');
  await setMock({ scenario: 'mixed', available: true });
  await waitFor(async () => (await text(stopped.session)).includes('Example'), 'popup logins after launch', 60);
  await closePopup(stopped);
  const hostManifest = join(profile, 'NativeMessagingHosts/com.keevault.browser.json'), hostBytes = await readFile(hostManifest);
  await rm(hostManifest); await killHosts();
  const missing = await popupIn('host-missing', 'hostMissing');
  await writeFile(hostManifest, hostBytes);
  await evaluate(missing.session, `document.querySelector('#content .kf-primary').click()`);
  await waitFor(async () => (await text(missing.session)).includes('Example'), 'popup logins after Try again', 60);
  await closePopup(missing);

  // Show-password control and verification-code fixtures.
  const reveal = await tab(`${secure}/inline-reveal.html`);
  const eye = await rect(reveal.session, '#reveal'), eyeButton = await buttonFor(reveal.session, '#p');
  check('button sits left of a site show-password control', eyeButton && eyeButton.right <= eye.left, eyeButton && `${eyeButton.right} <= ${eye.left}`);
  for (const variant of ['inset', 'inset-rtl']) {
    const inset = await tab(`${secure}/inline-reveal.html#${variant}`);
    const site = await rect(inset.session, '#reveal'), ours = await buttonFor(inset.session, '#p');
    check(`button clears a show-password control that covers only part of its place (${variant})`, ours && (ours.right <= site.left || ours.left >= site.right), ours && `${ours.left}-${ours.right}, site ${site.left}-${site.right}`);
    await send('Target.closeTarget', { targetId: inset.targetId });
  }
  const field = await rect(reveal.session, '#u');
  await shot(reveal.session, 'button-show-password', { x: field.left - 30, y: field.top - 70, width: 400, height: 200 });
  await send('Target.closeTarget', { targetId: reveal.targetId });
  const otp = await tab(`${secure}/inline-otp.html`);
  const code = await rect(otp.session, '#c');
  check('button in a stand-alone one-time-code field', !!(await buttonFor(otp.session, '#c')));
  await shot(otp.session, 'button-code', { x: code.left - 30, y: code.top - 120, width: 400, height: 200 });
  await send('Target.closeTarget', { targetId: otp.targetId });

  // A bare input inside a drawn wrapper: the menu lines up with the wrapper, never with a form or a two-field group.
  const boxed = await tab(`${secure}/inline-boxed.html`);
  await narrow(boxed, 1200); menu = await openMenu(boxed, '#u'); await sleep(settle);
  const [level] = await ui(boxed.session, 'IFRAME'), levelBox = await rect(boxed.session, '#ub');
  check('with room beside it, the menu opens level with the drawn box and next to it', Math.abs(level.left - levelBox.right - MENU.margin) < 0.1 && Math.abs(level.top - levelBox.top) < 0.1, `${level.left - levelBox.right} px beside`);
  await shot(boxed.session, 'menu-beside', await menuClip(boxed, '#ub'), [menu]);
  await key(boxed.session, 'Escape'); await waitFor(async () => (await menus()).length === 0, 'Escape beside');
  await narrow(boxed, 600);
  for (const [field, box, edge] of [['#u', '#ub', 'left'], ['#p', '#pb', 'right'], ['#xu', '#x', 'left'], ['#e', '#e', 'left']]) {
    menu = await openMenu(boxed, field); await waitFor(async () => (await text(menu)).includes('Example'), 'rows for ' + field);
    const [frame] = await ui(boxed.session, 'IFRAME'), drawn = await rect(boxed.session, box);
    const gap = frame.top >= drawn.bottom ? frame.top - drawn.bottom : drawn.top - frame.bottom;
    check(`menu lines up with ${box === field ? 'the input itself' : 'the drawn box'} (${field})`, Math.abs(gap - 6) < 0.1 && Math.abs(frame[edge] - drawn[edge]) < 0.1, `gap ${gap}, ${edge} ${frame[edge]} vs ${drawn[edge]}`);
    if (field === '#u') await shot(boxed.session, 'menu-boxed', await menuClip(boxed, '#ub'), [menu]);
    await key(boxed.session, 'Escape'); await waitFor(async () => (await menus()).length === 0, 'boxed Escape');
  }
  // Half of a group of two: its box is the input's own.
  menu = await openMenu(boxed, '#c1'); await sleep(settle);
  const [half] = await ui(boxed.session, 'IFRAME'), halfBox = await rect(boxed.session, '#c1');
  check('a field that shares its drawn box gets the menu beside the input itself', Math.abs(half.left - halfBox.right - MENU.margin) < 0.1 && Math.abs(half.top - halfBox.top) < 0.1, `${half.left - halfBox.right} px beside`);
  await send('Target.closeTarget', { targetId: boxed.targetId });

  // Pages that move a field when it gains or loses focus; the menu waits for it to rest.
  for (const beside of [true, false]) for (const shape of ['float', 'grow', 'error', 'prefix']) {
    const moving = await tab(`${secure}/inline-moves.html#${shape}`); if (!beside) await narrow(moving);
    menu = await openMenu(moving, '#u');
    await waitFor(async () => (await text(menu)).includes('Example'), shape + ' rows');
    await sleep(settle);
    const [frame] = await ui(moving.session, 'IFRAME'), rested = await rect(moving.session, '#u');
    check(`a field that moves with focus (${shape}) keeps its menu, placed from where it rests, ${beside ? 'beside' : 'below'} it`, frame && (beside ? Math.abs(frame.left - rested.right - MENU.margin) < 0.1 && Math.abs(frame.top - rested.top) < 0.1 : Math.abs(frame.top - rested.bottom - 6) < 0.1 && Math.abs(frame.left - rested.left) < 0.1), JSON.stringify([frame, rested]));
    await menuAct(moving, menu, '.login', async () => (await values(moving.session)).p === 'mock-password', shape + ' fill');
    check(`a login fills through that menu (${shape}, ${beside ? 'beside' : 'below'})`, (await values(moving.session)).u === 'demo');
    await send('Target.closeTarget', { targetId: moving.targetId });
  }
  // A viewport with room neither above nor below: the card covers the key, and stays for a field that did not move.
  const low = await tab(`${secure}/inline-spy.html`);
  await send('Emulation.setDeviceMetricsOverride', { width: 700, height: MENU.height + 76, deviceScaleFactor: 2, mobile: false }, low.session); await sleep(700);
  menu = await openMenu(low, '#p'); await waitFor(async () => (await text(menu)).includes('Example'), 'rows in a short viewport');
  await sleep(settle);
  const [lowCard] = await ui(low.session, 'IFRAME'), lowKey = await rect(low.session, '#p');
  check('in a short viewport a field that stays put keeps its menu, although it covers the key', !!lowCard && lowCard.top < (lowKey.top + lowKey.bottom) / 2 && lowCard.bottom > (lowKey.top + lowKey.bottom) / 2, JSON.stringify([lowCard, lowKey]));
  await send('Target.closeTarget', { targetId: low.targetId });
  // Opened with the mouse, the menu never takes focus from the field; the keyboard still reaches it.
  const kept = await tab(`${secure}/inline-moves.html#error`);
  await click(kept.session, ...await evaluate(kept.session, `(() => { const r = document.getElementById('u').getBoundingClientRect(); return [r.left + 20, r.top + 20]; })()`));
  menu = await openMenu(kept, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), 'rows with the field focused');
  await menuAct(kept, menu, '.login', async () => (await values(kept.session)).p === 'mock-password', 'fill with the field focused');
  await waitFor(async () => (await menus()).length === 0, 'close on fill');
  check('opening the menu and filling with the mouse never blurs the field, so the page marks no error', await evaluate(kept.session, `blurs === 0 && document.activeElement.id === 'u' && !document.querySelector('.bad')`), `${await evaluate(kept.session, 'blurs')} blurs`);
  await evaluate(kept.session, `document.getElementById('f').reset()`);
  for (const shape of ['float', 'grow', 'error', 'prefix']) {
    const typed = await tab(`${secure}/inline-moves.html#${shape}`);
    menu = await openMenu(typed, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), shape + ' rows for the arrow key');
    await sleep(settle);
    const pointerMenus = new Set((await menus()).map(t => t.targetId));
    await key(typed.session, 'ArrowDown');
    menu = await attach((await waitFor(async () => (await menus()).find(t => !pointerMenus.has(t.targetId)), shape + ' menu for the arrow key')).targetId);
    await waitFor(() => evaluate(menu, `document.hasFocus()`), 'arrow key moves focus into the menu');
    await ready(menu);
    await key(typed.session, 'Enter'); await sleep(400);
    check(`Enter does nothing before a login is picked (${shape})`, (await values(typed.session)).p === '' && await evaluate(menu, `document.activeElement === document.body`));
    await ready(menu); await key(typed.session, 'ArrowDown');
    await waitFor(() => evaluate(menu, `document.activeElement.matches('.kf-login')`), 'a second arrow key picks the first row');
    await key(typed.session, 'Enter');
    await waitFor(async () => (await values(typed.session)).p === 'mock-password', 'Enter fills');
    check(`an arrow key moves from the field into the menu, another picks the first login, and Enter fills (${shape})`, true);
    await send('Target.closeTarget', { targetId: typed.targetId });
  }
  // Keys a page can ask for as if they moved through its own form.
  const steered = await tab(`${secure}/inline-spy.html`), steeredCredentials = (await requests('credential')).length;
  await evaluate(steered.session, `document.getElementById('u').focus()`);
  await key(steered.session, 'Tab'); await key(steered.session, 'Tab'); await key(steered.session, 'Enter');
  menu = await attach((await waitFor(async () => (await menus())[0], 'menu from Enter on the key button')).targetId);
  await waitFor(async () => (await text(menu)).includes('Example') && await evaluate(menu, 'document.hasFocus()'), 'rows and focus after Enter');
  await ready(menu); await key(steered.session, 'Enter'); await sleep(900);
  check('Tab, Tab, Enter, a pause and Enter fill nothing', (await requests('credential')).length === steeredCredentials && (await values(steered.session)).p === '');
  await key(steered.session, 'Tab');
  check('Tab picks the first login', await evaluate(menu, `document.activeElement.matches('.kf-login')`));
  await key(steered.session, 'Enter'); await waitFor(async () => (await values(steered.session)).p === 'mock-password', 'Enter fills after Tab');
  await send('Target.closeTarget', { targetId: steered.targetId });
  menu = await openMenu(kept, '#u'); await sleep(settle);
  await key(kept.session, 'Escape'); await waitFor(async () => (await menus()).length === 0, 'Escape from the field');
  check('Escape closes the menu while the field has focus', await evaluate(kept.session, `document.activeElement.id === 'u'`));
  await send('Target.closeTarget', { targetId: kept.targetId });
  const restless = await tab(`${secure}/inline-moves.html#restless`);
  await evaluate(restless.session, `document.getElementById('u').focus()`); await sleep(700);
  const credentialsBeforeDrift = (await requests('credential')).length;
  for (const type of ['keyDown', 'keyUp']) await send('Input.dispatchKeyEvent', { type, key: 'ArrowDown', code: 'ArrowDown', windowsVirtualKeyCode: 40, modifiers: 1 }, restless.session);
  await waitFor(async () => (await menus()).length > 0, 'menu for a field that never rests');
  await sleep(1500);
  check('a field that never rests gets no lasting menu and no fill', (await menus()).length === 0 && (await requests('credential')).length === credentialsBeforeDrift);
  await evaluate(restless.session, `document.documentElement.className = ''`); await sleep(700);
  menu = await openMenu(restless, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), 'rows once the field rests');
  check('the menu opens again once that field rests', true);
  await send('Target.closeTarget', { targetId: restless.targetId });

  // Fields added later, scrolling, resizing and hiding.
  const spa = await tab(`${secure}/inline-spa.html`);
  await waitFor(async () => (await visibleButtons(spa.session)).length === 2, 'SPA fields get buttons');
  check('fields inserted later get buttons', true);
  const before = await buttonFor(spa.session, '#p');
  await evaluate(spa.session, 'scrollBy(0, 150)'); await sleep(250);
  const scrolled = await buttonFor(spa.session, '#p');
  check('button follows the field on scroll', scrolled && Math.abs(before.top - 150 - scrolled.top) < 1);
  await send('Emulation.setDeviceMetricsOverride', { width: 700, height: 700, deviceScaleFactor: 2, mobile: false }, spa.session); await sleep(400);
  const resized = await buttonFor(spa.session, '#p'), resizedField = await rect(spa.session, '#p');
  check('button follows the field on resize', resized && Math.abs(resizedField.right - 4 - resized.right) < 1 && resized.left !== scrolled.left);
  await evaluate(spa.session, `document.getElementById('p').style.visibility = 'hidden'`); await sleep(700);
  check('button hides with its field', !(await buttonFor(spa.session, '#p')));
  await send('Target.closeTarget', { targetId: spa.targetId });

  // Cross-origin frame: its own buttons and its own origin.
  const framed = await tab(`http://127.0.0.1:${port}/frames.html`);
  await sleep(500);
  const crossTarget = await waitFor(async () => (await send('Target.getTargets')).targetInfos.find(t => t.type === 'iframe' && t.url === `http://localhost:${port}/frame-login.html`), 'cross-origin frame target');
  const cross = { session: await attach(crossTarget.targetId) }; await send('DOM.enable', {}, cross.session);
  check('cross-origin frame has its own two buttons', (await visibleButtons(cross.session)).length === 2);
  check('same-origin frame buttons are drawn by that frame, parent has none', (await visibleButtons(framed.session)).length === 0);
  const offset = await evaluate(framed.session, `(() => { const r = document.getElementById('cross').getBoundingClientRect(); return [r.left + 2, r.top + 2]; })()`);
  const crossButton = await buttonFor(cross.session, '#u');
  const beforeMenus = new Set((await menus()).map(t => t.targetId));
  await click(framed.session, offset[0] + (crossButton.left + crossButton.right) / 2, offset[1] + (crossButton.top + crossButton.bottom) / 2);
  const crossMenu = await attach((await waitFor(async () => (await menus()).find(t => !beforeMenus.has(t.targetId)), 'cross-frame menu')).targetId);
  await waitFor(async () => (await text(crossMenu)).includes(`localhost:${port}`) && (await text(crossMenu)).includes('Example'), 'cross-frame origin');
  check('cross-origin frame menu is matched with the frame origin', (await requests('matches')).at(-1).origin === `http://localhost:${port}`);
  const [crossFrame] = await ui(cross.session, 'IFRAME');
  const point = await evaluate(crossMenu, `(() => { const r = document.querySelector('.login').getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()`);
  await sleep(settle);
  for (let attempt = 1; attempt <= 2 && (await values(cross.session)).p !== 'mock-password'; ++attempt) {
    if (attempt > 1) await retried('cross-frame fill');
    await clickInside(framed.session, { left: offset[0] + crossFrame.left, top: offset[1] + crossFrame.top }, point);
    await sleep(1200);
  }
  await waitFor(async () => (await values(cross.session)).p === 'mock-password', 'cross-frame fill');
  check('cross-origin frame fills only that frame', (await evaluate(framed.session, `document.getElementById('same').contentDocument.getElementById('p').value`)) === '');
  // The toolbar popup takes focus from the page; the frame whose field the user last clicked must still be the target.
  await send('Target.activateTarget', { targetId: framed.targetId });
  const crossField = await rect(cross.session, '#p');
  await click(framed.session, offset[0] + (crossField.left + crossField.right) / 2 - 30, offset[1] + (crossField.top + crossField.bottom) / 2);
  await waitFor(() => evaluate(cross.session, `document.activeElement?.id === 'p'`), 'cross-frame field focus');
  const matchesBefore = (await requests('matches')).length;
  await evaluate(sw, `chrome.action.openPopup()`);
  const framePopup = await waitFor(async () => (await send('Target.getTargets')).targetInfos.find(t => t.url === extension + 'popup.html'), 'popup over frames');
  const framePopupSession = await attach(framePopup.targetId);
  await waitFor(async () => (await text(framePopupSession)).includes('Example'), 'popup rows for the clicked frame');
  check('toolbar popup targets the child frame whose field was last clicked', (await requests('matches')).length > matchesBefore && (await requests('matches')).at(-1).origin === `http://localhost:${port}`, `page focus while popup is open: ${await evaluate(cross.session, 'document.hasFocus()')}`);
  await closePopup({ targetId: framePopup.targetId });

  // Fields that exist only inside an open shadow root, rendered after load, get buttons with no focus or pointer event.
  const shadowed = await tab(`${secure}/inline-shadow.html`);
  await waitFor(async () => (await visibleButtons(shadowed.session)).length === 2, 'buttons for a late login inside an open shadow root');
  check('open shadow root: a login rendered after load gets its buttons without any interaction', true);
  await waitFor(async () => (await visibleButtons(shadowed.session)).length === 3, 'button for a field added inside the shadow root later');
  check('open shadow root: a field added later inside the root gets its button without any interaction', true);
  await send('Target.closeTarget', { targetId: shadowed.targetId });
  // Right-click menu: a field discovery rejects (partial clip-path) still fills through the browser's KeeForge menu item.
  // The context menu UI cannot be driven, so the worker session dispatches the registered onClicked listener with the data Chrome passes.
  const clipped = await tab(`${secure}/inline-clipped.html`);
  check('right-click: the clipped fields get no key button', (await visibleButtons(clipped.session)).length === 0);
  const rightClick = async (session, x, y) => { for (const type of ['mousePressed', 'mouseReleased']) await send('Input.dispatchMouseEvent', { type, x, y, button: 'right', buttons: 2, clickCount: 1 }, session); };
  const contextClick = async (url, menuItemId) => evaluate(sw, `chrome.tabs.query({}).then(tabs => { const tab = tabs.find(t => t.url === ${JSON.stringify(url)}); chrome.contextMenus.onClicked.dispatch({ menuItemId: ${JSON.stringify(menuItemId)}, frameId: 0, frameUrl: tab.url, pageUrl: tab.url, editable: true }, tab); return true; })`);
  const clippedURL = `${secure}/inline-clipped.html`;
  check('right-click: the menu message alone opens nothing without a right-clicked field', await contextClick(clippedURL, 'fill-password') && (await sleep(800), (await menus()).length === 0));
  const cp = await rect(clipped.session, '#p');
  await rightClick(clipped.session, (cp.left + cp.right) / 2, (cp.top + cp.bottom) / 2);
  await contextClick(clippedURL, 'fill-password');
  menu = await attach((await waitFor(async () => (await menus())[0], 'forced password menu')).targetId);
  await waitFor(async () => (await text(menu)).includes('Example'), 'forced password rows');
  await menuAct(clipped, menu, '.login', async () => (await values(clipped.session)).p === 'mock-password', 'forced password fill');
  check('right-click Fill password: fills only the right-clicked field', JSON.stringify(await values(clipped.session)) === JSON.stringify({ u: '', p: 'mock-password' }), JSON.stringify(await values(clipped.session)));
  const cu = await rect(clipped.session, '#u');
  await rightClick(clipped.session, (cu.left + cu.right) / 2, (cu.top + cu.bottom) / 2);
  await contextClick(clippedURL, 'fill-password');
  menu = await attach((await waitFor(async () => (await menus())[0], 'mismatched kind menu')).targetId);
  const unusable = await evaluate(sw, `chrome.i18n.getMessage('fieldUnusable')`);
  await waitFor(async () => (await text(menu)).includes(unusable), 'unusable field message');
  check('right-click Fill password on a text field: the menu says it cannot be filled and offers no login', !(await text(menu)).includes('Example'));
  await key(menu, 'Escape'); await waitFor(async () => (await menus()).length === 0, 'unusable menu closes');
  await send('Target.closeTarget', { targetId: clipped.targetId });
  // Top layer: fields in a modal dialog, a popover and a fullscreen element get working buttons (real clicks).
  const dialog = await tab(`${secure}/inline-dialog.html`);
  check('modal dialog: buttons only inside the dialog, not on the inert page behind it', !!(await buttonFor(dialog.session, '#u')) && !(await buttonFor(dialog.session, '#behind')));
  await shot(dialog.session, 'button-dialog', await (async () => { const r = await rect(dialog.session, '#u'); return { x: r.left - 40, y: r.top - 40, width: 440, height: 170 }; })());
  menu = await openMenu(dialog, '#p'); await waitFor(async () => (await text(menu)).includes('Example'), 'dialog rows');
  await menuAct(dialog, menu, '.login', async () => (await values(dialog.session)).p === 'mock-password', 'dialog fill');
  check('modal dialog: a real click opens the menu and fills', (await values(dialog.session)).u === 'demo');
  await send('Target.closeTarget', { targetId: dialog.targetId });
  // A transform makes the dialog, popover or page the containing block of fixed elements, and the dialog would clip the card.
  for (const kind of ['dialog', 'popover', 'root', 'zoom-root', 'zoom-body', 'zoom-both', 'zoom-dialog']) {
    const shifted = await tab(`${secure}/inline-shifted.html#${kind}`), field = await rect(shifted.session, '#u'), key = await buttonFor(shifted.session, '#u');
    check(`shifted ${kind}: the key is on its field`, !!key && Math.abs((key.top + key.bottom) / 2 - (field.top + field.bottom) / 2) < 1 && field.right - key.right <= 6, JSON.stringify(key));
    menu = await openMenu(shifted, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), `shifted ${kind} rows`);
    const [card] = await ui(shifted.session, 'IFRAME');
    check(`shifted ${kind}: the whole card is at its field`, Math.abs(card.top - field.top) < 1 && Math.abs(card.left - field.right - MENU.margin) < 1 && Math.abs(card.bottom - card.top - MENU.height) < 1, JSON.stringify([card, field]));
    if (['dialog', 'zoom-root'].includes(kind)) await shot(shifted.session, `menu-shifted-${kind}`, await menuClip(shifted, '#u'), [menu]);
    await menuAct(shifted, menu, '.login', async () => (await values(shifted.session)).p === 'mock-password', `shifted ${kind} fill`);
    check(`shifted ${kind}: a login fills`, (await values(shifted.session)).u === 'demo');
    menu = await openMenu(shifted, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), `shifted ${kind} rows again`);
    await evaluate(shifted.session, `(document.querySelector('body > dialog, body > [popover]') || document.documentElement).style.transform = 'translate(-40%, -40%) scale(1.1)'`);
    await waitFor(async () => (await menus()).length === 0, `close when the ${kind}'s transform changes`);
    check(`shifted ${kind}: the menu closes when the transform changes`, true);
    await send('Target.closeTarget', { targetId: shifted.targetId });
  }
  const popover = await tab(`${secure}/inline-popover.html`);
  menu = await openMenu(popover, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), 'popover rows');
  check('popover: a real click on the button opens the menu', true);
  await send('Target.closeTarget', { targetId: popover.targetId });
  const full = await tab(`${secure}/inline-fullscreen.html`);
  const go = await rect(full.session, '#go'); await click(full.session, (go.left + go.right) / 2, (go.top + go.bottom) / 2);
  await waitFor(() => evaluate(full.session, `document.fullscreenElement?.id === 'full'`), 'fullscreen');
  await sleep(700);
  menu = await openMenu(full, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), 'fullscreen rows');
  check('fullscreen element: a real click on the button opens the menu', true);
  await send('Target.closeTarget', { targetId: full.targetId });

  // Discovery is capped by inputs, not visited elements; first steps and readonly-until-focus passwords are decorated.
  const big = await tab(`${secure}/inline-big.html`);
  check('20,000 elements before the form still leave its fields decorated', !!(await buttonFor(big.session, '#u')) && !!(await buttonFor(big.session, '#p')));
  await send('Target.closeTarget', { targetId: big.targetId });
  const steps = await tab(`${secure}/inline-steps.html`);
  const decorated = {};
  for (const id of ['email', 'q', 'site-search', 'news', 'ru', 'rp']) decorated[id] = !!(await buttonFor(steps.session, '#' + id));
  check('lone e-mail step and readonly-until-focus password decorated; search boxes and newsletter sign-up not', decorated.email && decorated.ru && decorated.rp && !decorated.q && !decorated['site-search'] && !decorated.news, JSON.stringify(decorated));
  menu = await openMenu(steps, '#email'); await waitFor(async () => (await text(menu)).includes('Example'), 'step rows');
  await menuAct(steps, menu, '.login', async () => (await values(steps.session)).email === 'demo', 'user-name step fill');
  check('user-name step fills the user name only', Object.entries(await values(steps.session)).every(([id, value]) => id === 'email' ? value === 'demo' : value === ''));
  menu = await openMenu(steps, '#ru'); await waitFor(async () => (await text(menu)).includes('Example'), 'readonly rows');
  await menuAct(steps, menu, '.login', async () => (await values(steps.session)).rp === 'mock-password', 'readonly password fill');
  check('a readonly-until-focus password is filled after focusing it', (await values(steps.session)).ru === 'demo');
  await send('Target.closeTarget', { targetId: steps.targetId });
  const small = await tab(`http://127.0.0.1:${port}/inline-frames.html`); await sleep(800);
  const smallTargets = (await send('Target.getTargets')).targetInfos.filter(t => t.type === 'iframe' && t.parentFrameId === small.targetId);
  let frameButtons = (await visibleButtons(small.session)).length;
  for (const t of smallTargets) { const s = await attach(t.targetId); await send('DOM.enable', {}, s); frameButtons += (await visibleButtons(s)).length; }
  check('no buttons in a frame too small for the menu or in a sandboxed (opaque-origin) frame', frameButtons === 0, `${frameButtons} buttons, ${smallTargets.length} out-of-process frames`);
  await send('Target.closeTarget', { targetId: small.targetId });

  // Suggesting a password and offering to save a submitted login (#357).
  const signup = await tab(`${secure}/inline-signup.html`);
  const press = async (session, selector) => { const r = await rect(session, selector); await click(session, (r.left + r.right) / 2, (r.top + r.bottom) / 2); };
  const type = (session, values) => evaluate(session, `for (const [id, value] of Object.entries(${JSON.stringify(values)})) document.getElementById(id).value = value`);
  check('new-password and confirmation fields get the key button', !!(await buttonFor(signup.session, '#p')) && !!(await buttonFor(signup.session, '#c')));
  const suggestText = await evaluate(sw, `chrome.i18n.getMessage('suggestPassword')`);
  menu = await openMenu(signup, '#p'); await waitFor(async () => (await text(menu)).includes(suggestText) && (await text(menu)).includes('Example'), 'suggest action above the logins');
  await sleep(400); await shot(signup.session, 'menu-suggest', await menuClip(signup, '#p'), [menu]);
  check('the suggestion is one footer row under the logins, not a button in the list', await evaluate(menu, `document.querySelector('#footer:not([hidden]) .kf-suggest')?.getBoundingClientRect().top > document.querySelector('#content .kf-login').getBoundingClientRect().top && !document.querySelector('#content .kf-primary')`));
  await menuAct(signup, menu, '#footer .kf-suggest', async () => (await values(signup.session)).c === 'mock-generated-password', 'suggest a strong password');
  const suggested = await values(signup.session);
  check('Suggest a strong password fills the new password and its confirmation only, from a generate request for the page origin', suggested.p === 'mock-generated-password' && suggested.c === 'mock-generated-password' && suggested.e === '' && suggested.sp === '' && (await requests('generate')).every(r => r.origin === secure) && (await requests('generate')).length === 1, JSON.stringify(suggested));
  await waitFor(async () => (await menus()).length === 0, 'close after suggesting');
  await type(signup.session, { fu: 'wrong-user', fp: 'wrong-password' }); await press(signup.session, '#failgo');
  await sleep(11500);
  check('a sign-in whose form stays on screen for 10 s sends no save', (await requests('save')).length === 0);
  await type(signup.session, { su: 'typed-user', sp: 'typed-password' }); await press(signup.session, '#spago');
  await waitFor(async () => (await requests('save')).length === 1, 'save after the script sign-in', 40);
  const typed = (await requests('save'))[0];
  check('a script sign-in that removes its form sends one save with the typed login for the page origin', typed.origin === secure && typed.username === 'typed-user' && typed.passwordLength === 'typed-password'.length, JSON.stringify(typed));
  await type(signup.session, { e: 'new@example.com' }); await press(signup.session, '#go');
  await waitFor(async () => (await requests('save')).length === 2, 'save after the sign-up navigates', 40);
  const created = (await requests('save'))[1];
  check('a sign-up that navigates sends one save with the e-mail and the generated password', created.origin === secure && created.username === 'new@example.com' && created.passwordLength === 'mock-generated-password'.length, JSON.stringify(created));
  await send('Target.closeTarget', { targetId: signup.targetId });

  // The password step after a first step, which the live site sweep never reaches because it submits nothing.
  for (const mode of ['swap', 'slide', 'fold', 'page']) {
    const two = await tab(`${secure}/two-steps.html#${mode}`), next = async () => { const r = await rect(two.session, '#next'); await click(two.session, (r.left + r.right) / 2, (r.top + r.bottom) / 2); };
    menu = await openMenu(two, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), mode + ' first step');
    await menuAct(two, menu, '.login', async () => (await values(two.session)).u === 'demo', mode + ' user name');
    check(`two steps (${mode}): the first gets the user name only, and no key where the password will be`, !(await values(two.session)).p && (await visibleButtons(two.session)).length === 1);
    await waitFor(async () => (await menus()).length === 0, 'close on fill'); await next();
    await waitFor(async () => await evaluate(two.session, `(document.getElementById('p')?.getBoundingClientRect().height ?? 0) > 20 && !document.getAnimations().length`) && await buttonFor(two.session, '#p'), mode + ' key on the password');
    await sleep(settle); // The first step's key can stand here until the next scan, at most half a second.
    menu = await openMenu(two, '#p'); await waitFor(async () => (await text(menu)).includes('Example'), mode + ' second step');
    await menuAct(two, menu, '.login', async () => (await values(two.session)).p === 'mock-password', mode + ' password');
    check(`two steps (${mode}): the password step gets a key, a menu and the password`, (await values(two.session)).u === 'demo' && (await visibleButtons(two.session)).length === 1);
    const saves = (await requests('save')).length; await waitFor(async () => (await menus()).length === 0, 'close on fill'); await next();
    await waitFor(async () => (await requests('save')).length > saves, mode + ' save');
    check(`two steps (${mode}): the sign-in is offered for saving once`, await evaluate(two.session, 'signedIn') === 1 && (await requests('save')).length === saves + 1, JSON.stringify((await requests('save')).at(-1)));
    await send('Target.closeTarget', { targetId: two.targetId });
  }

  // Local copies of login forms whose sites show the site sweep a bot check. They say nothing about the live sites' later changes.
  for (const [name, box, fields] of [['imdb', '#u', { u: 'demo', p: 'mock-password' }], ['zillow', '#box', { u: 'demo' }]]) {
    const copy = await tab(`${secure}/copy-${name}.html`), ids = Object.keys(fields);
    const drawn = await rect(copy.session, box), keys = (await Promise.all(ids.map(id => buttonFor(copy.session, '#' + id)))).filter(Boolean);
    check(`copy of ${name}: a key in each login field and nowhere else`, keys.length === ids.length && (await visibleButtons(copy.session)).length === ids.length);
    menu = await openMenu(copy, '#u'); await waitFor(async () => (await text(menu)).includes('Example'), name + ' rows'); await sleep(settle);
    const [card] = await ui(copy.session, 'IFRAME');
    check(`copy of ${name}: the menu opens beside the field as drawn`, Math.abs(card.left - drawn.right - MENU.margin) < 0.1 && Math.abs(card.top - drawn.top) < 0.1, `${card.left - drawn.right} px beside`);
    await menuAct(copy, menu, '.login', async () => (await values(copy.session)).u === 'demo', name + ' fill');
    const filled = await values(copy.session); check(`copy of ${name}: a login fills`, ids.every(id => filled[id] === fields[id]));
    await send('Target.closeTarget', { targetId: copy.targetId });
  }

  // Embedding: only the content-script iframe may load inline.html.
  const prober = await tab(`${secure}/login.html`);
  await evaluate(prober.session, `for (const name of ['popup.html', 'pair.html', 'inline.html#x']) { const f = document.createElement('iframe'); f.src = ${JSON.stringify(extension)} + name; document.body.append(f); }`);
  await sleep(1200);
  const probes = (await send('Target.getTargets')).targetInfos.filter(t => t.type === 'iframe' && t.parentFrameId === prober.targetId).map(t => t.url);
  const fetched = await evaluate(prober.session, `Promise.all(['popup.html', 'pair.html', 'inline.html'].map(n => fetch(${JSON.stringify(extension)} + n).then(() => 'loaded', () => 'blocked')))`);
  check('a web page cannot frame or fetch popup.html, pair.html or the static inline.html URL', probes.length === 3 && probes.every(url => url === 'chrome-extension://invalid/') && fetched.every(r => r === 'blocked'), probes.join(' '));
  const top = await tab(extension + 'inline.html#forged-token');
  check('top-level inline.html is inert', await evaluate(top.session, `document.querySelectorAll('button').length === 0`));
  report();
} catch (error) {
  console.error(error); console.error('mock log tail', JSON.stringify((await log()).slice(-12))); process.exitCode = 1;
} finally {
  await chrome.stop();
  for (const pid of new Set((await log()).map(entry => entry.pid))) { try { process.kill(pid); } catch {} }
  for (const server of servers) server.close();
  await removeProfile(profile);
}
