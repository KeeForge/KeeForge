#!/usr/bin/env node
// The Firefox counterpart of e2e-browser.mjs, over WebDriver BiDi: drives this extension in a disposable headless
// Firefox against a real native host, for the release tour's MacTourFirefoxUITests. Same commands, except `popup`:
// BiDi cannot open a toolbar popup. Started the same way (e2e-client-launcher.sh, outside the runner's sandbox).
// Firefox reads per-user native hosts only from ~/Library/Application Support/Mozilla/NativeMessagingHosts, whatever
// its profile, so `start` puts this run's manifest there, keeping an existing one, and `quit` puts that one back.
// With --installed-manifest the one KeeForge installed there is used as it is. --extension loads that unpacked
// Firefox build instead of building this source tree.
// The login page is https://<domain>:<port>: network.dns.localDomains maps the name to loopback and the BiDi session
// accepts this run's throwaway certificate.
// Exit codes: 0 after "quit" or stdin end, 2 bad arguments or host not executable.
import { spawn, execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdtemp, mkdir, writeFile, rename, rm } from 'node:fs/promises';
import { createServer as createHttpsServer } from 'node:https';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { root, sleep, findFirefox, localFs, makeCertificate, pagesHandler, listen } from './chrome-cdp.mjs';
import { option, account, browserEnvironment, hostArgument, emit, note, need, settle, browserMissing, MENU_SNAPSHOT, menuReport, rowPosition, rowSelector,
  PAIRING_CODE, PAIRING_STATE, PAGE_INPUTS, CLEAR_INPUTS, fieldReport, waitForMenu, probeHost, serveCommands } from './e2e-driver.mjs';

const hostPath = hostArgument('e2e-firefox.mjs'), domain = option('--domain') ?? 'alpha.example.com';
const discovery = findFirefox({ explicit: option('--browser') || process.env.FIREFOX, home: account.homedir, fs: localFs });
emit({ event: 'driver-ready', parentSandboxed: 'APP_SANDBOX_CONTAINER_ID' in process.env, browser: discovery.browser, searched: discovery.searched });

const GECKO_ID = 'browser-extension@keeforge.com';
const manifest = join(account.homedir, 'Library/Application Support/Mozilla/NativeMessagingHosts/com.keevault.browser.json');
const keptManifest = manifest + '.keeforge-e2e-kept';
let profile, server, firefox, socket, origin, context, menu, pair, wroteManifest = false, stderrTail = '';
let nextId = 0; const pending = new Map();

function bidi(method, params = {}, timeout = 15000) {
  return new Promise((resolve, reject) => {
    if (!socket) { reject(Error('no BiDi session')); return; }
    const id = ++nextId, timer = setTimeout(() => { pending.delete(id); reject(Error('timeout: ' + method)); }, timeout);
    pending.set(id, { resolve: v => { clearTimeout(timer); resolve(v); }, reject: e => { clearTimeout(timer); reject(e); } });
    socket.send(JSON.stringify({ id, method, params }));
  });
}
async function evaluate(ctx, expression) {
  const r = await bidi('script.evaluate', { expression, target: { context: ctx }, awaitPromise: true, resultOwnership: 'none' });
  if (r.type === 'exception') throw Error(r.exceptionDetails.text);
  return deserialize(r.result);
}
function deserialize(v) {
  if (!v) return v;
  switch (v.type) {
    case 'undefined': case 'null': return null;
    case 'string': case 'number': case 'boolean': return v.value;
    case 'array': return v.value.map(deserialize);
    case 'object': return Object.fromEntries(v.value.map(([k, val]) => [typeof k === 'string' ? k : deserialize(k), deserialize(val)]));
    default: return v;
  }
}
// JSON round trip avoids BiDi's typed serialization for plain data.
const evalJSON = async (ctx, expression) => JSON.parse(await evaluate(ctx, `JSON.stringify(${expression})`));
async function waitFor(fn, label, tries = 80) {
  let value;
  for (let i = 0; i < tries; i++) { try { value = await fn(); if (value) return value; } catch (error) { value = error.message; } await sleep(100); }
  throw Error('timeout waiting for ' + label + ': ' + JSON.stringify(value));
}
const tree = async () => (await bidi('browsingContext.getTree', {})).contexts;
const menus = async () => (await bidi('browsingContext.getTree', { root: context })).contexts[0].children.filter(c => c.url.startsWith('moz-extension://') && c.url.includes('/inline.html'));
const menuOpen = async () => !!menu && (await menus()).some(c => c.context === menu.context);

