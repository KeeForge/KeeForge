#!/usr/bin/env node
// Drives this extension in a real, disposable headless Chromium against a real native host: the browser half of
// KeeForgeMacUITests/MacBrowserExtensionUITests. One JSON command per stdin line, one JSON object per stdout line,
// like e2e-client.mjs, and started the same way (e2e-client-launcher.sh, outside the runner's sandbox).
// The native-host manifest goes only into the temporary profile's NativeMessagingHosts folder (but see --installed-manifest). The login page is
// test/pages/inline.html served over HTTPS as https://<domain> (default alpha.example.com, the fixture entry's site):
// Chrome maps that name to a loopback port and trusts only this run's throwaway certificate.
// Exit codes: 0 after "quit" or stdin end, 2 bad arguments or host not executable.
import { mkdtemp, mkdir, readFile, writeFile, rm } from 'node:fs/promises';
import { createServer as createHttpsServer } from 'node:https';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { root, sleep, findBrowser, localFs, makeCertificate, pagesHandler, listen, chromeArgs, startChrome, pageTools } from './chrome-cdp.mjs';
import { option, account, browserEnvironment, hostArgument, emit, note, need, settle, browserMissing, MENU_SNAPSHOT, menuReport, rowPosition, rowSelector,
  PAIRING_CODE, PAIRING_STATE, PAGE_INPUTS, CLEAR_INPUTS, fieldReport, waitForMenu, probeHost, serveCommands } from './e2e-driver.mjs';

const hostPath = hostArgument('e2e-browser.mjs'), domain = option('--domain') ?? 'alpha.example.com';
const discovery = findBrowser({ explicit: option('--browser') || process.env.KEEFORGE_E2E_BROWSER, home: account.homedir, fs: localFs });
emit({ event: 'driver-ready', parentSandboxed: 'APP_SANDBOX_CONTAINER_ID' in process.env, browser: discovery.browser, searched: discovery.searched });

const EXTENSION_ID = 'pihelgeaeflnpjjdajbdmfmcpgeoefbf';
const origin = `https://${domain}`;
let profile, server, chrome, tools, page, menu, pair, worker, extension;

// Chrome reads per-user native hosts from <user-data-dir>/NativeMessagingHosts, so ~/Library is never touched.
// --extension loads that unpacked build instead of this source tree; its manifest needs the development key.
// --installed-manifest uses the manifest KeeForge installed instead of writing one. Brave reads Chrome's folder
// itself, whatever its profile, so it gets nothing here; any other browser gets a copy in its temporary profile.
async function registerHost() {
  const name = 'NativeMessagingHosts/com.keevault.browser.json';
  let manifest = JSON.stringify({ name: 'com.keevault.browser', description: 'KeeForge end-to-end test', path: hostPath, type: 'stdio', allowed_origins: [`chrome-extension://${EXTENSION_ID}/`] });
  if (process.argv.includes('--installed-manifest')) {
    if (/Brave/.test(discovery.browser)) return;
    manifest = await readFile(join(account.homedir, 'Library/Application Support/Google/Chrome', name));
  }
  await mkdir(join(profile, 'NativeMessagingHosts'));
  await writeFile(join(profile, name), manifest);
}

async function start() {
  if (!discovery.browser) throw browserMissing('Chromium-family browser', discovery.searched);
  profile = await mkdtemp(join(tmpdir(), 'keeforge-e2e-browser-'));
  const tls = await makeCertificate(profile, [domain]);
  server = createHttpsServer(tls, pagesHandler);
  await listen(server, '127.0.0.1');
  const port = server.address().port;
  await registerHost();
  chrome = startChrome(discovery.browser, [...chromeArgs(profile),
    `--host-resolver-rules=MAP ${domain} 127.0.0.1:${port}, MAP * ~NOTFOUND, EXCLUDE localhost, EXCLUDE 127.0.0.1`,
    `--ignore-certificate-errors-spki-list=${tls.spki}`, '--window-size=1100,760'], { env: browserEnvironment });
  tools = pageTools(chrome.send);
  const product = (await chrome.send('Browser.getVersion')).product;
  const { id } = await chrome.send('Extensions.loadUnpacked', { path: option('--extension') ?? root });
  if (id !== EXTENSION_ID) throw Error(`unexpected extension id ${id}; the manifest key must give ${EXTENSION_ID}`);
  extension = `chrome-extension://${id}/`;
  worker = await tools.attachWorker(extension);
  return { product, extensionId: id, origin, port };
}

