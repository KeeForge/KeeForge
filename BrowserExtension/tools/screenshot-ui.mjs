#!/usr/bin/env node
// Uses the shipped pages and renderers; only runtime replies and locale lookup are stubbed.
import { cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { join, resolve } from 'node:path';
import { launchChrome, delay } from './ui-chrome.mjs';
import { extensionDir } from './chrome-cdp.mjs';
import { layoutProbe } from './layout-probe.mjs';
import { MENU } from './menu-size.mjs';
import { reasons } from '../src/i18n.js';
const root = fileURLToPath(new URL('../', import.meta.url));
const out = resolve(process.argv[2] || join(root, 'build/screenshots'));
await mkdir(out, { recursive: true });
const records = [];
// The menu runs only in a frame, and its CSP allows only web pages as parents. A copy that also allows the extension's own
// pages lets one of them hold every state at once, with replies stubbed.
const copy = await mkdtemp(join(tmpdir(), 'keeforge-ui-'));
for (const part of ['manifest.json', '_locales', 'images', 'src', ...['popup', 'pair', 'inline'].flatMap(page => [page + '.html', page + '.css']), 'theme.css']) await cp(join(extensionDir(root), part), join(copy, part), { recursive: true });
const manifest = JSON.parse(await readFile(join(copy, 'manifest.json'), 'utf8')), policy = manifest.content_security_policy;
policy.extension_pages = policy.extension_pages.replace('frame-ancestors ', "frame-ancestors 'self' ");
await writeFile(join(copy, 'manifest.json'), JSON.stringify(manifest));
await writeFile(join(copy, 'stub.js'), 'chrome.i18n.getMessage = parent.chrome.i18n.getMessage; chrome.i18n.getUILanguage = parent.chrome.i18n.getUILanguage; chrome.runtime.sendMessage = request => parent.menuReply(location.hash.slice(1), request);');
await writeFile(join(copy, 'inline.html'), (await readFile(join(copy, 'inline.html'), 'utf8')).replace('<script type="module"', '<script src="stub.js"></script>$&'));
const browser = await launchChrome();
const entries = [
  { entry: '1', db: 'a', dbName: 'Personal', title: 'Example account', username: 'alex@example.com', hasTotp: true, exact: true },
  { entry: '2', db: 'b', dbName: 'Work', title: 'A very long work account title that must truncate safely', username: 'alexandra.long-account-name@example.com', hasTotp: false, exact: true },
  { entry: '3', db: 'a', dbName: 'Personal', title: 'Other account', username: 'alex@accounts.example.com', hasTotp: true, exact: false }
];
const popupStates = ['matches', 'unencrypted', 'unencrypted-skip', 'ask', 'host-missing', 'app-unavailable', 'unpaired', 'pairing', 'locked', 'empty', 'bad-origin', 'no-fields', 'confirm', 'error', 'loading'];
const pairStates = ['comparison', 'success', 'declined', 'timeout', 'busy', 'app-unavailable', 'loading', 'host-missing', 'error'];
function stub({ state, locale, messages, count = 0 }) {
  const entryList = count ? Array.from({ length: count }, (_, i) => ({ ...entries[i % entries.length], entry: String(i), exact: true })) : entries;
  return `(() => {
    const messages = ${JSON.stringify(messages)}, state = ${JSON.stringify(state)};
    chrome.i18n.getUILanguage = () => ${JSON.stringify(locale)};
    chrome.i18n.getMessage = (key, substitutions) => { let value = messages[key]?.message || key; for (const [i, item] of (Array.isArray(substitutions) ? substitutions : [substitutions]).entries()) value = value.replaceAll('$' + (i + 1), item ?? ''); return value; };
    chrome.runtime.sendMessage = async request => {
      if (request.type === 'startPairing') {
        if (state === 'loading') return new Promise(() => {});
        const errors = { declined: 'pairing-declined', timeout: 'timeout', busy: 'pairing-busy', 'app-unavailable': 'not-running', 'host-missing': 'host-missing', error: 'unavailable' };
        return errors[state] ? { ok: false, error: errors[state] } : { code: '084291' };
      }
      if (request.type === 'getState') {
        if (state === 'loading') return new Promise(() => {});
        if (state === 'success') return { state: 'ready' };
        if (state === 'comparison') return { state: 'pairing' };
        return ['host-missing', 'app-unavailable', 'unpaired', 'pairing'].includes(state) ? { state } : state === 'error' ? { state: 'error', reason: 'disconnected' } : { state: 'ready' };
      }
      if (request.type === 'getTarget') return ['bad-origin', 'no-fields'].includes(state) ? { ok: false, error: state } : { tabId: 1, frameId: 2, origin: ['unencrypted', 'unencrypted-skip', 'ask'].includes(state) ? 'http://192.168.1.1:8123' : 'https://accounts.example.com', token: 'fixture' };
      if (request.type === 'getMatches') return { entries: ['empty', 'locked'].includes(state) ? [] : ${JSON.stringify(entryList)}, locked: state === 'locked' ? 1 : 0 };
      if (request.type === 'fill') return state === 'done' ? { ok: true } : new Promise(() => {});
      return { ok: true };
    };
    window.close = () => {};
    if (state === 'unencrypted-skip') localStorage.setItem('skipLocalQuestion', 'true'); else localStorage.removeItem('skipLocalQuestion');
  })();`;
}
// Every state of the in-page menu: the reply it is drawn from and, for a list, how many rows must be wholly in view.
const host = 'https://accounts.example.com', longHost = 'https://sign-in.customer-identity.accounts.internal.example.co.uk:8443';
const oneDb = entries.map(entry => ({ ...entry, db: 'a', dbName: 'Personal', exact: true }));
const list = (rows, extra = {}) => ({ ok: true, origin: host, kind: 'login', locked: 0, entries: rows, ...extra });
const menuStates = {
  logins: { reply: list(oneDb), rows: 2, more: true }, grouped: { reply: list(entries), rows: 2 }, code: { reply: list(oneDb, { kind: 'code' }), rows: 2, more: true },
  'partly-locked': { reply: list(oneDb, { locked: 1 }), rows: 2 }, suggestion: { reply: list(oneDb, { kind: 'new', generate: true }), rows: 1 },
  'suggestion-partly-locked': { reply: list(entries, { kind: 'new', generate: true, locked: 1 }), rows: 1 },
  confirm: { reply: list(oneDb), click: true }, loading: { reply: null }, locked: { reply: { ok: false, error: 'locked', origin: host } },
  empty: { reply: list([]) }, 'empty-long-host': { reply: list([], { origin: longHost }) }, 'empty-suggestion': { reply: list([], { origin: longHost, kind: 'new', generate: true }) },
  ...Object.fromEntries(['unpaired', 'pairing', 'app-unavailable', 'host-missing', 'error'].map(state => [state, { reply: { state, origin: host } }])),
  ...Object.fromEntries(Object.keys(reasons).filter(code => code !== 'locked').map(code => [`error-${code}`, { reply: { ok: false, error: code, origin: host } }]))
};
const menuNames = Object.keys(menuStates), columns = 5, gutter = 12;
const cell = i => ({ x: gutter + (i % columns) * (MENU.width + gutter), y: gutter + Math.floor(i / columns) * (MENU.height + gutter), width: MENU.width, height: MENU.height });
const menuReply = `window.menuReply = async (name, { action }) => {
  if (action === 'pointer') return { ok: true, pointer: 'outside' };
  const reply = ${JSON.stringify(Object.fromEntries(menuNames.map(name => [name, menuStates[name].reply])))}[name];
  return action === 'state' && reply ? structuredClone(reply) : new Promise(() => {});
};`;
// Runs in a menu frame. Only a list may scroll; every button is whole, big enough and has room for its focus ring.
const menuProbe = ({ rows, more, click }, confirming) => `(() => {
  const found = [], panel = document.querySelector('#panel'), box = e => e.getBoundingClientRect(), p = box(panel), listed = ${!!rows};
  const inside = (r, by) => r.top >= by.top - .5 && r.bottom <= by.bottom + .5 && r.left >= by.left - .5 && r.right <= by.right + .5;
  if (innerWidth !== ${MENU.width} || innerHeight !== ${MENU.height}) found.push('drawn at ' + innerWidth + 'x' + innerHeight);
  if (listed === !document.querySelector('.kf-login')) found.push('rows do not match the state');
  if (${!!click} !== (document.querySelector('#status').textContent === ${JSON.stringify(confirming)})) found.push('confirm state mismatch');
  if (!listed && panel.scrollHeight > panel.clientHeight) found.push('state overflows: ' + panel.scrollHeight + ' > ' + panel.clientHeight);
  if (document.documentElement.scrollHeight > innerHeight) found.push('page overflows');
  const unlock = document.querySelector('#content > .kf-secondary'), bottom = unlock ? box(unlock).top - 4 : p.bottom, logins = [...document.querySelectorAll('.kf-row')].map(box);
  const whole = logins.filter(r => r.bottom <= bottom + .5).length;
  if (whole < ${rows || 0}) found.push(whole + ' whole rows');
  if (${!!more} && !logins.some(r => r.top < bottom - 8 && r.bottom > bottom + .5)) found.push('no part of a further row in view');
  for (const b of document.querySelectorAll('#content > button, #footer button')) if (!inside(box(b), b.closest('#footer') ? document.documentElement.getBoundingClientRect() : p)) found.push(b.className + ' is not wholly in view');
  for (const b of document.querySelectorAll('button')) {
    const { width, height } = box(b); if (width < 28 || height < 28) found.push(b.className + ' is ' + width + 'x' + height);
    b.focus(); const s = getComputedStyle(b), ring = s.outlineStyle === 'none' ? 0 : Math.max(0, parseFloat(s.outlineOffset) + parseFloat(s.outlineWidth)), r = box(b);
    if (!b.matches(':focus-visible')) found.push('no focus ring to check on ' + b.className);
    if (!inside({ top: r.top - ring, bottom: r.bottom + ring, left: r.left - ring, right: r.right + ring }, b.closest('#panel') ? p : document.documentElement.getBoundingClientRect())) found.push(b.className + ' focus ring is clipped');
  }
  document.activeElement.blur(); panel.scrollTop = 0;
  return found;
})()`;
async function settle(tab, ready) {
  for (let i = 0; i < 100; ++i) { if (await tab.evaluate(`document.readyState === 'complete' && !!(${ready})`).catch(() => false)) return; await delay(30); }
  throw new Error(`Page never became ready: ${ready}`);
}
const problems = [];
async function screenshot(name, tab, check, layout = true) {
  await delay(70);
  if (layout) for (const problem of await tab.evaluate(layoutProbe)) { problems.push(`${name}: ${problem}`); console.log(`FAIL ${name}: ${problem}`); }
  const { data } = await tab.call('Page.captureScreenshot', { format: 'png' });
  await writeFile(join(out, `${name}.png`), Buffer.from(data, 'base64'));
  records.push({ file: `${name}.png`, check });
}
try {
  const { id } = await browser.send('Extensions.loadUnpacked', { path: copy });
  console.log(`Loaded extension ${id}`);
  for (const scheme of ['light', 'dark']) {
    for (const locale of ['en', 'de', 'ja', 'ru', 'fr', 'es', 'it', 'zh_CN', 'zh_TW']) {
      const messages = JSON.parse(await readFile(join(root, '_locales', locale, 'messages.json'), 'utf8'));
      const states = locale === 'en' ? popupStates : ['de', 'ja', 'ru'].includes(locale) ? ['matches', 'host-missing', 'pairing', 'ask', 'unencrypted-skip'] : ['matches', 'host-missing', 'ask', 'unencrypted-skip'];
      for (const state of states) {
        const tab = await browser.tab();
        try {
          await tab.call('Emulation.setDeviceMetricsOverride', { width: 340, height: 600, deviceScaleFactor: 2, mobile: false });
          await tab.call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }, { name: 'prefers-reduced-motion', value: 'reduce' }] });
          await tab.call('Page.addScriptToEvaluateOnNewDocument', { source: stub({ state, locale, messages }) });
          await tab.call('Page.navigate', { url: `chrome-extension://${id}/popup.html` });
          await settle(tab, state === 'loading' ? "document.querySelector('#status').textContent" : ['matches', 'unencrypted', 'unencrypted-skip', 'confirm', 'ask'].includes(state) ? "document.querySelector('.login')" : "document.querySelector('#state-icon').className !== 'kf-waiting'");
          if (state === 'confirm') await tab.evaluate(`document.querySelector('.login').click()`);
          // The longest title shown as the question names it.
          if (state === 'ask') await tab.evaluate(`document.querySelectorAll('.login')[1].click()`);
          if (['matches', 'unencrypted', 'unencrypted-skip'].includes(state)) await tab.evaluate(`document.querySelector('.login').focus()`);
          const height = await tab.evaluate('Math.ceil(document.querySelector("main").getBoundingClientRect().height)');
          await tab.call('Emulation.setDeviceMetricsOverride', { width: 340, height: Math.max(120, height), deviceScaleFactor: 2, mobile: false });
          await screenshot(`popup-${state}-${locale}-${scheme}`, tab, ['matches', 'unencrypted', 'unencrypted-skip'].includes(state) ? 'Row hierarchy, truncation, group spacing, code and reveal actions, keyboard focus.' : 'State glyph, readable wrapped copy, primary action and unclipped panel.');
        } finally { await tab.close(); }
      }
      const sheet = await browser.tab();
      try {
        const size = { width: gutter + columns * (MENU.width + gutter), height: gutter + Math.ceil(menuNames.length / columns) * (MENU.height + gutter) };
        await sheet.call('Emulation.setDeviceMetricsOverride', { ...size, deviceScaleFactor: 2, mobile: false });
        await sheet.call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }, { name: 'prefers-reduced-motion', value: 'reduce' }] });
        await sheet.call('Page.addScriptToEvaluateOnNewDocument', { source: stub({ state: 'matches', locale, messages }) + menuReply });
        await sheet.call('Page.navigate', { url: `chrome-extension://${id}/popup.html` });
        await settle(sheet, "document.querySelector('.login')");
        await sheet.evaluate(`(() => { document.body.style.cssText = 'width:auto;height:100vh'; document.body.replaceChildren(...${JSON.stringify(menuNames)}.map((name, i) => { const f = document.createElement('iframe'), c = ${JSON.stringify(menuNames.map((_, i) => cell(i)))}[i]; f.src = 'inline.html#' + name; f.style.cssText = 'position:fixed;border:0;border-radius:10px;left:' + c.x + 'px;top:' + c.y + 'px;width:' + c.width + 'px;height:' + c.height + 'px'; return f; })); })()`);
        // Drawn, and shown long enough for a click to count.
        await settle(sheet, `Array.from(frames).every(f => f.document.readyState === 'complete' && (f.location.hash === '#loading' || f.document.querySelector('.login') || f.document.querySelector('#state-icon').className !== 'kf-waiting'))`); await delay(500);
        const { frameTree } = await sheet.call('Page.getFrameTree');
        const at = cell(menuNames.indexOf('confirm')), [px, py] = [at.x + 60, at.y + 60];
        for (const type of ['mouseMoved', 'mousePressed', 'mouseReleased']) await sheet.call('Input.dispatchMouseEvent', { type, x: px, y: py, ...(type === 'mouseMoved' ? {} : { button: 'left', clickCount: 1 }) });
        await sheet.call('Input.dispatchMouseEvent', { type: 'mouseMoved', x: 2, y: 2 }); await delay(100);
        const shots = join(out, `menu-${locale}-${scheme}`);
        await writeFile(`${shots}.png`, Buffer.from((await sheet.call('Page.captureScreenshot', { format: 'png' })).data, 'base64'));
        records.push({ file: `menu-${locale}-${scheme}.png`, check: 'Every menu state at its real size: whole message and button, two rows and part of a third, footer and Unlock in view.' });
        for (const { frame } of frameTree.childFrames) {
          const name = new URL(frame.url + (frame.urlFragment ?? '')).hash.slice(1), label = `menu-${name}-${locale}-${scheme}`;
          const { executionContextId } = await sheet.call('Page.createIsolatedWorld', { frameId: frame.id });
          for (const probe of [layoutProbe, menuProbe(menuStates[name], messages.confirm.message)]) {
            const { result, exceptionDetails } = await sheet.call('Runtime.evaluate', { expression: probe, contextId: executionContextId, returnByValue: true });
            if (exceptionDetails) throw new Error(exceptionDetails.exception?.description || exceptionDetails.text);
            for (const problem of result.value) { problems.push(`${label}: ${problem}`); console.log(`FAIL ${label}: ${problem}`); }
          }
          if (name.startsWith('error-') && name !== 'error-disabled') continue;
          const { data } = await sheet.call('Page.captureScreenshot', { format: 'png', clip: { ...cell(menuNames.indexOf(name)), scale: 1 } });
          await writeFile(join(out, `${label}.png`), Buffer.from(data, 'base64')); records.push({ file: `${label}.png`, check: 'One menu state at its real size.' });
        }
      } finally { await sheet.close(); }
      if (locale !== 'en' && !['de', 'ja', 'ru'].includes(locale)) continue;
      for (const state of locale === 'en' ? pairStates : ['comparison', 'busy']) {
        const tab = await browser.tab();
        try {
          await tab.call('Emulation.setDeviceMetricsOverride', { width: 720, height: 640, deviceScaleFactor: 2, mobile: false });
          await tab.call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }] });
          await tab.call('Page.addScriptToEvaluateOnNewDocument', { source: stub({ state, locale, messages }) });
          await tab.call('Page.navigate', { url: `chrome-extension://${id}/pair.html` });
          await delay(state === 'success' ? 700 : 150);
          await screenshot(`pair-${state}-${locale}-${scheme}`, tab, 'Centered card, app identity, browser label, grouped code or terminal copy; no clipping.');
        } finally { await tab.close(); }
      }
    }
    const tab = await browser.tab();
    try {
      await tab.call('Page.navigate', { url: `chrome-extension://${id}/popup.html` });
      await delay(120);
      // The preview CSS is supplied through CDP, never added to a shipped page.
      // A toolbar strip with the 16 px action icon (srcset as Chrome picks it), then each PNG at its native device pixels.
      const toolbar = scheme === 'light' ? ['#dee1e6', '#ffffff', '#f1f3f4'] : ['#1f1f1f', '#35363a', '#282828'];
      for (const scale of [1, 2]) {
        await tab.call('Emulation.setDeviceMetricsOverride', { width: 320, height: 210, deviceScaleFactor: scale, mobile: false });
        await tab.evaluate(`(() => {
          const img = (src, size, srcset) => Object.assign(document.createElement('img'), { src, width: size, height: size, ...(srcset ? { srcset } : {}) });
          const bar = document.createElement('div'); bar.className = 'bar';
          const omnibox = document.createElement('div'); omnibox.className = 'omnibox';
          bar.append(omnibox, img('images/icon-16.png', 16, 'images/icon-16.png 1x, images/icon-32.png 2x'));
          const sizes = document.createElement('div'); sizes.className = 'sizes';
          for (const size of [16, 32, 48, 128]) sizes.append(img('images/icon-' + size + '.png', size / ${scale}));
          document.body.replaceChildren(bar, sizes);
        })()`);
        await tab.call('CSS.enable').catch(async () => { await tab.call('DOM.enable'); await tab.call('CSS.enable'); });
        const { frameTree } = await tab.call('Page.getFrameTree');
        const { styleSheetId } = await tab.call('CSS.createStyleSheet', { frameId: frameTree.frame.id });
        await tab.call('CSS.setStyleSheetText', { styleSheetId, text: `html,body{width:auto;height:100%;margin:0;background:${toolbar[0]}}body{display:block;padding:0}.bar{display:flex;align-items:center;gap:12px;height:40px;padding:0 12px;background:${toolbar[1]}}.omnibox{flex:1;height:28px;border-radius:14px;background:${toolbar[2]}}.sizes{display:flex;align-items:end;gap:16px;padding:14px 12px}img{display:block}` });
        await delay(100);
        await screenshot(`icons-${scheme}-${scale}x`, tab, 'Toolbar-size icon beside an omnibox, then the 16/32/48/128 PNGs at native pixels; key legible, corners transparent.', false);
      }
    } finally { await tab.close(); }
  }
  // Stress the bounded list and confirm the header stays outside its scroll container.
  const tab = await browser.tab();
  try {
    const messages = JSON.parse(await readFile(join(root, '_locales/en/messages.json'), 'utf8'));
    await tab.call('Emulation.setDeviceMetricsOverride', { width: 340, height: 600, deviceScaleFactor: 2, mobile: false });
    await tab.call('Page.addScriptToEvaluateOnNewDocument', { source: stub({ state: 'matches', locale: 'en', messages, count: 50 }) });
    await tab.call('Page.navigate', { url: `chrome-extension://${id}/popup.html` }); await settle(tab, "document.querySelector('.login')");
    await screenshot('popup-50-rows-top', tab, '50 rows contained in the scrolling panel; fixed header.');
    await tab.evaluate('document.querySelectorAll(".login")[49].focus()');
    const headerTop = await tab.evaluate('document.querySelector("header").getBoundingClientRect().top');
    if (headerTop !== 0) throw new Error(`Header moved to ${headerTop} when the last row took focus`);
    await screenshot('popup-50-rows-bottom', tab, 'Last row reachable by focus, labels truncate, header stays visible.');
  } finally { await tab.close(); }
  // Pointer hover and keyboard selection, driven through real input events.
  for (const scheme of ['light', 'dark']) {
    const tab = await browser.tab();
    try {
      const messages = JSON.parse(await readFile(join(root, '_locales/en/messages.json'), 'utf8'));
      await tab.call('Emulation.setDeviceMetricsOverride', { width: 340, height: 330, deviceScaleFactor: 2, mobile: false });
      await tab.call('Emulation.setEmulatedMedia', { features: [{ name: 'prefers-color-scheme', value: scheme }] });
      await tab.call('Page.addScriptToEvaluateOnNewDocument', { source: stub({ state: 'matches', locale: 'en', messages }) });
      await tab.call('Page.navigate', { url: `chrome-extension://${id}/popup.html` }); await settle(tab, "document.querySelector('.login')");
      const key = async (key, code, keyCode) => { for (const type of ['rawKeyDown', 'keyUp']) await tab.call('Input.dispatchKeyEvent', { type, key, code, windowsVirtualKeyCode: keyCode }); };
      // Headless Chrome does not update :hover from synthetic mouse moves, so force the pseudo-class.
      await tab.call('DOM.enable'); await tab.call('CSS.enable');
      const { root: documentNode } = await tab.call('DOM.getDocument');
      const { nodeIds } = await tab.call('DOM.querySelectorAll', { nodeId: documentNode.nodeId, selector: '.kf-row' });
      await tab.call('CSS.forcePseudoState', { nodeId: nodeIds[1], forcedPseudoClasses: ['hover'] });
      await screenshot(`popup-matches-hover-${scheme}`, tab, 'Forced :hover on an unselected row shows the hover fill and its quiet action; first row stays selected.');
      await tab.call('CSS.forcePseudoState', { nodeId: nodeIds[1], forcedPseudoClasses: [] });
      await key('ArrowDown', 'ArrowDown', 40);
      await key('Tab', 'Tab', 9);
      await screenshot(`popup-matches-keyboard-${scheme}`, tab, 'ArrowDown moved the selection; Tab moved focus to the row action with a visible ring.');
    } finally { await tab.close(); }
  }
  await writeFile(join(out, 'screenshots.json'), JSON.stringify(records, null, 2) + '\n');
  console.log(`${records.length} screenshots saved to ${out}; ${records.length - 4 - new Set(problems.map(p => p.split(':')[0])).size} of ${records.length - 4} page captures passed the layout and contrast checks`);
  if (problems.length) process.exitCode = 1;
} finally { await browser.close(); await rm(copy, { recursive: true, force: true }); }