async function click(x, y) {
  await bidi('input.performActions', { context, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [{ type: 'pointerMove', x: Math.round(x), y: Math.round(y) }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }] }] });
  await bidi('input.releaseActions', { context });
}
// Clicks an element of a child frame through BiDi's element origin, which Firefox maps into the top-level viewport.
// The pointer reaches it in two steps: the menu refuses one it first sees at the point of the click.
async function clickIn(ctx, selector) {
  const r = await bidi('script.evaluate', { expression: `document.querySelector(${JSON.stringify(selector)})`, target: { context: ctx }, awaitPromise: false, resultOwnership: 'root' });
  if (r.type === 'exception' || !r.result.sharedId) throw Error(`no ${selector} in frame`);
  await bidi('input.performActions', { context: ctx, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [{ type: 'pointerMove', x: 0, y: -12, origin: { type: 'element', element: { sharedId: r.result.sharedId } } }, { type: 'pointerMove', x: 0, y: 0, origin: { type: 'element', element: { sharedId: r.result.sharedId } } }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }] }] });
  await bidi('input.releaseActions', { context: ctx });
}
async function keys(ctx, sequence) {
  await bidi('input.performActions', { context: ctx, actions: [{ type: 'key', id: 'keyboard', actions: sequence }] });
  await bidi('input.releaseActions', { context: ctx }).catch(() => {});
}
const KEY = { Alt: '\uE00A', ArrowDown: '\uE015', Escape: '\uE00C', Enter: '\uE007', Tab: '\uE004' };

async function start() {
  if (!discovery.browser) throw browserMissing('Firefox', discovery.searched);
  const given = option('--extension');
  if (!given) execFileSync('/bin/bash', [join(root, 'tools/build.sh')], { env: { PATH: `${dirname(process.execPath)}:/usr/bin:/bin`, HOME: account.homedir }, stdio: 'ignore' });
  profile = await mkdtemp(join(tmpdir(), 'keeforge-e2e-firefox-'));
  const prefs = { 'browser.shell.checkDefaultBrowser': false, 'datareporting.policy.dataSubmissionEnabled': false, 'app.update.enabled': false,
    'browser.startup.homepage_override.mstone': 'ignore', 'extensions.originControls.grantByDefault': true, 'network.dns.localDomains': domain,
    'browser.tabs.warnOnClose': false, 'signon.rememberSignons': false, 'browser.aboutwelcome.enabled': false };
  await writeFile(join(profile, 'user.js'), Object.entries(prefs).map(([k, v]) => `user_pref(${JSON.stringify(k)}, ${JSON.stringify(v)});`).join('\n') + '\n');
  const tls = await makeCertificate(profile, [domain]);
  server = createHttpsServer(tls, pagesHandler);
  await listen(server, '127.0.0.1');
  const port = server.address().port;
  origin = `https://${domain}:${port}`;
  if (!process.argv.includes('--installed-manifest')) {
    await mkdir(dirname(manifest), { recursive: true });
    // A kept manifest left by a killed run is the real one; never replace it with that run's.
    if (existsSync(manifest) && !existsSync(keptManifest)) await rename(manifest, keptManifest);
    wroteManifest = true;
    await writeFile(manifest, JSON.stringify({ name: 'com.keevault.browser', description: 'KeeForge end-to-end test', path: hostPath, type: 'stdio', allowed_extensions: [GECKO_ID] }));
  }
  const debugPort = 9300 + Math.floor(Math.random() * 500);
  firefox = spawn(discovery.browser, ['--headless', '--no-remote', '--profile', profile, '--remote-debugging-port', String(debugPort), '--remote-allow-system-access', 'about:blank'], { stdio: ['ignore', 'ignore', 'pipe'], env: { ...browserEnvironment, MOZ_REMOTE_ALLOW_SYSTEM_ACCESS: '1' } });
  firefox.stderr.on('data', chunk => { stderrTail = (stderrTail + chunk).slice(-4000); });
  for (let i = 0; i < 60 && !socket; i++) { await sleep(500); try { socket = await new Promise((done, fail) => { const ws = new WebSocket(`ws://127.0.0.1:${debugPort}/session`); ws.onopen = () => done(ws); ws.onerror = fail; }); } catch {} }
  if (!socket) throw Error('Firefox did not open WebDriver BiDi');
  socket.onmessage = event => { const message = JSON.parse(event.data); const waiter = message.id && pending.get(message.id); if (waiter) { pending.delete(message.id); message.type === 'error' ? waiter.reject(Error(`${message.error}: ${message.message}`)) : waiter.resolve(message.result); } };
  const session = await bidi('session.new', { capabilities: { alwaysMatch: { acceptInsecureCerts: true } } });
  const installed = await bidi('webExtension.install', { extensionData: { type: 'path', path: given ?? join(root, 'build/firefox') } });
  if (installed.extension !== GECKO_ID) throw Error(`unexpected extension id ${installed.extension}`);
  context = (await tree())[0].context;
  await bidi('browsingContext.setViewport', { context, viewport: { width: 1100, height: 760 } }).catch(() => {});
  return { product: `Firefox ${session.capabilities?.browserVersion ?? '?'}`, extensionId: installed.extension, origin, port };
}