const targets = async () => (await chrome.send('Target.getTargets')).targetInfos;
const message = key => tools.evaluate(worker, `chrome.i18n.getMessage(${JSON.stringify(key)})`);

async function openLogin({ page: name = 'inline.html' }) {
  if (page) await chrome.send('Target.closeTarget', { targetId: page.targetId }).catch(() => {});
  menu = null;
  page = await tools.tab(`${origin}/${name}`);
  const facts = await tools.evaluate(page.session, `({ url: location.href, origin: location.origin, secure: isSecureContext })`);
  const buttons = await tools.waitFor(async () => (await tools.visibleButtons(page.session)).length || 0, 'key buttons');
  return { ...facts, buttons };
}

const menuOpen = async () => !!menu && (await tools.menus()).some(t => t.targetId === menu.targetId);

async function clickKey({ field }) {
  need(page, 'openLogin');
  if (await menuOpen()) await closeMenu();
  const before = new Set((await tools.menus()).map(t => t.targetId));
  const session = await tools.openMenu(page, '#' + field);
  const target = (await tools.menus()).find(t => !before.has(t.targetId));
  menu = { session, targetId: target?.targetId, field };
  return { opened: true, field };
}

async function menuState() {
  if (!(await menuOpen())) return { open: false };
  return menuReport(await tools.evaluate(menu.session, MENU_SNAPSHOT));
}
const waitMenu = wanted => waitForMenu(menuState, wanted);

async function menuPair() {
  need(menu, 'clickKey');
  await waitMenu({ state: 'unpaired' });
  await settle();
  const pairPage = async () => (await targets()).find(t => t.type === 'page' && t.url === extension + 'pair.html');
  const clicks = await tools.menuAct(page, menu.session, '#content .kf-primary', pairPage, 'Pair', note);
  pair = { targetId: (await pairPage()).targetId };
  pair.session = await tools.attach(pair.targetId);
  const shown = await tools.waitFor(() => tools.evaluate(pair.session, PAIRING_CODE), 'pairing code', 200);
  // The pairing tab took the foreground; the menu keeps polling only while its page is visible.
  await chrome.send('Target.activateTarget', { targetId: page.targetId });
  return { code: shown.code.replace(' ', ''), browserLabel: shown.browser, clicks };
}

