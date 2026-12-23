// Firefox for the site sweep, over WebDriver BiDi. Same interface as sweep-chrome.mjs.
// Firefox reads per-user native hosts only from ~/Library, whatever its profile, so `prepare` puts this run's manifest
// there, keeping an existing one as e2e-firefox.mjs does, and `restore` puts that one back. Never run two at once.
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, rename, rm, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { root, sleep, firefoxPath } from '../chrome-cdp.mjs';
import { account, browserEnvironment } from '../e2e-driver.mjs';
import { probeSource } from './page-probe.mjs';
import { HAND_MS, handPath } from './hand.mjs';

const GECKO_ID = 'browser-extension@keeforge.com', UUID = '6b656566-6f72-4765-8000-737765657021', SANDBOX = 'keeforge-sweep';
const manifest = join(account.homedir, 'Library/Application Support/Mozilla/NativeMessagingHosts/com.keevault.browser.json');
const kept = manifest + '.keeforge-e2e-kept';
let wrote = false;
export const label = 'firefox';

export async function prepare(work, hostPath) {
  await mkdir(join(work, 'template'), { recursive: true });
  await mkdir(dirname(manifest), { recursive: true });
  // A kept manifest left by a killed run is the real one; never replace it with that run's.
  if (existsSync(manifest) && !existsSync(kept)) await rename(manifest, kept);
  wrote = true;
  await writeFile(manifest, JSON.stringify({ name: 'com.keevault.browser', description: 'KeeForge site sweep', path: hostPath, type: 'stdio', allowed_extensions: [GECKO_ID] }));
}
export async function restore() {
  if (!wrote) return;
  wrote = false;
  await rm(manifest, { force: true });
  if (existsSync(kept)) await rename(kept, manifest);
}
export async function cleanProfile(profile) { for (const name of ['.parentlock', 'lock']) await rm(join(profile, name), { force: true }); }