// The key button sits at the field's trailing edge; a hit test finds our UI host there (closed shadow root).
const buttonPoint = field => evalJSON(context, `(() => { const f = document.getElementById(${JSON.stringify(field)}); if (!f) return null; const r = f.getBoundingClientRect(); const x = r.right - 14, y = r.top + r.height / 2;
  const hit = document.elementFromPoint(x, y); return { x, y, ours: !!hit && hit === document.documentElement.lastElementChild && hit.shadowRoot === null && hit !== f }; })()`);

async function openLogin({ page: name = 'inline.html' }) {
  need(context, 'start');
  if (await menuOpen().catch(() => false)) await closeMenu();
  menu = null;
  await bidi('browsingContext.navigate', { context, url: `${origin}/${name}`, wait: 'complete' }, 30000);
  await sleep(1500);
  const facts = await evalJSON(context, `({ url: location.href, origin: location.origin, secure: isSecureContext, ids: [...document.querySelectorAll('input')].map(i => i.id) })`);
  let buttons = 0;
  for (const id of facts.ids) { const p = await buttonPoint(id).catch(() => null); if (p?.ours) buttons++; }
  return { url: facts.url, origin: facts.origin, secure: facts.secure, buttons };
}

async function waitNewMenu(before) {
  const frame = await waitFor(async () => (await menus()).find(c => !before.has(c.context)), 'menu frame');
  menu = { context: frame.context };
  return frame;
}

async function clickKey({ field }) {
  need(context, 'openLogin');
  if (await menuOpen()) await closeMenu();
  const before = new Set((await menus()).map(c => c.context));
  const p = await waitFor(async () => { const point = await buttonPoint(field); return point?.ours && point; }, 'key button for ' + field);
  await click(p.x, p.y);
  await waitNewMenu(before);
  menu.field = field;
  return { opened: true, field };
}

// A click near the leading edge, clear of the key button.
async function focusField(field) {
  const r = await evalJSON(need(context, 'start'), `(() => { const r = document.getElementById(${JSON.stringify(field)}).getBoundingClientRect(); return { x: r.left + 30, y: r.top + r.height / 2 }; })()`);
  await click(r.x, r.y);
}

async function keyboardOpen({ field }) {
  need(context, 'openLogin');
  if (await menuOpen()) await closeMenu();
  const before = new Set((await menus()).map(c => c.context));
  await focusField(field);
  await sleep(500);
  const openedByClick = (await menus()).some(c => !before.has(c.context));
  const focused = await evaluate(context, `document.activeElement?.id ?? ''`);
  await keys(context, [{ type: 'keyDown', value: KEY.Alt }, { type: 'keyDown', value: KEY.ArrowDown }, { type: 'keyUp', value: KEY.ArrowDown }, { type: 'keyUp', value: KEY.Alt }]);
  await waitNewMenu(before);
  menu.field = field;
  return { opened: true, field, focused, openedByClick };
}

async function menuState() {
  if (!(await menuOpen())) return { open: false };
  return menuReport(await evalJSON(menu.context, MENU_SNAPSHOT));
}
const waitMenu = wanted => waitForMenu(menuState, wanted);

async function menuAct(selector, done, label) {
  for (let attempt = 1; attempt <= 4; ++attempt) {
    await clickIn(menu.context, selector);
    for (let i = 0; i < 15; ++i) { if (await done().catch(() => false)) { if (attempt > 1) note(`${label} needed ${attempt} clicks`); return attempt; } await sleep(100); }
  }
  throw Error('menu action had no effect: ' + label);
}

const pairPage = async () => (await tree()).find(c => c.url.startsWith('moz-extension://') && c.url.endsWith('/pair.html'));
async function menuPair() {
  need(menu, 'clickKey');
  await waitMenu({ state: 'unpaired' });
  await settle();
  const clicks = await menuAct('#content .kf-primary', pairPage, 'Pair');
  pair = { context: (await pairPage()).context };
  const shown = await waitFor(() => evalJSON(pair.context, PAIRING_CODE), 'pairing code', 200);
  await bidi('browsingContext.activate', { context }).catch(() => {});
  return { code: shown.code.replace(' ', ''), browserLabel: shown.browser, clicks };
}