async function waitPaired({ timeout = 30 }) {
  const paired = await message('paired');
  let last;
  for (const deadline = Date.now() + timeout * 1000; Date.now() < deadline; await sleep(250)) {
    last = await tools.evaluate(need(pair, 'menuPair').session, PAIRING_STATE);
    if (last.status === paired && last.icon.includes('glyph-check')) {
      await chrome.send('Target.closeTarget', { targetId: pair.targetId }).catch(() => {});
      pair = null;
      await chrome.send('Target.activateTarget', { targetId: page.targetId });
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
  await tools.menuClick(page, menu.session, '#content .kf-primary');
  return { clicked: true };
}

async function menuFill({ title }) {
  const state = await waitMenu({ state: 'logins', title });
  await settle();
  const where = await tools.evaluate(menu.session, rowPosition(title));
  if (!where) throw Error(`no row ${title}: ${JSON.stringify(state.rows)}`);
  const selector = rowSelector(where);
  const before = JSON.stringify(await tools.values(page.session));
  const clicks = await tools.menuAct(page, menu.session, selector, async () => JSON.stringify(await tools.values(page.session)) !== before, `fill ${title}`, note);
  await tools.waitFor(async () => !(await menuOpen()), 'menu closes after the fill');
  menu = null;
  return { filled: true, clicks };
}

async function keyboardOpen({ field }) {
  need(page, 'openLogin');
  if (await menuOpen()) await closeMenu();
  const before = new Set((await tools.menus()).map(t => t.targetId));
  const isNew = target => !before.has(target.targetId);
  await focusField(field);
  await sleep(500);
  const openedByClick = (await tools.menus()).some(isNew);
  const focused = await tools.evaluate(page.session, `document.activeElement?.id ?? ''`);
  for (const type of ['rawKeyDown', 'keyUp']) await chrome.send('Input.dispatchKeyEvent', { type, key: 'ArrowDown', code: 'ArrowDown', windowsVirtualKeyCode: 40, modifiers: 1 }, page.session);
  const target = await tools.waitFor(async () => (await tools.menus()).find(isNew), 'menu for Option-Down');
  menu = { session: await tools.attach(target.targetId), targetId: target.targetId, field };
  return { opened: true, field, focused, openedByClick };
}

async function menuSuggest() {
  need(menu, 'clickKey');
  await waitMenu({ suggest: true });
  await settle();
  const before = JSON.stringify(await tools.values(page.session));
  const clicks = await tools.menuAct(page, menu.session, '.kf-suggest', async () => JSON.stringify(await tools.values(page.session)) !== before, 'suggest a password', note);
  await tools.waitFor(async () => !(await menuOpen()), 'menu closes after the suggestion');
  menu = null;
  return { suggested: true, clicks };
}

// A click near the leading edge, clear of the key button.
async function focusField(field) {
  const r = await tools.rect(need(page, 'openLogin').session, '#' + field);
  await tools.click(page.session, r.left + 30, (r.top + r.bottom) / 2);
}

async function typeInto({ field, text }) {
  await focusField(field);
  for (const key of text) {
    await chrome.send('Input.dispatchKeyEvent', { type: 'keyDown', key, text: key }, page.session);
    await chrome.send('Input.dispatchKeyEvent', { type: 'keyUp', key }, page.session);
  }
  return { typed: text.length };
}

async function clickButton({ button, waitPath, timeout = 10 }) {
  const r = await tools.rect(need(page, 'openLogin').session, '#' + button);
  await tools.click(page.session, (r.left + r.right) / 2, (r.top + r.bottom) / 2);
  if (waitPath) await tools.waitFor(async () => (await tools.evaluate(page.session, 'location.pathname')) === waitPath, 'navigation to ' + waitPath, timeout * 10);
  return { url: await tools.evaluate(page.session, 'location.href') };
}

const fields = async () => fieldReport(await tools.evaluate(need(page, 'openLogin').session, PAGE_INPUTS));

async function clearFields() {
  await tools.evaluate(need(page, 'openLogin').session, CLEAR_INPUTS);
  return fields();
}

async function closeMenu() {
  if (!(await menuOpen())) { menu = null; return { closed: true }; }
  await tools.key(page.session, 'Escape');
  await tools.waitFor(async () => !(await menuOpen()), 'menu closes on Escape');
  menu = null;
  return { closed: true };
}

async function popup() {
  need(page, 'openLogin');
  await chrome.send('Target.activateTarget', { targetId: page.targetId });
  await tools.evaluate(worker, `chrome.action.openPopup().then(() => true)`);
  const target = await tools.waitFor(async () => (await targets()).find(t => t.url === extension + 'popup.html'), 'popup');
  const session = await tools.attach(target.targetId);
  const read = () => tools.evaluate(session, `({ htmlWidth: document.documentElement.getBoundingClientRect().width, innerWidth, status: document.querySelector('#status').textContent,
    site: document.querySelector('#site').textContent, rows: [...document.querySelectorAll('.kf-row')].map(row => ({ title: row.querySelector('.kf-title')?.textContent ?? '', username: row.querySelector('.kf-username')?.textContent ?? '' })) })`);
  let result;
  for (let i = 0; i < 50; ++i) { result = await read(); if (result.rows.length) break; await sleep(200); }
  await chrome.send('Target.closeTarget', { targetId: target.targetId }).catch(() => {});
  menu = null;
  return result;
}

async function screenshot({ name }) {
  const { data } = await chrome.send('Page.captureScreenshot', { format: 'png' }, need(page, 'openLogin').session);
  return { name, png: data };
}

async function quit() {
  try { await chrome?.stop(); } catch {}
  server?.close();
  if (profile) await rm(profile, { recursive: true, force: true }).catch(() => {});
  chrome = server = profile = null;
}

const probe = command => probeHost(hostPath, [`chrome-extension://${EXTENSION_ID}/`], command);
serveCommands({ start, probeHost: probe, openLogin, clickKey, keyboardOpen, menuState, waitMenu, menuPair, waitPaired, menuUnlock, menuFill, menuSuggest,
  fields, clearFields, typeInto, clickButton, closeMenu, popup, screenshot }, quit, () => chrome?.stderr());
