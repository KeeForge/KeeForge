#!/usr/bin/env node
// Development only: installs build/firefox temporarily in a disposable headless Firefox over WebDriver BiDi and checks the
// in-field button and menu embedding on loopback pages. No native host is registered (Firefox reads only the real
// per-user folder), so the menu shows its host-missing state. Run tools/build.sh first.
import { spawn } from 'node:child_process';
import { createServer } from 'node:http';
import { mkdtemp, readFile, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, basename } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import assert from 'node:assert/strict';
import { firefoxPath, extensionDir } from './chrome-cdp.mjs';
import { MENU } from './menu-size.mjs';
const root = fileURLToPath(new URL('..', import.meta.url));
const sleep = ms => new Promise(done => setTimeout(done, ms));
const profile = await mkdtemp(join(tmpdir(), 'keeforge-firefox-'));
await writeFile(join(profile, 'user.js'), ['browser.shell.checkDefaultBrowser', 'datareporting.policy.dataSubmissionEnabled', 'app.update.enabled', 'browser.startup.homepage_override.mstone'].map(name => `user_pref("${name}", ${name.endsWith('mstone') ? '"ignore"' : 'false'});`).join('\n') + '\nuser_pref("extensions.originControls.grantByDefault", true);\n');
const server = createServer(async (request, response) => {
  try { const body = await readFile(join(root, 'test/pages', basename(new URL(request.url, 'http://localhost').pathname))); response.writeHead(200, { 'content-type': 'text/html' }); response.end(body); }
  catch { response.writeHead(404); response.end(); }
});
await new Promise(done => server.listen(0, '127.0.0.1', done));
const port = server.address().port, debugPort = 9300 + Math.floor(Math.random() * 500);
const firefox = spawn(firefoxPath(), ['--headless', '--no-remote', '--profile', profile, '--remote-debugging-port', String(debugPort), '--remote-allow-system-access', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'], env: { ...process.env, MOZ_REMOTE_ALLOW_SYSTEM_ACCESS: '1' } });
firefox.stderr.resume();
let socket;
for (let i = 0; i < 60 && !socket; i++) { await sleep(500); try { socket = await new Promise((done, fail) => { const ws = new WebSocket(`ws://127.0.0.1:${debugPort}/session`); ws.onopen = () => done(ws); ws.onerror = fail; }); } catch {} }
if (!socket) { firefox.kill('SIGKILL'); server.close(); await rm(profile, { recursive: true, force: true }); throw Error(`Firefox (${firefoxPath()}) did not open WebDriver BiDi`); }
let nextId = 0; const pending = new Map();
socket.onmessage = event => { const message = JSON.parse(event.data); const waiter = message.id && pending.get(message.id); if (waiter) { pending.delete(message.id); message.type === 'error' ? waiter.reject(Error(`${message.error}: ${message.message}`)) : waiter.resolve(message.result); } };
const command = (method, params = {}) => new Promise((resolve, reject) => { const id = ++nextId, timer = setTimeout(() => { pending.delete(id); reject(Error('timeout: ' + method)); }, 15000); pending.set(id, { resolve: v => { clearTimeout(timer); resolve(v); }, reject: e => { clearTimeout(timer); reject(e); } }); socket.send(JSON.stringify({ id, method, params })); });
const evaluate = async (context, expression) => { const r = await command('script.evaluate', { expression, target: { context }, awaitPromise: true, resultOwnership: 'none' }); if (r.type === 'exception') throw Error(r.exceptionDetails.text); return r.result.value; };
const results = [];
const check = (name, value, detail = '') => { assert.ok(value, name + (detail ? ': ' + detail : '')); results.push(name); console.log('PASS ' + name + (detail ? ` (${detail})` : '')); };
async function waitFor(fn, label) { for (let i = 0; i < 60; i++) { try { const value = await fn(); if (value) return value; } catch {} await sleep(100); } throw Error('timeout waiting for ' + label); }
try {
  await command('session.new', { capabilities: {} });
  const { extension } = await command('webExtension.install', { extensionData: { type: 'path', path: extensionDir(root, 'build/firefox') } });
  check('build/firefox installs as a temporary add-on', !!extension, extension);
  // The startup tab never gets focus in headless Firefox (no :focus, focus or blur); a new one does.
  const context = (await command('browsingContext.create', { type: 'tab' })).context;
  // No room beside the fixtures' fields, so that the menu opens below or above them; the checks beside a field widen it.
  const width = value => command('browsingContext.setViewport', { context, viewport: { width: value, height: 900 } });
  await width(700);
  await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-spy.html`, wait: 'complete' });
  await sleep(1500);
  const field = JSON.parse(await evaluate(context, `JSON.stringify(document.getElementById('u').getBoundingClientRect())`));
  const x = Math.round(field.right - 14), y = Math.round(field.top + field.height / 2);
  check('the key button is drawn at the field\'s trailing edge (hit-test finds our host)', await evaluate(context, `document.elementFromPoint(${x}, ${y}) === document.documentElement.lastElementChild && document.documentElement.lastElementChild.shadowRoot === null`));
  await command('input.performActions', { context, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [{ type: 'pointerMove', x, y }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }] }] });
  const menu = await waitFor(async () => (await command('browsingContext.getTree', { root: context })).contexts[0].children.find(c => c.url.startsWith('moz-extension://') && c.url.includes('/inline.html#')), 'menu frame');
  check('a trusted click embeds the inline menu frame', true, menu.url.replace(/#.*/, '#<token>').replace(/\/\/[^/]+/, '//<uuid>'));
  const menuText = await waitFor(async () => { const text = await evaluate(menu.context, 'document.body.innerText'); return text.includes('KeeForge') && !text.includes('…') && text; }, 'menu state');
  check('the menu renders a state with its stylesheets and image loaded', await evaluate(menu.context, `getComputedStyle(document.querySelector('#viewport')).borderTopLeftRadius === '10px' && document.querySelector('.brand').naturalWidth > 0`), menuText.replace(/\s+/g, ' '));
  check('Firefox lacks visibility tracking (one-click fill is an accepted risk there)', !(await evaluate(menu.context, `'isVisible' in IntersectionObserverEntry.prototype`)));
  await sleep(1500);
  const seen = await evaluate(context, `JSON.stringify({ messages: window.__msgs, frames: window.length, entries: performance.getEntries().map(e => e.name).filter(n => n.includes('moz-extension')), html: document.documentElement.outerHTML.includes('moz-extension') })`);
  const page = JSON.parse(seen);
  check('the page receives no message and sees no extension URL (no per-install UUID)', page.messages.length === 0 && page.entries.length === 0 && !page.html, seen);
  check('window.frames does not expose the menu frame', page.frames === 0, String(page.frames));
  check('the menu frame is still open after loading (one load event, so the second-load guard does not misfire)', (await command('browsingContext.getTree', { root: context })).contexts[0].children.some(c => c.context === menu.context));
  const uuid = menu.url.split('/')[2];
  await command('browsingContext.navigate', { context, url: `http://localhost:${port}/login.html`, wait: 'complete' });
  const loads = await evaluate(context, `Promise.all(['theme.css', 'src/inline.js', 'images/icon.svg', 'popup.html'].map(n => new Promise(done => { const l = document.createElement('link'); l.rel = 'stylesheet'; l.href = 'moz-extension://${uuid}/' + n; l.onload = () => done(n + ':loaded'); l.onerror = () => done(n + ':blocked'); document.head.append(l); }))).then(String)`);
  check('even with the UUID, a page cannot load anything but inline.html', !loads.includes(':loaded'), loads);
  await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-signup.html`, wait: 'complete' });
  await sleep(1500);
  const fresh = JSON.parse(await evaluate(context, `JSON.stringify(document.getElementById('p').getBoundingClientRect())`));
  check('a new-password field gets the key button', await evaluate(context, `document.elementFromPoint(${Math.round(fresh.right - 14)}, ${Math.round(fresh.top + fresh.height / 2)}) === document.documentElement.lastElementChild`));
  // Clicks a field's key button and reports whether its menu frame is still there, and hit-tests as ours, a second later.
  const menuFrames = async () => (await command('browsingContext.getTree', { root: context })).contexts[0].children.filter(c => c.url.includes('/inline.html#'));
  const clickKey = async id => {
    const r = JSON.parse(await evaluate(context, `JSON.stringify(document.getElementById('${id}').getBoundingClientRect())`));
    await command('input.performActions', { context, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [{ type: 'pointerMove', x: Math.round(r.right - 14), y: Math.round(r.top + r.height / 2) }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }] }] });
    await waitFor(async () => (await menuFrames()).length > 0, 'menu frame for ' + id);
    await sleep(1000);
    return (await menuFrames()).length === 1;
  };
  const ours = (x, y) => evaluate(context, `document.elementFromPoint(${x}, ${y}) === document.documentElement.lastElementChild`);
  const rectOf = async selector => JSON.parse(await evaluate(context, `JSON.stringify(document.querySelector('${selector}').getBoundingClientRect())`));
  for (const shape of ['float', 'grow', 'error', 'prefix']) {
    await command('browsingContext.navigate', { context, url: 'about:blank', wait: 'complete' });
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-moves.html#${shape}`, wait: 'complete' });
    await sleep(1500);
    const open = await clickKey('u'), r = await rectOf('#u');
    check(`a field that moves with focus (${shape}) keeps its menu, placed from where it rests`, open && await ours(r.left + 20, r.bottom + 9) && !(await ours(r.left + 20, r.bottom + 4)));
  }
  await width(1100);
  for (const shape of ['float', 'error']) {
    await command('browsingContext.navigate', { context, url: 'about:blank', wait: 'complete' });
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-moves.html#${shape}`, wait: 'complete' });
    await sleep(1500);
    const open = await clickKey('u'), r = await rectOf('#u');
    check(`with room beside it, a field that moves with focus (${shape}) gets its menu there`, open && await ours(r.right + MENU.margin + 3, r.top + 20) && !(await ours(r.right + 4, r.top + 20)) && !(await ours(r.left + 20, r.bottom + 9)));
  }
  for (const beside of [true, false]) for (const delay of ['capture', 0, 40, 60, 200, 500]) {
    await width(beside ? 1100 : 700);
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-spy.html`, wait: 'complete' });
    await evaluate(context, `document.body.style.marginTop = '300px'`); await sleep(1500);
    const r = await rectOf('#u'), x = Math.round(r.right - 14), y = Math.round(r.top + r.height / 2);
    await evaluate(context, `addEventListener('click', () => { window.moved = true; const move = () => { document.getElementById('f').style.transform = 'translate(${beside ? x - r.right - MENU.margin - 100 : x - r.left - 100}px, ${beside ? y - r.top - MENU.height / 2 : y - r.bottom - MENU.gap - MENU.height / 2}px)'; }; ${delay === 'capture' ? 'move()' : `setTimeout(move, ${delay})`}; }, { capture: true, once: true })`);
    await command('input.performActions', { context, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [{ type: 'pointerMove', x, y }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }] }] });
    await sleep(1500);
    const shown = (await menuFrames()).length, under = await ours(x, y);
    check(`a field moved ${delay === 'capture' ? 'in the page\'s own click listener' : delay + ' ms after the click'} does not put the menu under the resting cursor (${beside ? 'beside' : 'below'} the field)`, await evaluate(context, 'window.moved === true') && !shown && !under, `card ${shown ? 'shown' : 'closed'}, ${under ? 'under' : 'not under'} the cursor`);
  }
  for (const [by, below, kept] of [[40, 28, false], [100, 60, false], [300, 200, false], [8, -100, true], [0, -100, true]]) {
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-spy.html`, wait: 'complete' });
    await sleep(1500);
    const r = await rectOf('#u'), to = { x: Math.round(r.left + 100), y: Math.round(r.bottom + MENU.gap + MENU.height + below) };
    await evaluate(context, `addEventListener('click', () => setTimeout(() => { document.getElementById('f').style.transform = 'translateY(${by}px)'; }, 20), { capture: true, once: true }); addEventListener('pointermove', e => { window.reached = e.clientY; })`);
    await command('input.performActions', { context, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [{ type: 'pointerMove', x: Math.round(r.right - 14), y: Math.round(r.top + r.height / 2) }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }, { type: 'pointerMove', ...to }] }] });
    await sleep(1200);
    const shown = (await menuFrames()).length === 1, under = await ours(to.x, to.y);
    check(`a field moved ${by} px during the wait, with the card then over a cursor that also moved, ${kept ? 'keeps its' : 'gets no'} menu`, await evaluate(context, 'window.reached') === to.y && shown === kept && under === kept, shown ? 'shown' : 'closed');
  }
  await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-boxed.html`, wait: 'complete' });
  await sleep(1500);
  const boxOpen = await clickKey('u'), drawn = await rectOf('#ub');
  check('the menu lines up with the drawn box around a bare input', boxOpen && await ours(drawn.left + 3, drawn.bottom + 20) && !(await ours(drawn.left + 20, drawn.bottom + 4)));
  await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-reveal.html#inset`, wait: 'complete' });
  await sleep(1500);
  const site = await rectOf('#reveal');
  check('the key button clears a show-password control that covers only part of its place', await evaluate(context, `document.elementFromPoint(${site.left + 1}, ${site.top + 10}).id === 'reveal'`) && await ours(site.left - 14, site.top + 10));
  await command('browsingContext.navigate', { context, url: 'about:blank', wait: 'complete' });
  await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-moves.html#error`, wait: 'complete' });
  await sleep(1500);
  // This check has no native host: a menu given canned logins, and every message it then sends.
  const stub = frame => evaluate(frame.context, `window.sent = []; const real = chrome.runtime.sendMessage.bind(chrome.runtime); chrome.runtime.sendMessage = async m => { if (m.action === 'pointer') return real(m); sent.push(m.action); return m.action === 'state' ? { ok: true, origin: 'https://example.com', kind: 'login', locked: 0, entries: [{ entry: 'e', db: 'd', title: 'Example', username: 'demo', exact: true, hasTotp: false }] } : { ok: true }; }; 0`);
  const press = (x, y) => command('input.performActions', { context, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [{ type: 'pointerMove', x: Math.round(x), y: Math.round(y) }, { type: 'pointerDown', button: 0 }, { type: 'pause', duration: 80 }, { type: 'pointerUp', button: 0 }] }] });
  const entry = await rectOf('#u'); await press(entry.left + 20, entry.top + 20);
  await clickKey('u'); const placed = await rectOf('#u'), [opened] = await menuFrames();
  await stub(opened); // the host-missing state has no button to press
  await waitFor(() => evaluate(opened.context, `!!document.querySelector('.kf-login')`), 'logins in the menu');
  const inMenu = JSON.parse(await evaluate(opened.context, `window.presses = 0; addEventListener('click', () => ++presses, true); JSON.stringify(document.querySelector('.kf-login').getBoundingClientRect())`));
  await press(placed.left + inMenu.left + inMenu.width / 2, placed.bottom + 6 + inMenu.top + inMenu.height / 2);
  await sleep(300);
  check('opening the menu and pressing a button in it with the mouse never blurs the field', await evaluate(opened.context, 'presses') === 1 && await evaluate(context, `blurs === 0 && document.activeElement.id === 'u'`), `${await evaluate(context, 'blurs')} blurs`);
  for (const shape of ['float', 'grow', 'error', 'prefix']) {
    await command('browsingContext.navigate', { context, url: 'about:blank', wait: 'complete' });
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-moves.html#${shape}`, wait: 'complete' });
    await sleep(1500);
    await clickKey('u');
    await command('input.performActions', { context, actions: [{ type: 'key', id: 'keys', actions: [{ type: 'keyDown', value: '\uE015' }, { type: 'keyUp', value: '\uE015' }] }] });
    await sleep(1500);
    const rested = await rectOf('#u');
    check(`an arrow key then moves focus into the menu, which stays (${shape})`, (await menuFrames()).length === 1 && await ours(rested.left + 20, rested.bottom + 9) && await evaluate(context, `document.activeElement === document.documentElement.lastElementChild`));
  }
  const fills = frame => evaluate(frame.context, `sent.filter(action => action === 'fill').length`);
  const typeKeys = (...values) => command('input.performActions', { context, actions: [{ type: 'key', id: 'keys', actions: values.flatMap(value => [{ type: 'keyDown', value }, { type: 'keyUp', value }, { type: 'pause', duration: 50 }]) }] });
  const TAB = '\uE004', ENTER = '\uE007', DOWN = '\uE015';
  await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-spy.html`, wait: 'complete' });
  await sleep(1500);
  await evaluate(context, `document.getElementById('u').focus()`); await typeKeys(TAB, TAB, ENTER);
  const [steered] = await waitFor(async () => { const frames = await menuFrames(); return frames.length && frames; }, 'menu from Enter on the key button');
  await sleep(300); await stub(steered); await sleep(2000);
  await typeKeys(ENTER); await sleep(300);
  check('Tab, Tab, Enter, a pause and Enter fill nothing', await fills(steered) === 0 && await evaluate(steered.context, `document.hasFocus() && !!document.querySelector('.kf-login')`));
  const aim = await evaluate(steered.context, `(() => { const r = document.querySelector('.kf-login').getBoundingClientRect(); return (r.top + r.bottom) / 2; })()`);
  await typeKeys(DOWN, ENTER); await sleep(300);
  check('an arrow key picks the first login, and Enter fills it', await fills(steered) === 1);
  const mouse = (...actions) => command('input.performActions', { context, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions }] });
  const to = (x, y) => ({ type: 'pointerMove', x: Math.round(x), y: Math.round(y) }), wait = duration => ({ type: 'pause', duration }), down = [{ type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }];
  for (const pointerType of ['touch', 'mouse']) {
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-spy.html`, wait: 'complete' });
    await sleep(1000);
    const r = await rectOf('#u'), tap = (x, y) => command('input.performActions', { context, actions: [{ type: 'pointer', id: pointerType + '2', parameters: { pointerType }, actions: [to(x, y), ...down] }] });
    await tap(r.right - 14, r.top + r.height / 2);
    const [tapped] = await waitFor(async () => { const frames = await menuFrames(); return frames.length && frames; }, 'menu');
    await sleep(300); await stub(tapped); await sleep(1600);
    await tap(r.left + 150, r.bottom + MENU.gap + aim); await sleep(300);
    check(pointerType === 'touch' ? 'taps open the menu and fill' : 'a cursor that jumps from the key onto a login fills', await fills(tapped) === 1, `${await fills(tapped)} fills`);
  }
  for (const kind of ['dialog', 'popover', 'root', 'zoom-root', 'zoom-body', 'zoom-both', 'zoom-dialog']) {
    await command('browsingContext.navigate', { context, url: 'about:blank', wait: 'complete' });
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-shifted.html#${kind}`, wait: 'complete' });
    await sleep(1000);
    const r = await rectOf('#u'), hosted = (x, y) => evaluate(context, `(() => { const e = document.elementFromPoint(${x}, ${y}); return !!e && getComputedStyle(e).position === 'fixed' && e.childNodes.length === 0 && e.localName === 'div'; })()`);
    const drawn = await hosted(r.right - 14, r.top + r.height / 2);
    await mouse(to(r.right - 14, r.top + r.height / 2), ...down); await sleep(1200);
    check(`shifted ${kind}: the key is on its field and the whole card below it`, drawn && (await menuFrames()).length === 1 && await hosted(r.left + 20, r.bottom + 9) && await hosted(r.left + 20, r.bottom + MENU.gap + MENU.height - 8) && !(await hosted(r.left + 20, r.bottom + 4)));
  }
  for (const [mode, delay] of [['root', -1], ['root', 0], ['root', 60], ['bare', -1], ['bare', 60], ['zoom', -1], ['zoom', 60], ['side', -1], ['side', 60]]) {
    await width(mode === 'side' ? 1100 : 700);
    await command('browsingContext.navigate', { context, url: 'about:blank', wait: 'complete' });
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-aim.html#${mode},${delay}`, wait: 'complete' });
    await sleep(1000);
    const r = await rectOf('#u'), x = r.right - 14, y = r.top + r.height / 2;
    await mouse(to(x, y), ...down); await sleep(1200);
    const after = await rectOf('#u'), shown = (await menuFrames()).length;
    check(`a page ${mode === 'zoom' ? 'zoomed' : 'transformed'} ${delay < 0 ? 'in its own click listener' : delay + ' ms after the click'} does not carry the card under the cursor (${mode === 'bare' ? 'field carried along' : 'field kept in place'}, ${mode})`, await evaluate(context, 'aimed') && (mode === 'bare' || (Math.abs(after.left - r.left) < 0.1 && Math.abs(after.top - r.top) < 0.1)) && !shown, shown ? 'shown' : 'closed');
  }
  {
    const delay = 300;
    await command('browsingContext.navigate', { context, url: 'about:blank', wait: 'complete' });
    const [x, y] = [800, 350]; await width(1100);
    await command('browsingContext.navigate', { context, url: `http://localhost:${port}/inline-aim.html#frame,${delay},${aim},${x}`, wait: 'complete' });
    await sleep(1000);
    const r = await rectOf('#u');
    await mouse(to(r.right - 14, r.top + r.height / 2), ...down, wait(150), to(x - 60, y), wait(16), to(x - 30, y), wait(16), to(x, y));
    await sleep(800);
    const [blind] = await waitFor(async () => { const frames = await menuFrames(); return frames.length && frames; }, 'menu under the cursor');
    await stub(blind); await sleep(1500);
    const under = await ours(x, y);
    await mouse(to(x, y), ...down); await sleep(300);
    await mouse(...[4, 8, 12, 16, 20].flatMap(step => [to(x + step, y), wait(16)]), ...down); await sleep(300);
    const early = await fills(blind);
    await mouse(to(x + 220, y), wait(50), to(x, y), ...down); await sleep(300);
    check(`a menu aimed at a cursor in the page's own frame refuses its clicks, at rest and after a 20 px drift, until the cursor was seen outside it (${delay} ms)`, under && early === 0 && await fills(blind) === 1, `${early} fills, then ${await fills(blind)}`);
  }
  await command('browsingContext.navigate', { context, url: `http://localhost:${port}/thin-password.html`, wait: 'complete' });
  await sleep(1500);
  const keyAt = id => evaluate(context, `(() => { const r = document.getElementById('${id}').getBoundingClientRect(); return document.elementFromPoint(r.right - 14, r.top + r.height / 2) === document.documentElement.lastElementChild; })()`);
  check('an e-mail step gets the key button, the one-pixel password field beside it does not', await keyAt('u') && !(await keyAt('p')));
  // The shipped function in its own sandbox: this check has no native host, so the menu cannot fill.
  const { fillDocument } = await import(pathToFileURL(join(extensionDir(root, 'build/firefox'), 'src/fill.js')));
  const step = await command('script.evaluate', { expression: `(() => { const run = ${fillDocument}; return JSON.stringify([run(location.origin, { username: 'alice', password: 'secret' }, false, run().token), document.getElementById('u').value, document.getElementById('p').value]); })()`, target: { context, sandbox: 'keeforge-check' }, awaitPromise: true });
  check('that step reports the user name it filled and leaves the password field empty', step.result?.value === JSON.stringify([{ username: true, password: false, totp: false }, 'alice', '']), JSON.stringify(step.result?.value));
  console.log(`${results.length} Firefox checks passed`);
} catch (error) { console.error(error); process.exitCode = 1; }
finally {
  try { socket?.close(); } catch {}
  firefox.kill('SIGTERM'); await Promise.race([new Promise(done => firefox.once('exit', done)), sleep(4000).then(() => firefox.kill('SIGKILL'))]);
  server.close(); await rm(profile, { recursive: true, force: true });
}