function deserialize(v) {
  if (v?.type === 'array') return v.value.map(deserialize);
  return v?.value;
}
export async function launch({ profile, port }) {
  // The add-on is temporary; the last three keep its UUID and storage (the pairing) from one launch to the next.
  const prefs = { 'browser.shell.checkDefaultBrowser': false, 'datareporting.policy.dataSubmissionEnabled': false, 'app.update.enabled': false, 'browser.startup.homepage_override.mstone': 'ignore',
    'extensions.originControls.grantByDefault': true, 'browser.tabs.warnOnClose': false, 'signon.rememberSignons': false, 'browser.aboutwelcome.enabled': false,
    'network.proxy.type': 1, 'network.proxy.http': '127.0.0.1', 'network.proxy.http_port': port, 'network.proxy.ssl': '127.0.0.1', 'network.proxy.ssl_port': port, 'network.proxy.no_proxies_on': '',
    'network.proxy.allow_hijacking_localhost': true, 'network.proxy.failover_direct': false, 'network.proxy.allow_bypass': false, 'network.trr.mode': 5, 'media.peerconnection.ice.proxy_only': true,
    'network.captive-portal-service.enabled': false, 'network.connectivity-service.enabled': false,
    'extensions.webextensions.uuids': JSON.stringify({ [GECKO_ID]: UUID }), 'extensions.webextensions.keepStorageOnUninstall': true, 'extensions.webextensions.keepUuidOnUninstall': true };
  await writeFile(join(profile, 'user.js'), Object.entries(prefs).map(([k, v]) => `user_pref(${JSON.stringify(k)}, ${JSON.stringify(v)});`).join('\n') + '\n');
  const debugPort = 9300 + Math.floor(Math.random() * 500), pending = new Map(), errors = [];
  let socket = null, nextId = 0, stderr = '', context = null;
  const child = spawn(firefoxPath(), ['--headless', '--no-remote', '--profile', profile, '--remote-debugging-port', String(debugPort), '--remote-allow-system-access', '--width', '1280', '--height', '1000', 'about:blank'],
    { stdio: ['ignore', 'ignore', 'pipe'], env: { ...browserEnvironment, MOZ_REMOTE_ALLOW_SYSTEM_ACCESS: '1' } });
  child.stderr.on('data', chunk => { stderr = (stderr + chunk).slice(-4000); });
  const exited = new Promise(done => child.once('exit', () => { for (const { reject } of pending.values()) reject(Error('Firefox exited')); pending.clear(); done(); }));
  const kill = async () => { if (child.exitCode === null && child.signalCode === null) { child.kill('SIGKILL'); await exited; } socket?.close(); child.stderr.destroy(); };
  const bidi = (method, params = {}, timeout = 20000) => new Promise((resolve, reject) => {
    if (child.exitCode !== null || child.signalCode !== null) { reject(Error('Firefox exited')); return; }
    const id = ++nextId, timer = setTimeout(() => { pending.delete(id); reject(Error('timeout: ' + method)); }, timeout);
    pending.set(id, { resolve: v => { clearTimeout(timer); resolve(v); }, reject: e => { clearTimeout(timer); reject(e); } });
    socket.send(JSON.stringify({ id, method, params }));
  });
  for (let i = 0; i < 120 && !socket; i++) { await sleep(250); socket = await new Promise(done => { const ws = new WebSocket(`ws://127.0.0.1:${debugPort}/session`); ws.onopen = () => done(ws); ws.onerror = () => done(null); }); }
  if (!socket) { await kill(); throw Error('Firefox did not open WebDriver BiDi: ' + stderr.slice(-500)); }
  socket.onmessage = event => {
    const message = JSON.parse(event.data), waiter = message.id && pending.get(message.id);
    if (waiter) { pending.delete(message.id); message.type === 'error' ? waiter.reject(Error(`${message.error}: ${message.message}`)) : waiter.resolve(message.result); }
    else if (message.method === 'log.entryAdded' && message.params.level === 'error') errors.push({ t: Date.now(), text: String(message.params.text).slice(0, 300), source: message.params.stackTrace?.callFrames[0]?.url ?? '' });
  };
  const session = await bidi('session.new', { capabilities: {} });
  await bidi('session.subscribe', { events: ['log.entryAdded'] });
  const installed = await bidi('webExtension.install', { extensionData: { type: 'path', path: join(root, 'build/firefox') } });
  if (installed.extension !== GECKO_ID) throw Error(`unexpected extension id ${installed.extension}`);

  async function invoke(ctx, functionDeclaration, args = [], { sandbox = SANDBOX, serializationOptions } = {}) {
    const r = await bidi('script.callFunction', { functionDeclaration, arguments: args, awaitPromise: true, target: { context: ctx, ...(sandbox ? { sandbox } : {}) }, ...(serializationOptions ? { serializationOptions } : {}) });
    if (r.type === 'exception') throw Error(r.exceptionDetails.text);
    return r.result;
  }
  const evalJSON = async (ctx, expression) => JSON.parse((await invoke(ctx, `async () => JSON.stringify(await (${expression}) ?? null)`, [], { sandbox: null })).value);
  const act = async (ctx, actions) => { await bidi('input.performActions', { context: ctx, actions }); await bidi('input.releaseActions', { context: ctx }).catch(() => {}); };
  const pointer = move => [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: [{ type: 'pointerMove', ...move }, { type: 'pointerDown', button: 0 }, { type: 'pointerUp', button: 0 }] }];

  async function openPair() {
    const { context: tab } = await bidi('browsingContext.create', { type: 'tab' });
    await bidi('browsingContext.navigate', { context: tab, url: `moz-extension://${UUID}/pair.html`, wait: 'complete' });
    return expression => evalJSON(tab, expression);
  }
  async function open(url) {
    context = (await bidi('browsingContext.create', { type: 'tab' })).context;
    await bidi('browsingContext.setViewport', { context, viewport: { width: 1280, height: 860 } });
    await bidi('script.addPreloadScript', { functionDeclaration: probeSource, sandbox: SANDBOX, contexts: [context] });
    await bidi('browsingContext.navigate', { context, url, wait: 'none' });
  }
  async function listFrames() {
    const out = [];
    (function walk(node, parent) {
      const entry = { id: node.context, url: node.url, parent, menu: node.url.startsWith('moz-extension://') };
      out.push(entry);
      for (const c of node.children ?? []) walk(c, entry);
    })((await bidi('browsingContext.getTree', { root: context })).contexts[0], null);
    return out;
  }
  const call = async (frame, name, ...args) => JSON.parse((await invoke(frame.id, `async (name, args) => { (${probeSource})(); return JSON.stringify(await globalThis.__sweep[name](...JSON.parse(args)) ?? null); }`,
    [{ type: 'string', value: name }, { type: 'string', value: JSON.stringify(args) }])).value);
  // BiDi serializes closed shadow roots on request. Only our own host is looked up unless `deep`, which walks the whole page.
  async function findClosedRoots(list, deep = false) {
    for (const frame of list.filter(f => !f.menu)) {
      try {
        const tree = await invoke(frame.id, deep ? '() => [document.documentElement]' : `() => [...document.querySelectorAll('div[style*="2147483647"]')]`, [], { serializationOptions: { maxDomDepth: deep ? null : 1, includeShadowTree: 'all' } });
        const found = [];
        (function walk(node) {
          const shadow = node.value?.shadowRoot;
          if (shadow) { if (shadow.value?.mode === 'closed' && shadow.sharedId) found.push(shadow.sharedId); walk(shadow); }
          for (const c of node.value?.children ?? []) walk(c);
        }).call(null, { value: { children: tree.value } });
        for (const sharedId of found) await invoke(frame.id, `root => { (${probeSource})(); globalThis.__sweep.addRoot(root); }`, [{ sharedId }]);
      } catch (error) { frame.rootsError = error.message; }
    }
  }
  // Firefox delivers a synthetic click only inside one process, and a cross-site frame has its own: clicks are aimed at
  // the outermost frame of the same site, not always at the page.
  const site = frame => { try { return new URL(frame.url).hostname.split('.').slice(-2).join('.'); } catch { return ''; } };
  const sharesParent = frame => !/^https?:/.test(frame.url) || site(frame) === site(frame.parent);
  async function offset(frame) {
    let x = 0, y = 0;
    for (; frame?.parent && sharesParent(frame); frame = frame.parent) {
      const list = await invoke(frame.parent.id, '() => [...document.querySelectorAll("iframe,frame")].map(f => { const r = f.getBoundingClientRect(); return [f.contentWindow, r.left + f.clientLeft, r.top + f.clientTop]; })', [], { sandbox: null });
      const own = list.value.map(row => row.value).find(([win]) => win?.value?.context === frame.id);
      if (!own) return null;
      x += deserialize(own[1]); y += deserialize(own[2]);
    }
    return { x, y, root: frame.id };
  }
  // A hand moves from the key button into the menu; the menu refuses a pointer that was simply there.
  let hand = null;
  return {
    version: `Firefox ${session.capabilities?.browserVersion ?? '?'}`, errors, openPair, open, listFrames, findClosedRoots, call, offset,
    isExtensionError: error => /moz-extension:/.test(error.source + error.text),
    async click(frame, x, y) { const o = await offset(frame); if (!o) throw Error('frame position unknown'); hand = { x: Math.round(o.x + x), y: Math.round(o.y + y), root: o.root }; await act(o.root, pointer({ x: hand.x, y: hand.y })); },
    menuEval: (frame, expression) => evalJSON(frame.id, expression),
    // The menu sits in a closed shadow root, so its place comes from the probe that holds that root.
    async clickMenu(frame, selector) {
      const at = await evalJSON(frame.id, `(() => { const r = document.querySelector(${JSON.stringify(selector)}).getBoundingClientRect(); return [r.left + r.width / 2, r.top + r.height / 2]; })()`);
      const menu = await call(frame.parent, 'menuFrame');
      if (!menu) throw Error('menu position unknown');
      const x = menu.rect.left + at[0], y = menu.rect.top + at[1], o = await offset(frame.parent);
      if (!o) throw Error('frame position unknown');
      const path = handPath(hand?.root === o.root ? hand : null, { x: o.x + x, y: o.y + y });
      if (path.length) await bidi('input.performActions', { context: o.root, actions: [{ type: 'pointer', id: 'mouse', parameters: { pointerType: 'mouse' }, actions: path.flatMap(p => [{ type: 'pointerMove', x: Math.round(p.x), y: Math.round(p.y) }, { type: 'pause', duration: HAND_MS }]) }] });
      await this.click(frame.parent, x, y);
    },
    // Escape removes the frame it is typed into, which Firefox reports as an error.
    escape: (menu, field, inMenu) => act((inMenu ? menu : field).id, [{ type: 'key', id: 'keyboard', actions: [{ type: 'keyDown', value: '\uE00C' }, { type: 'keyUp', value: '\uE00C' }] }]).catch(() => {}),
    async screenshot() { return Buffer.from((await bidi('browsingContext.captureScreenshot', { context })).data, 'base64'); },
    async quit() { await bidi('browser.close', {}, 5000).catch(() => {}); await Promise.race([exited, sleep(8000)]); await kill(); },
    kill
  };
}
