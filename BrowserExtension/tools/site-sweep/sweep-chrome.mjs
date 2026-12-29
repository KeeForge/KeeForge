// Chrome for the site sweep, over chrome-cdp.mjs. Same interface as sweep-firefox.mjs.
import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import { join } from 'node:path';
import { root, sleep, chromePath, chromeArgs, startChrome, pageTools } from '../chrome-cdp.mjs';
import { browserEnvironment } from '../e2e-driver.mjs';
import { probeSource } from './page-probe.mjs';
import { HAND_MS, aimAtRow, handPath, needSameAim } from './hand.mjs';

const ID = 'pihelgeaeflnpjjdajbdmfmcpgeoefbf', WORLD = 'keeforge-sweep';
export const label = 'chrome';
// Keep drawing while the window is behind another or the screen is locked.
const ONSCREEN = ['--disable-backgrounding-occluded-windows', '--disable-renderer-backgrounding', '--disable-background-timer-throttling', '--window-position=0,40'];

// The packaged files plus the development key, which gives the copy the id the native host allows.
export const hostManifest = path => ({ name: 'com.keevault.browser', description: 'KeeForge site sweep', path, type: 'stdio', allowed_origins: [`chrome-extension://${ID}/`] });
export async function prepare(work, hostPath, builds) {
  await cp(join(builds, 'chrome'), join(work, 'extension'), { recursive: true });
  const manifest = JSON.parse(await readFile(join(work, 'extension/manifest.json'), 'utf8'));
  manifest.key = JSON.parse(await readFile(join(root, 'manifest.json'), 'utf8')).key;
  await writeFile(join(work, 'extension/manifest.json'), JSON.stringify(manifest));
  await mkdir(join(work, 'template/NativeMessagingHosts'), { recursive: true });
  await writeFile(join(work, 'template/NativeMessagingHosts/com.keevault.browser.json'), JSON.stringify(hostManifest(hostPath)));
}
export async function cleanProfile(profile) { for (const name of ['SingletonLock', 'SingletonCookie', 'SingletonSocket']) await rm(join(profile, name), { force: true }); }
export const restore = async () => {};