async function waitPaired({ timeout = 30 }) {
  let last;
  for (const deadline = Date.now() + timeout * 1000; Date.now() < deadline; await sleep(250)) {
    last = await evalJSON(need(pair, 'menuPair').context, PAIRING_STATE);
    if (last.icon.includes('glyph-check')) {
      await bidi('browsingContext.close', { context: pair.context }).catch(() => {});
      pair = null;
      await bidi('browsingContext.activate', { context }).catch(() => {});
      return { paired: true, status: last.status };
    }
    if (last.open) throw Error(`pairing failed: ${last.status}`);
  }
  throw Error(`not paired within ${timeout} s: ${JSON.stringify(last)}`);
}

async function menuUnlock() {
  need(menu, 'clickKey');
  await waitMenu({ state: 'locked' });
  await settle();
  await clickIn(menu.context, '#content .kf-primary');
  return { clicked: true };
}

const values = () => evalJSON(context, `Object.fromEntries([...document.querySelectorAll('input')].map(i => [i.id, i.value]))`);
async function menuFill({ title }) {
  const state = await waitMenu({ state: 'logins', title });
  await settle();
  const where = await evalJSON(menu.context, rowPosition(title));
  if (!where) throw Error(`no row ${title}: ${JSON.stringify(state.rows)}`);
  const selector = rowSelector(where);
  const before = JSON.stringify(await values());
  const clicks = await menuAct(selector, async () => JSON.stringify(await values()) !== before, `fill ${title}`);
  await waitFor(async () => !(await menuOpen()), 'menu closes after the fill');
  menu = null;
  return { filled: true, clicks };
}

async function menuSuggest() {
  need(menu, 'clickKey');
  await waitMenu({ suggest: true });
  await settle();
  const before = JSON.stringify(await values());
  const clicks = await menuAct('.kf-suggest', async () => JSON.stringify(await values()) !== before, 'suggest a password');
  await waitFor(async () => !(await menuOpen()), 'menu closes after the suggestion');
  menu = null;
  return { suggested: true, clicks };
}

const fields = async () => fieldReport(await evalJSON(need(context, 'openLogin'), PAGE_INPUTS));

async function clearFields() {
  await evaluate(need(context, 'openLogin'), CLEAR_INPUTS);
  return fields();
}

async function typeInto({ field, text }) {
  await focusField(field);
  await keys(context, [...text].flatMap(value => [{ type: 'keyDown', value }, { type: 'keyUp', value }]));
  return { typed: text.length };
}

async function clickButton({ button, waitPath, timeout = 10 }) {
  const r = await evalJSON(need(context, 'openLogin'), `(() => { const r = document.getElementById(${JSON.stringify(button)}).getBoundingClientRect(); return { x: r.left + r.width / 2, y: r.top + r.height / 2 }; })()`);
  await click(r.x, r.y);
  if (waitPath) await waitFor(async () => (await evaluate(context, 'location.pathname')) === waitPath, 'navigation to ' + waitPath, timeout * 10);
  return { url: await evaluate(context, 'location.href') };
}

async function closeMenu() {
  if (!(await menuOpen())) { menu = null; return { closed: true }; }
  await keys(context, [{ type: 'keyDown', value: KEY.Escape }, { type: 'keyUp', value: KEY.Escape }]).catch(() => {});
  await waitFor(async () => !(await menuOpen()), 'menu closes on Escape');
  menu = null;
  return { closed: true };
}

async function screenshot({ name }) {
  const { data } = await bidi('browsingContext.captureScreenshot', { context: need(context, 'openLogin') });
  return { name, png: data };
}

async function quit() {
  try { socket?.close(); } catch {}
  if (firefox && firefox.exitCode === null) { firefox.kill('SIGTERM'); await Promise.race([new Promise(done => firefox.once('exit', done)), sleep(4000).then(() => firefox.kill('SIGKILL'))]); }
  for (const stream of firefox?.stdio ?? []) stream?.destroy();
  server?.close();
  if (wroteManifest) {
    await rm(manifest, { force: true }).catch(() => {});
    if (existsSync(keptManifest)) await rename(keptManifest, manifest).catch(() => {});
    wroteManifest = false;
  }
  if (profile) await rm(profile, { recursive: true, force: true }).catch(() => {});
  firefox = server = profile = socket = null;
}

const probe = command => probeHost(hostPath, [manifest, GECKO_ID], command);
serveCommands({ start, probeHost: probe, openLogin, clickKey, keyboardOpen, menuState, waitMenu, menuPair, waitPaired, menuUnlock, menuFill, menuSuggest,
  fields, clearFields, typeInto, clickButton, closeMenu, screenshot }, quit, () => stderrTail);