export async function launch({ work, profile, port, window, executable = chromePath() }) {
  let page = null, status = 0;
  const errors = [], frames = new Map(); // child frame target id -> { session, url }
  const send = (...args) => chrome.send(...args);
  // Every cross-process child frame starts paused, so the probe is there before its scripts, then runs.
  async function prepareSession(session) {
    await Promise.all([
      send('Target.setAutoAttach', { autoAttach: true, waitForDebuggerOnStart: true, flatten: true, filter: [{ type: 'iframe', exclude: false }] }, session),
      send('Page.enable', {}, session), send('DOM.enable', {}, session), send('Runtime.enable', {}, session), send('Log.enable', {}, session),
      send('Page.addScriptToEvaluateOnNewDocument', { source: `(${probeSource})()`, worldName: WORLD, runImmediately: true }, session)
    ]);
  }
  const chrome = startChrome(executable, [...chromeArgs(profile).filter(arg => !window || !arg.startsWith('--headless')), ...(window ? ONSCREEN : []), `--proxy-server=http://127.0.0.1:${port}`, '--proxy-bypass-list=<-loopback>', '--disable-quic',
    '--force-webrtc-ip-handling-policy=disable_non_proxied_udp', '--window-size=1280,1000'], { env: browserEnvironment, onEvent({ method, params, sessionId }) {
    if (method === 'Target.attachedToTarget' && params.targetInfo.type === 'iframe') {
      const { sessionId: child, targetInfo } = params;
      frames.set(targetInfo.targetId, { session: child, parentSession: sessionId, parentFrameId: targetInfo.parentFrameId });
      prepareSession(child).catch(() => {}).finally(() => send('Runtime.runIfWaitingForDebugger', {}, child).catch(() => {}));
    } else if (method === 'Target.detachedFromTarget') { for (const [id, frame] of frames) if (frame.session === params.sessionId) frames.delete(id); }
    else if (method === 'Network.responseReceived' && params.type === 'Document' && sessionId === page?.session) status = params.response.status;
    else if (method === 'Runtime.exceptionThrown') { const d = params.exceptionDetails; errors.push({ t: Date.now(), text: String(d.exception?.description || d.text).slice(0, 300), source: d.url || d.stackTrace?.callFrames[0]?.url || '' }); }
    else if (method === 'Log.entryAdded' && params.entry.level === 'error') errors.push({ t: Date.now(), text: params.entry.text.slice(0, 300), source: params.entry.url || '' });
  } });
  const tools = pageTools(send);
  const version = (await send('Browser.getVersion')).product;
  const { id } = await send('Extensions.loadUnpacked', { path: join(work, 'extension') });
  if (id !== ID) throw Error(`unexpected extension id ${id}`);
  await tools.attachWorker(`chrome-extension://${ID}/`);

  async function openPair() {
    const { targetId } = await send('Target.createTarget', { url: `chrome-extension://${ID}/pair.html` });
    const session = await tools.attach(targetId);
    return expression => tools.evaluate(session, expression);
  }
  async function open(url) {
    const { targetId } = await send('Target.createTarget', { url: 'about:blank' });
    const session = (await send('Target.attachToTarget', { targetId, flatten: true })).sessionId;
    await prepareSession(session);
    await send('Emulation.setFocusEmulationEnabled', { enabled: true }, session);
    page = { targetId, session };
    await send('Network.enable', {}, session);
    const reply = await send('Page.navigate', { url }, session);
    // An HTTP error with an empty body: Chrome shows its own page, so the status must come from the network.
    if (reply.errorText === 'net::ERR_HTTP_RESPONSE_CODE_FAILURE') { await sleep(300); throw Object.assign(Error(`HTTP ${status || '?'} with an empty page`), { refused: true }); }
    // ERR_ABORTED: the page itself moved on to another address.
    if (reply.errorText && reply.errorText !== 'net::ERR_ABORTED') throw Error('navigation failed: ' + reply.errorText);
  }
  async function listFrames() {
    const out = [];
    const walk = ({ frame, childFrames = [] }, session, parent) => {
      const entry = { id: frame.id, session, url: frame.url, parent, menu: frame.url.startsWith('chrome-extension://') };
      out.push(entry);
      for (const child of childFrames) walk(child, session, entry);
    };
    walk((await send('Page.getFrameTree', {}, page.session)).frameTree, page.session, null);
    for (const [frameId, { session, parentSession, parentFrameId }] of [...frames]) {
      try { const parent = out.find(f => f.id === parentFrameId) ?? out.find(f => f.session === parentSession) ?? out[0]; walk((await send('Page.getFrameTree', {}, session)).frameTree, session, parent); out.find(f => f.id === frameId).crossProcess = true; } catch {}
    }
    return out;
  }
  const context = async frame => (await send('Page.createIsolatedWorld', { frameId: frame.id, worldName: WORLD }, frame.session)).executionContextId;
  async function invoke(frame, functionDeclaration, args) {
    const r = await send('Runtime.callFunctionOn', { functionDeclaration, executionContextId: await context(frame), arguments: args, returnByValue: true, awaitPromise: true }, frame.session);
    if (r.exceptionDetails) throw Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
    return r.result.value;
  }
  const call = (frame, name, ...args) => invoke(frame, `function(name, args) { (${probeSource})(); return globalThis.__sweep[name](...args); }`, [{ value: name }, { value: args }]);
  // Hands each closed shadow root to the probe of the frame that holds it.
  async function findClosedRoots(list) {
    for (const session of new Set(list.map(f => f.session))) {
      let tree; const found = [];
      try { tree = (await send('DOM.getDocument', { depth: -1, pierce: true }, session)).root; } catch { continue; } // A child frame can go away meanwhile.
      const main = list.find(f => f.session === session && (f.crossProcess || !f.parent));
      (function walk(node, frameId) {
        for (const child of node.children || []) walk(child, frameId);
        for (const shadow of node.shadowRoots || []) { if (shadow.shadowRootType === 'closed') found.push({ backendNodeId: shadow.backendNodeId, frameId }); walk(shadow, frameId); }
        if (node.contentDocument) walk(node.contentDocument, node.frameId);
      })(tree, main?.id);
      for (const { backendNodeId, frameId } of found) {
        const frame = list.find(f => f.id === frameId);
        if (!frame) continue;
        try { const { object } = await send('DOM.resolveNode', { backendNodeId, executionContextId: await context(frame) }, session); await invoke(frame, `function(root) { (${probeSource})(); return globalThis.__sweep.addRoot(root); }`, [{ objectId: object.objectId }]); } catch {}
      }
    }
  }
  async function offset(frame) {
    let x = 0, y = 0;
    for (; frame?.parent; frame = frame.parent) {
      const { backendNodeId } = await send('DOM.getFrameOwner', { frameId: frame.id }, frame.parent.session);
      const { object } = await send('DOM.resolveNode', { backendNodeId, executionContextId: await context(frame.parent) }, frame.parent.session);
      const at = await invoke(frame.parent, 'function(f) { const r = f.getBoundingClientRect(), s = getComputedStyle(f); return [r.left + f.clientLeft + parseFloat(s.paddingLeft), r.top + f.clientTop + parseFloat(s.paddingTop)]; }', [{ objectId: object.objectId }]);
      x += at[0]; y += at[1];
    }
    return { x, y };
  }
  // A hand moves from the key button into the menu; the menu refuses a pointer that was simply there.
  let hand = null;
  return {
    version, errors, openPair, open, listFrames, findClosedRoots, call, offset,
    isExtensionError: error => /chrome-extension:/.test(error.source + error.text),
    async click(frame, x, y) { const o = await offset(frame); hand = { x: o.x + x, y: o.y + y }; await tools.click(page.session, hand.x, hand.y); },
    menuEval: (frame, expression) => tools.evaluate(frame.session, expression),
    async clickMenu(frame, selector) {
      const at = await aimAtRow(this, frame, selector), o = await offset(frame.parent);
      for (const step of handPath(hand, { x: o.x + at.x, y: o.y + at.y })) { await send('Input.dispatchMouseEvent', { type: 'mouseMoved', ...step }, page.session); await sleep(HAND_MS); }
      needSameAim(at, await aimAtRow(this, frame, selector));
      await this.click(frame.parent, at.x, at.y);
    },
    // Typed where the focus is, as a person would: in the field, or in the menu when that holds it.
    escape: (menu, field, inMenu) => tools.key((inMenu ? menu : field).session, 'Escape'),
    async screenshot() { return Buffer.from((await send('Page.captureScreenshot', { format: 'png' }, page.session)).data, 'base64'); },
    // Before pairing's profile is copied, Chrome must have written it out.
    async quit() { await send('Browser.close').catch(() => {}); await Promise.race([chrome.exited, sleep(5000)]); await chrome.stop(); },
    async kill() { chrome.child.kill('SIGKILL'); await chrome.stop(); }
  };
}
