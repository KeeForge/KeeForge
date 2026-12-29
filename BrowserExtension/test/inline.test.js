import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import vm from 'node:vm';
import { Background, prepareInlineDocument } from '../src/background.js';
import { fillDocument } from '../src/fill.js';
import { FakeTimers, Event } from './fakes.js';
import { MENU } from '../tools/menu-size.mjs';
function setup(kind = 'login', documentId = 'doc') {
  if (documentId === null) documentId = undefined;
  const sender = { id: 'self', tab: { id: 7 }, frameId: 3, documentId, url: 'https://frame.example/path', origin: 'https://frame.example' };
  const menuSender = { id: 'self', tab: { id: 7 }, frameId: 9, url: 'chrome-extension://self/inline.html#token' };
  const requests = [], closed = [], fills = [];
  let pin = 'pin', currentDocument = documentId;
  const api = {
    runtime: { id: 'self', getURL: path => 'chrome-extension://self/' + path, onMessage: new Event() },
    tabs: { get: async () => ({ url: 'https://top.example/' }), sendMessage: async (...args) => closed.push(args), create: async () => {} },
    scripting: { executeScript: async ({ target, func }) => [{ frameId: 3, documentId: currentDocument, result: func === prepareInlineDocument ? { kind, token: pin } : { token: pin, origin: sender.origin, href: sender.url } }] }
  };
  const connection = { getState: () => ({ state: 'ready' }), open: async () => {}, close() {}, request: async (type, fields) => {
    requests.push({ type, fields });
    if (type === 'matches') return { ok: true, entries: [{ entry: 'with-code', hasTotp: true }, { entry: 'without-code', hasTotp: false }], locked: 0 };
    return type === 'credential' ? { ok: true, ...(fields.totp ? { totp: '123456' } : { username: 'demo', password: 'disposable' }) } : { ok: true };
  } };
  const b = new Background({ api, connection, timers: new FakeTimers(), injectCredential: async (target, value, codeOnly) => fills.push({ target, value: { ...value }, codeOnly }) });
  const open = () => b.openMenu(sender);
  const call = (token, action, fields = {}, from = menuSender) => b.handleMenu({ token, action, ...fields }, from);
  return { b, api, sender, menuSender, requests, closed, fills, connection, open, call, navigate() { pin = 'new'; currentDocument = 'new-doc'; } };
}
test('inline selection derives tab/frame/document/origin and kind from sender and isolated inspection only', async () => {
  const s = setup();
  assert.deepEqual(s.requests, []);
  s.b.listen();
  const listener = [...s.api.runtime.onMessage.listeners][0];
  const response = await new Promise(resolve => listener({ type: 'openInlineMenu', tabId: 999, frameId: 0, documentId: 'forged', origin: 'https://evil.example', kind: 'code' }, s.sender, resolve));
  const session = s.b.menus.get(7);
  assert.deepEqual({ tab: session.tabId, frame: session.frameId, document: session.documentId, origin: session.origin, kind: session.kind }, { tab: 7, frame: 3, document: 'doc', origin: 'https://frame.example', kind: 'login' });
  assert.ok(response.token.length >= 32); assert.deepEqual(s.requests, []);
  await s.call(response.token, 'state');
  assert.deepEqual(s.requests, [{ type: 'matches', fields: { origin: 'https://frame.example' } }]);
});
test('inline refuses opaque/insecure/mismatched or nonextension content senders', async () => {
  for (const patch of [{ origin: 'null' }, { origin: 'https://evil.example' }, { id: 'other' }, { tab: undefined }, { url: 'http://evil.example', origin: 'http://evil.example' }]) {
    const s = setup(); await assert.rejects(s.b.openMenu({ ...s.sender, ...patch })); assert.deepEqual(s.requests, []);
  }
});
test('token replacement revokes the old menu, closes only its recorded frame, rejects wrong senders', async () => {
  const s = setup(), first = await s.open(), second = await s.open();
  assert.notEqual(first.token, second.token);
  assert.deepEqual(s.closed[0], [7, { type: 'closeInlineMenu', token: first.token, refocus: false }, { frameId: 3, documentId: 'doc' }]);
  await assert.rejects(s.call(first.token, 'state'));
  for (const patch of [{ id: 'other' }, { frameId: 0 }, { tab: { id: 8 } }, { tab: undefined }, { url: 'chrome-extension://self/popup.html' }, { url: 'chrome-extension://self/inline.html.evil' }, { url: 'https://example.com/inline.html' }]) await assert.rejects(s.call(second.token, 'state', {}, { ...s.menuSender, ...patch }));
  assert.deepEqual(s.requests, []);
});
for (const kind of ['login', 'code']) test(`${kind} inline field filters rows, requests correct reply kind and closes after guarded fill`, async () => {
  const s = setup(kind), { token } = await s.open();
  const reply = await s.call(token, 'state'); assert.equal(reply.entries.length, kind === 'code' ? 1 : 2);
  assert.deepEqual(await s.call(token, 'fill', { entry: 'with-code', db: 'db' }), { ok: true });
  assert.equal(s.requests.at(-1).fields.totp, kind === 'code' ? true : undefined);
  assert.equal(s.fills[0].codeOnly, kind === 'code'); assert.equal(s.fills[0].target.inline, true);
  assert.equal(s.b.menus.size, 0); assert.equal(s.closed.length, 1);
  await assert.rejects(s.call(token, 'state'));
});
test('secondary code action, wrong reply kind and document replacement retain safeguards', async () => {
  const s = setup(), { token } = await s.open();
  await s.call(token, 'fill', { entry: 'with-code', db: 'db', totp: true }); assert.equal(s.fills[0].codeOnly, true);
  for (const mode of ['wrong-kind', 'navigate', 'replace-session', 'close']) {
    const s = setup(), { token } = await s.open(), request = s.connection.request;
    s.connection.request = async (...args) => {
      const value = await request(...args);
      if (mode === 'wrong-kind') value.totp = '123456';
      if (mode === 'navigate') s.navigate();
      if (mode === 'replace-session') await s.open();
      if (mode === 'close') await s.b.closeMenu(s.b.menus.get(7));
      return value;
    };
    await assert.rejects(s.call(token, 'fill', { entry: 'with-code', db: 'db' })); assert.equal(s.fills.length, 0);
  }
});
test('Firefox frame targeting without documentId still refuses stale pins', async () => {
  const s = setup('login', null), { token } = await s.open();
  s.navigate(); await assert.rejects(s.call(token, 'state')); assert.equal(s.requests.length, 0);
});
test('openMenu refuses a document whose inspection disagrees with the prepared field (origin, document or pin)', async () => {
  for (const change of [
    { result: { origin: 'https://other.example', href: 'https://other.example/' } },
    { documentId: 'other-doc' },
    { result: { token: 'replaced' } },
  ]) {
    const s = setup(); let calls = 0;
    const execute = s.api.scripting.executeScript;
    s.api.scripting.executeScript = async options => {
      const results = await execute(options);
      if (++calls === 2) {
        if (change.documentId) results[0].documentId = change.documentId;
        if (change.result) results[0].result = { ...results[0].result, ...change.result };
      }
      return results;
    };
    await assert.rejects(s.open()); assert.equal(s.b.menus.size, 0);
  }
});
test('the first inline document owns the session; another document with the token is refused and closes it', async () => {
  const s = setup(), { token } = await s.open();
  await s.call(token, 'state', {}, { ...s.menuSender, documentId: 'menu-1' });
  await assert.rejects(s.call(token, 'state', {}, { ...s.menuSender, documentId: 'menu-2' }));
  assert.equal(s.b.menus.size, 0); assert.equal(s.closed.length, 1);
});
test('menu close and fill reach only the recorded content frame, through the browser, with refocus', async () => {
  let s = setup(), { token } = await s.open();
  assert.deepEqual(await s.call(token, 'close', { refocus: true }), { ok: true });
  assert.deepEqual(s.closed, [[7, { type: 'closeInlineMenu', token, refocus: true }, { frameId: 3, documentId: 'doc' }]]);
  s = setup(); ({ token } = await s.open());
  await s.call(token, 'fill', { entry: 'without-code', db: 'db' });
  assert.deepEqual(s.closed, [[7, { type: 'closeInlineMenu', token, refocus: true }, { frameId: 3, documentId: 'doc' }]]);
});
test('a user-name step session injects the user name only', async () => {
  const s = setup('username'), { token } = await s.open();
  assert.deepEqual(await s.call(token, 'fill', { entry: 'without-code', db: 'db' }), { ok: true });
  assert.equal(s.fills[0].target.kind, 'username');
  const { injectCredential } = await import('../src/fill.js');
  let args;
  await injectCredential({ scripting: { executeScript: async options => { args = options.args; return [{ frameId: 3, result: { username: true } }]; } } }, s.fills[0].target, { username: 'demo', password: 'secret' });
  assert.deepEqual(args[1], { username: 'demo' });
});
test('popup selection closes an open inline menu for that tab before replacing the pin', async () => {
  const s = setup(), { token } = await s.open();
  s.api.scripting.executeScript = async ({ func }) => [{ frameId: 0, documentId: 'doc', result: func.name === 'inspectDocument' ? { token: 'p', origin: 'https://top.example', href: 'https://top.example/' } : { fillable: true, focused: true, token: 'p' } }];
  await s.b.handle({ type: 'getTarget', tabId: 7 });
  assert.equal(s.b.menus.size, 0); assert.deepEqual(s.closed[0][1], { type: 'closeInlineMenu', token, refocus: false });
});
test('the in-field key glyph is the path of images/key.svg', async () => {
  const svg = await readFile(new URL('../images/key.svg', import.meta.url), 'utf8');
  const source = await readFile(new URL('../src/content.js', import.meta.url), 'utf8');
  assert.equal(source.match(/const KEY_PATH = '([^']+)'/)[1], svg.match(/ d="([^"]+)"/)[1]);
  assert.doesNotMatch(await readFile(new URL('../inline.html', import.meta.url), 'utf8'), /<svg/);
});

// A minimal DOM for running src/content.js in a vm context.
function contentPage({ origin = 'https://example.com', readyState = 'complete', withInput = true } = {}) {
  const callbacks = [], events = {}, requests = [], told = [], created = [], observers = [];
  let now = 1000;
  class Node {
    constructor(tag) { this.tag = tag; this.style = { cssText: '' }; this.listeners = {}; this.children = []; this.isConnected = true; this.dataset = {}; this.attributes = {}; }
    append(...nodes) { for (const node of nodes) { node.parentNode = this; node.isConnected = true; } this.children.push(...nodes); }
    attachShadow() { this.root = new Node('shadow'); Object.defineProperty(this.root, 'activeElement', { get: () => document.activeElement?.parentNode === this.root ? document.activeElement : null }); return this.root; }
    setAttribute(name, value) { this.attributes[name] = value; }
    getAttribute(name) { return this.attributes[name] ?? null; }
    addEventListener(type, fn) { (this.listeners[type] ??= []).push(fn); }
    dispatch(type, event = {}) { for (const fn of this.listeners[type] || []) fn(event); }
    remove() { this.isConnected = false; }
    querySelectorAll() { return []; }
    matches() { return false; }
    focus() { document.activeElement = this; }
    getBoundingClientRect() {
      if (this.rect) return this.rect;
      const [left, top, width, height] = ['left', 'top', 'width', 'height'].map(key => parseFloat(this.style[key]) || 0);
      return { left, top, width, height, right: left + width, bottom: top + height };
    }
  }
  class Input extends Node {
    type = 'text'; autocomplete = 'username'; form = null; rect = { left: 10, right: 250, top: 30, bottom: 70, width: 240, height: 40 };
    getClientRects() { return [this.rect]; }
    animations = [];
    getAnimations() { return this.animations; }
  }
  const input = new Input('input');
  const styles = new Map();
  const html = new Node('html');
  const document = { documentElement: html, body: new Node('body'), readyState, activeElement: null, hasFocus: () => true, fullscreenElement: null,
    createElement: tag => { const node = new Node(tag); if (tag === 'iframe') node.contentDocument = null; created.push(node); return node; },
    createElementNS: (ns, tag) => new Node(tag), querySelector: () => null,
    querySelectorAll: selector => withInput && selector === 'input' ? [input] : [], getElementsByTagName: () => (withInput ? [input] : []) };
  input.ownerDocument = document;
  let runtimeListener;
  const context = { document, Element: class { get shadowRoot() { return this.openRoot ?? null; } }, HTMLInputElement: Input, innerWidth: 520, innerHeight: 600, crypto, origin, location: { href: 'https://example.com/', origin },
    getComputedStyle: node => ({ display: 'block', visibility: 'visible', opacity: '1', direction: 'ltr', backgroundColor: 'rgb(255, 255, 255)', colorScheme: 'normal', color: 'rgba(0, 0, 0, 0)', ...styles.get(node) }),
    performance: { now: () => now }, MutationObserver: class { constructor(fn) { this.fn = fn; observers.push(this); } observe(target, options) { this.options = options; } disconnect() { this.off = true; } },
    setTimeout: () => 1, clearTimeout() {}, setInterval: () => assert.fail('no interval'), requestAnimationFrame: callback => callbacks.push(callback),
    addEventListener: (type, fn, capture) => { assert.equal(capture, true, type); (events[type] ??= []).push(fn); },
    chrome: { i18n: { getMessage: key => key }, runtime: { id: 'self', getURL: path => 'chrome-extension://self/' + path, onMessage: { addListener: fn => { runtimeListener = fn; } }, sendMessage: async request => { if (request.type === 'menuPointer') { assert.equal(request.token, 'menu-token'); told.push(request.pointer); return { ok: true }; } requests.push(request); return { token: 'menu-token' }; } } } };
  const fire = (type, event = {}) => { for (const fn of events[type] || []) fn(event); };
  // Runs one frame: callbacks queued meanwhile (the open menu's watcher) wait for the next.
  const frames = (count = 1) => { while (count-- > 0) { now += 16; for (const callback of callbacks.splice(0)) callback(); } };
  return { context, document, input, html, events, fire, frames, requests, told, created, observers, styles, runtime: (message, sender = { id: 'self' }) => runtimeListener(message, sender), Node };
}
const contentSource = () => readFile(new URL('../src/content.js', import.meta.url), 'utf8');
const settle = () => new Promise(resolve => setImmediate(resolve));
test('classic content script contains the exact shared fill function, registers listeners at start and never messages on discovery', async () => {
  const source = await contentSource();
  assert.equal(source.split('// BEGIN shared fillDocument\n')[1].split('\n// END shared fillDocument')[0], fillDocument.toString());
  const page = contentPage({ readyState: 'loading' });
  vm.runInNewContext(source, page.context);
  // Listeners exist before any page script could add its own; nothing else happens until the DOM is ready.
  for (const type of ['pointerdown', 'keydown', 'DOMContentLoaded', 'focusin']) assert.ok(page.events[type], type);
  assert.equal(page.events.message, undefined);
  assert.equal(page.html.children.length, 0); assert.equal(page.observers.length, 0);
  page.fire('DOMContentLoaded'); page.frames();
  assert.equal(page.html.children.length, 1);
  page.fire('resize'); page.fire('scroll'); page.frames();
  assert.deepEqual(page.requests, []);
  assert.ok(page.observers[0].options.attributeFilter.includes('style'));
});
test('a document without inputs gets no host or update loop until an input appears', async () => {
  const page = contentPage({ withInput: false });
  vm.runInNewContext(await contentSource(), page.context);
  page.frames();
  assert.equal(page.html.children.length, 0);
  assert.equal(page.observers.length, 1); assert.equal(JSON.stringify(page.observers[0].options), '{"childList":true,"subtree":true}');
  page.observers[0].fn([]); assert.equal(page.html.children.length, 0);
});
test('an input that exists only inside an open shadow root wakes the script, and its root is observed', async () => {
  const page = contentPage({ withInput: false });
  const root = { querySelectorAll: () => [], querySelector: () => null }, shadowHost = { openRoot: root };
  page.document.querySelectorAll = selector => selector === '*' ? [shadowHost] : [];
  vm.runInNewContext(await contentSource(), page.context); page.frames();
  // The empty root is watched by the gate; nothing is drawn yet.
  assert.equal(page.html.children.length, 0); assert.equal(page.observers.length, 1);
  root.querySelector = selector => selector === 'input' ? page.input : null;
  page.fire('load'); page.frames();
  assert.equal(page.html.children.length, 1); assert.equal(page.observers[0].off, true);
  assert.deepEqual(page.requests, []);
});
test('sandboxed (opaque-origin) frames get nothing at all', async () => {
  const page = contentPage({ origin: 'null' });
  vm.runInNewContext(await contentSource(), page.context);
  page.frames();
  assert.equal(page.html.children.length, 0); assert.deepEqual(page.events, {});
});
test('the key clears a site control that covers any part of its place, but not a label across the field', async () => {
  for (const [label, left, right, expected] of [['covers its middle', 220, 246, 196], ['only its inner end', 214, 234, 190], ['only its outer end', 240, 250, 216], ['clear of it', 200, 220, 226], ['a wide label', 12, 240, 226]]) {
    const page = contentPage(), eye = new page.Node('button');
    eye.rect = { left, right, top: 40, bottom: 60, width: right - left, height: 20 }; eye.contains = () => false;
    page.document.elementsFromPoint = (x, y) => x >= left && x < right && y >= 40 && y < 60 ? [eye, page.input] : [page.input];
    vm.runInNewContext(await contentSource(), page.context); page.frames();
    const button = page.html.children[0].root.children.find(node => node.tag === 'button');
    assert.equal(button.style.left, expected + 'px', label);
  }
});
async function openContentMenu({ placed = true, prepare, click = {} } = {}) {
  const page = contentPage(); prepare?.(page);
  vm.runInNewContext(await contentSource(), page.context); page.frames();
  const host = page.html.children[0], button = host.root.children.find(node => node.tag === 'button');
  button.dispatch('click', { isTrusted: true, preventDefault() {}, ...click }); await settle();
  const frame = host.root.children.find(node => node.tag === 'iframe');
  if (placed) { frame.dispatch('load'); page.frames(8); }
  return { page, host, button, frame };
}
test('only the frame that opened a menu says where the cursor was, and the menu can ask', async () => {
  const s = setup(), { token } = await s.open();
  s.b.listen(); const listener = [...s.api.runtime.onMessage.listeners][0];
  const tell = (fields, sender = s.sender) => new Promise(resolve => listener({ type: 'menuPointer', token, pointer: 'outside', ...fields }, sender, resolve));
  assert.deepEqual(await s.call(token, 'pointer'), { ok: true, pointer: undefined });
  for (const [fields, sender] of [[{ token: 'wrong' }], [{ pointer: 'anything' }], [{}, { ...s.sender, frameId: 4 }], [{}, { ...s.sender, documentId: 'other' }]]) assert.equal((await tell(fields, sender)).ok, false);
  assert.deepEqual(await s.call(token, 'pointer'), { ok: true, pointer: undefined });
  assert.deepEqual(await tell({}), { ok: true });
  assert.deepEqual(await s.call(token, 'pointer'), { ok: true, pointer: 'outside' });
  assert.deepEqual(s.requests, [], 'nothing reaches the app');
});
test('content buttons reject synthetic clicks, use their own colour, and disclose only a token', async () => {
  const page = contentPage();
  vm.runInNewContext(await contentSource(), page.context); page.frames();
  const host = page.html.children[0], button = host.root.children.find(node => node.tag === 'button'); assert.ok(button);
  // The field's text is transparent (computed colour above); the button's colour comes from our stylesheet, keyed by background.
  assert.equal(button.style.color, undefined); assert.equal(button.dataset.tone, 'light');
  assert.match(host.root.children[0].textContent, /button\{[^}]*color:#6b6b70/);
  page.styles.set(page.input, { backgroundColor: 'rgb(20, 20, 24)' }); page.fire('toggle'); page.frames();
  assert.equal(button.dataset.tone, 'dark');
  button.dispatch('click', { isTrusted: false, preventDefault() {} }); await settle(); assert.deepEqual(page.requests, []);
  button.dispatch('click', { isTrusted: true, preventDefault() {} }); await settle();
  assert.deepEqual(JSON.parse(JSON.stringify(page.requests)), [{ type: 'openInlineMenu' }]);
  const frame = host.root.children.find(node => node.tag === 'iframe');
  assert.equal(frame.src, 'chrome-extension://self/inline.html#menu-token'); assert.equal(frame.title, 'inlineFrameTitle');
  assert.deepEqual([frame.style.width, frame.style.height], [MENU.width + 'px', MENU.height + 'px']);
  page.runtime({ type: 'closeInlineMenu', token: 'wrong' }); assert.equal(frame.isConnected, true);
  page.runtime({ type: 'closeInlineMenu', token: 'menu-token' }, { id: 'other' }); assert.equal(frame.isConnected, true);
  page.runtime({ type: 'closeInlineMenu', token: 'menu-token', refocus: true }); assert.equal(frame.isConnected, false);
  assert.equal(page.document.activeElement, page.input); assert.equal(page.requests.length, 1);
  assert.match(host.style.cssText, /width:0!important;height:0!important/);
  // An orphaned copy (extension updated or removed) removes its UI and never messages.
  page.context.chrome.runtime.id = undefined;
  page.fire('scroll'); page.frames();
  assert.equal(host.isConnected, false);
  button.dispatch('click', { isTrusted: true, preventDefault() {} }); await settle(); assert.equal(page.requests.length, 1);
});
test('the menu closes when its field or frame moves, its host is restyled, or its frame loads a second document', async () => {
  for (const [label, act] of [
    ['field moved', ({ page }) => { page.input.rect = { ...page.input.rect, top: 32, bottom: 72 }; }],
    ['frame moved', ({ frame }) => { frame.style.left = '40px'; }],
    ['host restyled', ({ host }) => { host.style.cssText += 'opacity:0'; }],
    ['second load', ({ frame }) => { frame.dispatch('load'); }],
    ['replaced document', ({ frame }) => { frame.contentDocument = { URL: 'about:blank' }; }]
  ]) {
    const opened = await openContentMenu();
    opened.page.frames(); assert.equal(opened.frame.isConnected, true, label);
    act(opened); opened.page.frames();
    assert.equal(opened.frame.isConnected, false, label);
    assert.deepEqual(JSON.parse(JSON.stringify(opened.page.requests.at(-1))), { type: 'closeInlineMenu', token: 'menu-token' }, label);
  }
});
const at = (page, top) => { page.input.rect = { ...page.input.rect, top, bottom: top + 40 }; };
const parked = frame => frame.isConnected && frame.style.top === '-10000px';
test('a field that focus sets moving gets its menu once it is still, and the menu never follows it afterwards', async () => {
  const { page, frame } = await openContentMenu({ placed: false });
  assert.ok(parked(frame)); frame.dispatch('load'); assert.equal(page.document.activeElement, page.input, 'the field keeps focus');
  for (const top of [30, 28.6, 26, 23, 22, 24, 27, 29.7, 30]) { at(page, top); page.frames(); assert.ok(parked(frame), String(top)); }
  page.frames(2); assert.ok(parked(frame), 'a pause of two frames is not rest');
  page.frames(6);
  assert.deepEqual([frame.isConnected, frame.style.left, frame.style.top], [true, '10px', '76px']);
  at(page, 31); page.frames(); assert.deepEqual([frame.isConnected, frame.style.top], [true, '76px'], 'one pixel is tolerated and not followed');
  at(page, 31.5); page.frames(); assert.equal(frame.isConnected, false, 'more than a pixel closes');
});
test('a field whose animation has not started yet is not at rest', async () => {
  const { page, frame } = await openContentMenu({ placed: false });
  frame.dispatch('load');
  page.input.animations = [{ pending: true }]; page.frames(10); assert.ok(parked(frame), 'pending');
  page.input.animations = [{ pending: false }];
  for (const top of [28, 25, 22]) { at(page, top); page.frames(); assert.ok(parked(frame), String(top)); }
  page.frames(6);
  assert.deepEqual([frame.isConnected, frame.style.top], [true, '68px']);
});
test('the menu is placed from the drawn box around a bare input, or from the input itself', async () => {
  const border = Object.fromEntries(['Top', 'Right', 'Bottom', 'Left'].flatMap(side => [[`border${side}Width`, '1px'], [`border${side}Color`, 'rgb(0, 0, 0)']]));
  const clear = { boxShadow: 'none', backgroundColor: 'rgba(0, 0, 0, 0)' };
  // [inset left, top, right, bottom] of the input in its box; the first seven are measured on real sites. `inner` is a wrapper in between.
  const beside = { left: 220, top: 130, right: 440, bottom: 150, width: 220, height: 20 };
  for (const [label, inset, { box = border, input = {}, other = null, form = false, inner = null, innerStyle = false } = {}, expected] of [
    ['Instagram', [15, 11, 15, 11], {}, true], ['Reddit password', [16, 18, 48, 18], { box: { backgroundColor: 'rgb(20, 30, 0)' } }, true], ['X, label inside', [10, 32, 10, 10], {}, true],
    ['Walmart', [17, 17, 17, 17], {}, true], ['Roblox password', [13, 10, 43, 10], {}, true], ['Chase password', [0, 0, 65.5, 4], {}, true],
    ['Instagram, in an undrawn wrapper 2 px narrower on each side', [15, 11, 15, 11], { inner: [-2, 0, -2, 0] }, true], ['a drawn wrapper smaller than the input', [15, 11, 15, 11], { inner: [-2, 0, -2, 0], input: {}, innerStyle: true }, false],
    ['X, transparent second input', [10, 32, 10, 10], { other: { style: { opacity: '0' } } }, true], ['X, hidden second input', [10, 32, 10, 10], { other: { style: { visibility: 'hidden' } } }, true],
    ['X, one-pixel second input', [10, 32, 10, 10], { other: { rect: { ...beside, height: 1 } } }, true], ['a visible disabled second input', [10, 32, 10, 10], { other: { disabled: true } }, false],
    ['nothing drawn', [15, 11, 15, 11], { box: {} }, false], ['input draws its own border', [15, 11, 15, 11], { input: border }, false],
    ['two fields', [15, 11, 15, 11], { other: {} }, false], ['a form', [15, 11, 15, 11], { form: true }, false], ['a card', [30, 60, 30, 60], {}, false], ['wider than a field box', [15, 11, 200, 11], {}, false]
  ]) {
    let r;
    const { frame, page } = await openContentMenu({ prepare: page => {
      class Form extends page.Node {} page.context.HTMLFormElement = Form;
      const wrapper = new (form ? Form : page.Node)('div'), [left, top, right, bottom] = inset;
      page.input.rect = { left: 210, top: 130, right: 450, bottom: 150, width: 240, height: 20 };
      r = { left: 210 - left, top: 130 - top, right: 450 + right, bottom: 150 + bottom }; r.width = r.right - r.left; r.height = r.bottom - r.top;
      wrapper.rect = r; const second = other && Object.assign(new page.context.HTMLInputElement('input'), { ownerDocument: page.document, matches: () => !!other.disabled, disabled: !!other.disabled, rect: other.rect ?? beside });
      if (second) { page.styles.set(second, other.style ?? {}); second.checkVisibility = () => !['0'].includes(other.style?.opacity) && other.style?.visibility !== 'hidden'; }
      wrapper.querySelectorAll = () => second ? [page.input, second] : [page.input];
      page.input.parentElement = wrapper;
      if (inner) {
        const between = new page.Node('div'), [l, t, rr, bb] = inner;
        between.rect = { left: 210 - l, top: 130 - t, right: 450 + rr, bottom: 150 + bb, width: 240 + l + rr, height: 20 + t + bb };
        between.querySelectorAll = () => [page.input]; between.parentElement = wrapper; page.input.parentElement = between;
        page.styles.set(between, { ...clear, ...(innerStyle ? border : {}) });
      }
      page.styles.set(page.input, { ...clear, ...input }); page.styles.set(wrapper, { ...clear, ...box });
    } });
    const from = expected ? r : page.input.rect;
    assert.deepEqual([frame.isConnected, frame.style.left, frame.style.top], [true, from.left + 'px', from.bottom + 6 + 'px'], label);
  }
});
test('the menu opens beside the field where there is room, level with it and next to its key', async () => {
  const at = (rect, { width = 1000, height = 600, direction = 'ltr' } = {}) => openContentMenu({ prepare: page => { page.context.innerWidth = width; page.context.innerHeight = height; page.input.rect = { ...rect, right: rect.left + rect.width, bottom: rect.top + rect.height }; page.styles.set(page.input, { direction }); } });
  const field = { left: 300, top: 100, width: 240, height: 40 }, needed = 540 + 2 * MENU.margin + MENU.width;
  for (const [label, rect, options, left, top] of [
    ['room beside', field, {}, 540 + MENU.margin, 100], ['just enough room', field, { width: needed }, 540 + MENU.margin, 100],
    ['one pixel short: below', field, { width: needed - 1 }, 300, 140 + MENU.gap], ['near the bottom edge', { ...field, top: 550 }, {}, 540 + MENU.margin, 600 - MENU.margin - MENU.height],
    ['right to left', field, { direction: 'rtl' }, 300 - MENU.margin - MENU.width, 100], ['right to left without room', { ...field, left: 100 }, { direction: 'rtl' }, Math.max(MENU.margin, 340 - MENU.width), 140 + MENU.gap]
  ]) {
    const { frame } = await at(rect, options);
    assert.deepEqual([frame.isConnected, frame.style.left, frame.style.top], [true, left + 'px', top + 'px'], label);
  }
});
test('nor can a field moved after the click bring a menu beside it under the cursor', async () => {
  const rect = (left, top) => ({ left, top, width: 240, height: 40, right: left + 240, bottom: top + 40 });
  const click = { detail: 1, clientX: 526, clientY: 250, pointerType: 'mouse' }, prepare = page => { page.context.innerWidth = 1000; page.input.rect = rect(300, 230); };
  for (const [label, to, connected] of [['still', rect(300, 230), true], ['moved on', rect(320, 230), true], ['moved left under it', rect(180, 200), false], ['moved left and up under it', rect(100, 120), false]]) {
    const { page, frame } = await openContentMenu({ prepare, click, placed: false });
    page.input.rect = to; frame.dispatch('load'); page.frames(12);
    assert.equal(frame.isConnected, connected, label);
  }
});
test('a field moved after the click cannot bring the menu under the cursor', async () => {
  const rect = (left, top) => ({ left, top, width: 240, height: 40, right: left + 240, bottom: top + 40 });
  const point = { detail: 1, clientX: 236, clientY: 250 }, start = page => { page.context.innerWidth = 540; page.input.rect = rect(10, 230); };
  for (const [label, to, connected] of [['still', rect(10, 230), true], ['moved clear of the cursor', rect(10, 222), true], ['under the cursor', rect(10, 120), false], ['beside the cursor', rect(10, 197), false], ['a card right of the cursor', rect(300, 120), true]]) {
    const { page, frame } = await openContentMenu({ prepare: start, click: point, placed: false });
    page.input.rect = to; frame.dispatch('load'); page.frames(12);
    assert.equal(frame.isConnected, connected, label);
    if (connected) assert.notEqual(frame.style.top, '-10000px', label);
  }
  // The page's own click listener runs before the key's: what counts is where the key was drawn.
  const page = contentPage(); start(page);
  vm.runInNewContext(await contentSource(), page.context); page.frames();
  const root = page.html.children[0].root, key = root.children.find(node => node.tag === 'button');
  page.input.rect = rect(10, 120); key.dispatch('click', { isTrusted: true, preventDefault() {}, ...point }); await settle();
  const early = root.children.find(node => node.tag === 'iframe'); early.dispatch('load'); page.frames(12);
  assert.equal(early.isConnected, false, 'moved before the key saw the click');
  // Opened from the keyboard there is no cursor to protect.
  const typed = await openContentMenu({ prepare: start, click: { detail: 0, clientX: 236, clientY: 250 }, placed: false });
  typed.page.input.rect = rect(10, 120); typed.frame.dispatch('load'); typed.page.frames(12);
  assert.equal(typed.frame.isConnected, true);
});
test('a host that a transformed ancestor displaces moves to the top layer, which closes an open menu', async () => {
  const { page, host, frame } = await openContentMenu();
  let shown = 0; host.showPopover = () => { shown++; host.rect = null; };
  page.fire('scroll'); page.frames(2); assert.equal(shown, 0); assert.equal(frame.isConnected, true);
  host.rect = { left: 40, top: 30, width: 0, height: 0 }; page.fire('scroll'); page.frames(2);
  assert.equal(shown, 1); assert.equal(host.popover, 'manual'); assert.equal(frame.isConnected, false);
  assert.deepEqual(JSON.parse(JSON.stringify(page.requests.at(-1))), { type: 'closeInlineMenu', token: 'menu-token' });
});
test('the content script tells the background where the cursor was when it placed the menu', async () => {
  const opening = { click: { detail: 1, clientX: 236, clientY: 50, pointerType: 'mouse' } };
  const told = page => page.told;
  const move = (page, clientX, clientY, target = page.input) => page.fire('pointermove', { isTrusted: true, clientX, clientY, target, pointerType: 'mouse' });
  const resting = await openContentMenu(opening); assert.deepEqual(told(resting.page), ['outside'], 'resting on the key');
  const pen = await openContentMenu({ click: { ...opening.click, pointerType: 'pen' } }); assert.deepEqual(told(pen.page), ['outside'], 'a pen on the key');
  const heading = await openContentMenu({ ...opening, placed: false });
  // The card starts at 10, 76.
  move(heading.page, 100, 200); heading.frame.dispatch('load'); heading.page.frames(8);
  assert.deepEqual(told(heading.page), ['travel'], 'already where the card appears');
  move(heading.page, 100, 200, heading.host); move(heading.page, 100, 80); assert.deepEqual(told(heading.page), ['travel']);
  move(heading.page, 500, 200); move(heading.page, 510, 200); assert.deepEqual(told(heading.page), ['travel', 'outside'], 'then seen outside it');
  const tapped = await openContentMenu({ click: { ...opening.click, pointerType: 'touch' } }); assert.deepEqual(told(tapped.page), ['travel'], 'a tap says nothing of the mouse');
  const keyed = await openContentMenu({ click: { detail: 0 } }); assert.deepEqual(told(keyed.page), ['travel'], 'opened from the keyboard');
  const framed = await openContentMenu({ ...opening, prepare: page => { page.context.top = {}; page.context.window = page.context; } });
  move(framed.page, 500, 200); assert.deepEqual(told(framed.page), ['travel'], 'the parent page can move this frame');
});
test('the host undoes the page\'s CSS zoom, and closes an open menu when that changes', async () => {
  let page = 0.9, own = 1; const factor = host => Number(/zoom:([\d.]+)!important$/.exec(host.style.cssText)?.[1] ?? 1);
  const m = await openContentMenu({ prepare: p => Object.defineProperty(p.Node.prototype, 'currentCSSZoom', { get() { own = factor(this); return page * own; } }) });
  assert.ok(Math.abs(factor(m.host) * page - 1) < 0.001); assert.equal(m.frame.isConnected, true);
  m.page.fire('scroll'); m.page.frames(2); assert.equal(m.frame.isConnected, true, 'settled');
  page = 1; m.page.fire('scroll'); m.page.frames(2);
  assert.equal(m.frame.isConnected, false); assert.equal(factor(m.host), 1);
});
test('a menu carried over 24 px while the cursor is out of sight waits for the cursor to be seen outside it', async () => {
  const carried = async (events, dy, click = { detail: 1, clientX: 236, clientY: 50, pointerType: 'mouse' }, prepare, pointerType = 'mouse') => {
    const m = await openContentMenu({ click, placed: false, prepare });
    for (const [type, clientX, clientY, target = {}] of events) m.page.fire(type, { isTrusted: true, clientX, clientY, target: target === 'host' ? m.host : target, pointerType });
    m.page.input.rect = { left: 10, top: 30 + dy, width: 240, height: 40, right: 250, bottom: 70 + dy };
    m.frame.dispatch('load'); m.page.frames(12); return m;
  };
  // Entering an element fires pointerover and pointermove; entering a frame, only pointerover.
  const over = ['pointerover', 500, 300], seen = [over, ['pointermove', 500, 300]];
  const lost = await carried([over], 100); assert.deepEqual(lost.page.told, ['cross']);
  lost.page.fire('pointermove', { isTrusted: true, clientX: 100, clientY: 200, target: lost.host, pointerType: 'mouse' }); assert.deepEqual(lost.page.told, ['cross']);
  lost.page.fire('pointermove', { isTrusted: true, clientX: 500, clientY: 300, target: {}, pointerType: 'mouse' }); assert.deepEqual(lost.page.told, ['cross', 'outside']);
  assert.deepEqual((await carried([...seen, over], 100)).page.told, ['cross'], 'seen, then lost');
  assert.deepEqual((await carried([over], 8)).page.told, ['travel'], 'hardly carried');
  assert.deepEqual((await carried(seen, 100)).page.told, ['outside']);
  const pen = await carried([over], 100, { detail: 1, clientX: 236, clientY: 50, pointerType: 'pen' }, undefined, 'pen'); assert.deepEqual(pen.page.told, ['cross'], 'a pen');
  pen.page.fire('pointermove', { isTrusted: true, clientX: 500, clientY: 300, target: {}, pointerType: 'pen' }); assert.deepEqual(pen.page.told, ['cross', 'outside']);
  assert.deepEqual((await carried([], 100)).page.told, ['outside'], 'resting on the key');
  assert.deepEqual((await carried([['pointerover', 236, 50, 'host']], 100)).page.told, ['outside'], 'over the key itself');
  assert.deepEqual((await carried([], 100, { detail: 0 })).page.told, ['cross'], 'from the keyboard the cursor was never seen');
  assert.deepEqual((await carried([], 100, undefined, page => { page.document.hasFocus = () => false; })).page.told, ['cross'], 'in another window');
  const framed = await carried([over], 100, undefined, page => { page.context.top = {}; page.context.window = page.context; });
  framed.page.fire('pointermove', { isTrusted: true, clientX: 500, clientY: 300, target: {}, pointerType: 'mouse' });
  assert.deepEqual(framed.page.told, ['cross', 'travel']);
});
test('a frame drawn anywhere but on its intended card closes at once', async () => {
  for (const [dx, dy, connected] of [[0, 0, true], [0.5, -0.5, true], [160, -90, false], [0, 2, false]]) {
    const { frame } = await openContentMenu({ prepare: page => {
      const own = page.Node.prototype.getBoundingClientRect;
      page.Node.prototype.getBoundingClientRect = function () { const r = own.call(this); return this.tag === 'iframe' ? { ...r, left: r.left + dx, right: r.right + dx, top: r.top + dy, bottom: r.bottom + dy } : r; };
    } });
    assert.equal(frame.isConnected, connected, `${dx}, ${dy}`);
  }
});
test('a field that carries the menu more than 24 px onto a cursor moved during the wait gets no menu', async () => {
  const rect = (top, left = 10) => ({ left, top, width: 240, height: 40, right: left + 240, bottom: top + 40 });
  const move = (page, clientX, clientY, isTrusted = true) => page.fire('pointermove', { isTrusted, clientX, clientY });
  // The card starts at 10, 76.
  const right = 10 + MENU.width, bottom = 76 + MENU.height;
  for (const [label, to, pointer, connected] of [
    ['moved 40 px', rect(70), [100, bottom + 20], false], ['moved 100 px', rect(130), [100, bottom + 60], false], ['moved sideways', rect(30, 60), [right + 30, 200], false],
    ['moved 8 px', rect(38), [100, 200], true], ['still', rect(30), [100, 200], true], ['moved 100 px, cursor elsewhere', rect(130), [500, 300], true], ['moved 100 px, cursor at rest', rect(130), null, true]
  ]) {
    const { page, frame } = await openContentMenu({ click: { detail: 1, clientX: 236, clientY: 50 }, placed: false });
    if (pointer) move(page, ...pointer);
    move(page, 5, 5, false);
    page.input.rect = to; frame.dispatch('load'); page.frames(12);
    assert.equal(frame.isConnected, connected, label);
    if (connected) assert.notEqual(frame.style.top, '-10000px', label);
  }
  // A small move that turns the card from below the field to above it carries it just as far.
  const turned = await openContentMenu({ click: { detail: 1, clientX: 236, clientY: 300 }, placed: false, prepare: page => { page.input.rect = rect(280); page.context.innerHeight = 326 + MENU.height + MENU.margin; } });
  move(turned.page, 100, 200); turned.page.input.rect = rect(288); turned.frame.dispatch('load'); turned.page.frames(12);
  assert.equal(turned.frame.isConnected, false);
  // The background's answer is part of the wait.
  const page = contentPage(); let answer; page.context.chrome.runtime.sendMessage = () => new Promise(resolve => { answer = resolve; });
  vm.runInNewContext(await contentSource(), page.context); page.frames();
  const root = page.html.children[0].root;
  move(page, 100, 200);
  root.children.find(node => node.tag === 'button').dispatch('click', { isTrusted: true, detail: 1, clientX: 236, clientY: 50, preventDefault() {} });
  move(page, 100, bottom + 60); answer({ token: 'menu-token' }); await settle();
  const frame = root.children.find(node => node.tag === 'iframe');
  page.input.rect = rect(130); frame.dispatch('load'); page.context.chrome.runtime.sendMessage = async () => ({}); page.frames(12);
  assert.equal(frame.isConnected, false);
});
test('a frame gets key buttons from the size that still holds the menu', async () => {
  for (const [dw, dh, display] of [[0, 0, 'grid'], [-1, 0, 'none'], [0, -1, 'none']]) {
    const page = contentPage(); page.context.innerWidth = MENU.minWidth + 2 * MENU.margin + dw; page.context.innerHeight = MENU.minHeight + 2 * MENU.margin + dh;
    vm.runInNewContext(await contentSource(), page.context); page.frames();
    assert.equal(page.html.children[0].root.children.find(node => node.tag === 'button').style.display, display, `${dw}, ${dh}`);
  }
});
test('in a short viewport the card may cover the click on a field that stayed put, and a wrapper cannot cause it', async () => {
  const short = height => page => { page.context.innerHeight = height; page.input.rect = { left: 10, top: 100, width: 240, height: 40, right: 250, bottom: 140 }; };
  const click = { detail: 1, clientX: 236, clientY: 120 };
  const still = await openContentMenu({ prepare: short(MENU.height + 66), click });
  assert.deepEqual([still.frame.isConnected, still.frame.style.top], [true, '58px']);
  const shifted = await openContentMenu({ prepare: short(MENU.height + 66), click, placed: false });
  shifted.page.input.rect = { ...shifted.page.input.rect, top: 97, bottom: 137 }; shifted.frame.dispatch('load'); shifted.page.frames(12);
  assert.equal(shifted.frame.isConnected, false);
  // Exactly enough room below the input, none below a wrapper drawn around it.
  const wrapped = await openContentMenu({ click, prepare: page => {
    short(146 + MENU.height + MENU.margin)(page); page.context.HTMLFormElement = class {};
    const wrapper = new page.Node('div'); wrapper.rect = { left: 0, top: 90, width: 270, height: 70, right: 270, bottom: 160 }; wrapper.querySelectorAll = () => [page.input];
    page.input.parentElement = wrapper;
    page.styles.set(page.input, { boxShadow: 'none', backgroundColor: 'rgba(0, 0, 0, 0)' }); page.styles.set(wrapper, { boxShadow: 'none', backgroundColor: 'rgb(1, 2, 3)' });
  } });
  assert.deepEqual([wrapped.frame.isConnected, wrapped.frame.style.top], [true, '146px']);
});
test('a right-clicked field moved before its menu shows cannot bring the menu under that click', async () => {
  for (const [label, top, connected] of [['still', 230, true], ['moved', 120, false]]) {
    const page = contentPage(); page.input.rect = { left: 10, top: 230, width: 240, height: 40, right: 250, bottom: 270 };
    vm.runInNewContext(await contentSource(), page.context); page.frames();
    page.context.HTMLInputElement.prototype.matches = () => false;
    page.fire('contextmenu', { isTrusted: true, clientX: 200, clientY: 250, composedPath: () => [page.input] });
    page.input.rect = { ...page.input.rect, top, bottom: top + 40 };
    page.runtime({ type: 'contextFill', kind: 'username' }); await settle();
    const frame = page.html.children[0].root.children.find(node => node.tag === 'iframe'); frame.dispatch('load'); page.frames(12);
    assert.equal(frame.isConnected, connected, label);
  }
});
test('only the keyboard moves focus into the menu', async () => {
  const pressed = await openContentMenu({ placed: false });
  const mousedown = { prevented: 0, preventDefault() { this.prevented++; } };
  pressed.button.dispatch('mousedown', mousedown); assert.equal(mousedown.prevented, 1, 'pressing the key does not blur the field');
  pressed.frame.dispatch('load');
  const arrow = (extra = {}) => { const event = { isTrusted: true, key: 'ArrowDown', composedPath: () => [pressed.page.input], taken: 0, preventDefault() { this.taken++; }, stopImmediatePropagation() { this.taken++; }, ...extra }; pressed.page.fire('keydown', event); return event.taken; };
  assert.equal(arrow(), 0, 'not before the menu is shown');
  pressed.page.frames(8); assert.equal(pressed.page.document.activeElement, pressed.page.input);
  assert.deepEqual([arrow({ isTrusted: false }), arrow({ isComposing: true }), arrow({ composedPath: () => [pressed.page.document.body] })], [0, 0, 0]);
  assert.equal(pressed.page.document.activeElement, pressed.page.input);
  // The arrow reopens the menu as Alt+Down does: a page that moves the field on blur must not close a placed one.
  assert.equal(arrow(), 2); await settle(); assert.equal(pressed.frame.isConnected, false);
  const again = pressed.host.root.children.filter(node => node.tag === 'iframe').at(-1);
  assert.notEqual(again, pressed.frame); assert.ok(parked(again)); again.dispatch('load');
  assert.equal(pressed.page.document.activeElement, again);
  at(pressed.page, 38); pressed.page.frames(3); assert.ok(parked(again), 'waits while the field moves');
  pressed.page.frames(8); assert.deepEqual([again.isConnected, again.style.top], [true, '84px']);
  // A close that the user did not ask for gives the field its focus back.
  at(pressed.page, 60); pressed.page.frames();
  assert.equal(again.isConnected, false); assert.equal(pressed.page.document.activeElement, pressed.page.input);
  const { page, host, button } = await openContentMenu({ placed: false });
  const frames = () => host.root.children.filter(node => node.tag === 'iframe').at(-1);
  page.fire('keydown', { isTrusted: true, key: 'Escape', composedPath: () => [], preventDefault() {}, stopImmediatePropagation() {} });
  for (const open of [
    () => button.dispatch('click', { isTrusted: true, detail: 0, preventDefault() {} }),
    () => page.fire('keydown', { type: 'keydown', isTrusted: true, key: 'ArrowDown', altKey: true, composedPath: () => [page.input], preventDefault() {} })
  ]) {
    open(); await settle();
    const frame = frames(); frame.dispatch('load');
    assert.equal(page.document.activeElement, frame);
    page.runtime({ type: 'closeInlineMenu', token: 'menu-token', refocus: true });
  }
});
test('the wait for the field overlaps the answer and the load, and starts again when the keyboard takes focus', async () => {
  const open = async (type, framesBeforeAnswer) => {
    const page = contentPage(); let answer; page.context.chrome.runtime.sendMessage = () => new Promise(resolve => { answer = resolve; });
    vm.runInNewContext(await contentSource(), page.context); page.frames();
    const root = page.html.children[0].root;
    root.children.find(node => node.tag === 'button').dispatch('click', { isTrusted: true, detail: type === 'mouse' ? 1 : 0, clientX: 236, clientY: 50, preventDefault() {} });
    page.frames(framesBeforeAnswer); answer({ token: 'menu-token' }); await settle();
    return { page, frame: root.children.find(node => node.tag === 'iframe') };
  };
  const slow = await open('mouse', 5);
  assert.equal(slow.frame.style.top, '76px', 'still since the click: placed with the answer, before the load');
  const quick = await open('mouse', 1);
  assert.ok(parked(quick.frame)); quick.page.frames(3); assert.equal(quick.frame.style.top, '76px');
  const typed = await open('keyboard', 5);
  typed.page.frames(20); assert.ok(parked(typed.frame), 'waits for the load');
  typed.frame.dispatch('load'); typed.page.frames(2); assert.ok(parked(typed.frame));
  typed.page.frames(3); assert.equal(typed.frame.style.top, '76px');
});
test('a field that never rests gets its menu at the time limit, and its next move closes it', async () => {
  const { page, frame } = await openContentMenu({ placed: false });
  frame.dispatch('load');
  let waited = 0;
  for (; parked(frame) && waited < 100; ++waited) { at(page, 30 + (waited % 2) * 5); page.frames(); }
  assert.ok(waited * 16 >= 600 && waited * 16 < 700, `${waited} frames`);
  at(page, 60); page.frames();
  assert.equal(frame.isConnected, false);
  assert.deepEqual(JSON.parse(JSON.stringify(page.requests.at(-1))), { type: 'closeInlineMenu', token: 'menu-token' });
});
test('a menu still waiting for its field closes like an open one, and cannot be brought on screen', async () => {
  for (const [label, act] of [
    ['frame moved', ({ frame }) => { frame.style.top = '40px'; }],
    ['host restyled', ({ host }) => { host.style.cssText += 'opacity:0'; }],
    ['field hidden', ({ page }) => { page.input.rect = { left: 0, right: 0, top: 0, bottom: 0, width: 0, height: 0 }; }],
    ['outside click', ({ page }) => page.fire('pointerdown', { isTrusted: true, composedPath: () => [page.document.body] })],
    ['Escape', ({ page }) => page.fire('keydown', { isTrusted: true, key: 'Escape', composedPath: () => [], preventDefault() {}, stopImmediatePropagation() {} })],
    ['Tab', ({ page }) => page.fire('keydown', { isTrusted: true, key: 'Tab', composedPath: () => [page.input] })],
    ['second click on the key', ({ button }) => button.dispatch('click', { isTrusted: true, preventDefault() {} })]
  ]) {
    const waiting = await openContentMenu({ placed: false });
    waiting.frame.dispatch('load'); waiting.page.frames(2); assert.ok(parked(waiting.frame), label);
    act(waiting); waiting.page.frames(20); await settle();
    assert.equal(waiting.frame.isConnected, false, label);
    assert.deepEqual(JSON.parse(JSON.stringify(waiting.page.requests)), [{ type: 'openInlineMenu' }, { type: 'closeInlineMenu', token: 'menu-token' }], label);
  }
  // A page shifted before the click would show the waiting frame where the page chose.
  const shifted = await openContentMenu({ placed: false, prepare: page => {
    const own = page.Node.prototype.getBoundingClientRect;
    page.Node.prototype.getBoundingClientRect = function () { const r = own.call(this); return this.tag === 'iframe' ? { ...r, top: r.top + 10100, bottom: r.bottom + 10100 } : r; };
  } });
  assert.equal(shifted.frame.isConnected, false);
});
test('outside pointerdown and Escape close the menu; Alt+Down opens it from the field', async () => {
  const { page, host, frame } = await openContentMenu();
  assert.equal(page.context.__keeforgeTouched, undefined);
  page.fire('keydown', { isTrusted: false, composedPath: () => [host] }); page.fire('focusin', { isTrusted: true, composedPath: () => [host] }); assert.equal(page.context.__keeforgeTouched, undefined);
  page.fire('pointerdown', { isTrusted: true, composedPath: () => [host] }); assert.equal(frame.isConnected, true);
  assert.equal(typeof page.context.__keeforgeTouched, 'number');
  page.fire('pointerdown', { isTrusted: true, composedPath: () => [page.document.body] }); assert.equal(frame.isConnected, false);
  page.fire('keydown', { isTrusted: true, key: 'ArrowDown', altKey: true, composedPath: () => [page.input], preventDefault() {} }); await settle();
  const second = host.root.children.filter(node => node.tag === 'iframe').at(-1);
  assert.notEqual(second, frame); assert.equal(second.isConnected, true);
  page.document.activeElement = null;
  let taken = 0;
  page.fire('keydown', { isTrusted: true, key: 'Escape', composedPath: () => [], preventDefault() { taken++; }, stopImmediatePropagation() { taken++; } });
  assert.equal(taken, 2, 'Escape does not also reach the page');
  assert.equal(second.isConnected, false); assert.equal(page.document.activeElement, page.input);
});

// A minimal DOM for running src/inline.js in a vm context.
class MenuNode {
  constructor(tag = 'div') { this.tag = tag; this.children = []; this.listeners = {}; this.dataset = {}; this.attributes = {}; this.style = {}; this.className = ''; this.hidden = false; }
  append(...nodes) { for (const node of nodes) node.parent = this; this.children.push(...nodes); }
  replaceChildren() { this.children = []; }
  remove() { if (this.parent) this.parent.children = this.parent.children.filter(node => node !== this); }
  addEventListener(type, fn) { this.listeners[type] = fn; }
  setAttribute(name, value) { this.attributes[name] = value; }
  focus() {}
  all() { return this.children.flatMap(node => [node, ...node.all()]); }
  querySelectorAll(selector) { return this.all().filter(node => node.className.split(' ').includes(selector.slice(1))); }
}
async function menuPage({ supported = true, top = false, focused = false, stateReply, pointer } = {}) {
  const source = (await readFile(new URL('../src/inline.js', import.meta.url), 'utf8')).replace(/^import .*;\n/gm, '');
  const rows = await import('../src/rows.js'), { groupsFor } = await import('../src/popup-state.js');
  const nodes = Object.fromEntries(['#status', '#content', '#site', '#viewport', '#state', '#state-icon', '#secure', '#footer'].map(id => [id, new MenuNode()]));
  const content = nodes['#content'];
  const state = { callback: null, now: 0, requests: [], posted: [], listeners: {}, windowListeners: {} };
  class Entry {}
  if (supported) Entry.prototype.isVisible = false;
  const window = { addEventListener(type, fn) { state.windowListeners[type] = fn; } }; window.top = top ? window : {};
  const document = { visibilityState: 'visible', hasFocus: () => focused, querySelector: selector => nodes[selector], createElement: tag => new MenuNode(tag), addEventListener: (type, fn) => { state.listeners[type] = fn; } };
  // rows.js runs in this module's realm; give it the same fake document and messages.
  const prevDocument = globalThis.document, prevChrome = globalThis.chrome;
  globalThis.document = document; globalThis.chrome = { i18n: { getMessage: key => key } };
  const restore = () => { globalThis.document = prevDocument; globalThis.chrome = prevChrome; };
  const context = {
    message: key => key, reason: key => key, localizePage() {}, loginRow: rows.loginRow, renderGroups: rows.renderGroups, groupsFor,
    location: { hash: '#token' }, window, parent: { postMessage: (...args) => state.posted.push(args) }, URL, crypto,
    document, performance: { now: () => state.now }, IntersectionObserverEntry: Entry,
    IntersectionObserver: class { constructor(fn, options) { if (options) state.callback = fn; } observe() {} disconnect() {} }, setInterval() {},
    chrome: { runtime: { sendMessage: async request => { state.requests.push(request); if (request.action === 'pointer') return { ok: true, pointer }; return request.action === 'state' ? stateReply ?? { ok: true, origin: 'https://example.com', entries: [{ entry: 'e', db: 'd', title: 'title', username: 'user', exact: true, hasTotp: false }], locked: 0 } : { ok: true }; } } }
  };
  vm.runInNewContext(source, context);
  const visible = (fields = {}) => state.callback([{ isIntersecting: true, boundingClientRect: { width: 300, height: 160 }, intersectionRect: { width: 300, height: 160 }, isVisible: true, ...fields }]);
  const fills = () => state.requests.filter(r => r.action === 'fill').length;
  const login = () => content.querySelectorAll('.kf-login')[0];
  return { state, content, visible, fills, login, context, restore };
}
// As from Enter, Space or a screen reader: no pointer behind it.
const KEYED = { isTrusted: true, pointerType: '' };
test('inline page gates trusted actions on the delay, complete intersection and visibility-v2 signal', async t => {
  const m = await menuPage(); t.after(m.restore);
  assert.equal(m.state.requests.length, 0);
  m.visible(); await settle();
  await m.login().listeners.click(KEYED); assert.equal(m.fills(), 0);
  m.state.now = 400;
  await m.login().listeners.click({ isTrusted: false }); assert.equal(m.fills(), 0);
  m.state.now = 1000;
  // Continuously visible since 0, settled and trusted: only the isVisible signal can refuse this click.
  m.visible({ isVisible: false });
  await m.login().listeners.click(KEYED); assert.equal(m.fills(), 0);
  m.visible({ intersectionRect: { width: 300, height: 157 } });
  await m.login().listeners.click(KEYED); assert.equal(m.fills(), 0);
  m.visible(); await settle();
  // Becoming visible again restarts the continuous-visibility window.
  m.state.now = 1200; await m.login().listeners.click(KEYED); assert.equal(m.fills(), 0);
  m.state.now = 1400; await m.login().listeners.click(KEYED); assert.equal(m.fills(), 1);
  // Escape closes through the background; nothing is ever posted to the embedding page.
  m.state.listeners.keydown({ isTrusted: true, key: 'Escape' });
  assert.deepEqual(JSON.parse(JSON.stringify(m.state.requests.at(-1))), { type: 'inlineMenu', token: 'token', action: 'close', refocus: true });
  assert.deepEqual(m.state.posted, []);
  const top = await menuPage({ top: true }); t.after(top.restore);
  assert.equal(top.state.requests.length, 0);
});
test('a menu with keyboard focus selects no login until an arrow key picks one', async t => {
  const m = await menuPage({ focused: true }); t.after(m.restore);
  const taken = [], own = MenuNode.prototype.focus; MenuNode.prototype.focus = function () { taken.push(this); }; t.after(() => { MenuNode.prototype.focus = own; });
  m.visible(); await settle(); m.state.windowListeners.focus?.(); await settle();
  assert.deepEqual(taken, []);
  m.state.listeners.keydown({ isTrusted: true, key: 'ArrowDown', preventDefault() {} });
  assert.deepEqual(taken, [m.login()]);
});
test('inline page shows Unlock when the app answers locked, as it does with no database unlocked', async t => {
  const m = await menuPage({ stateReply: { ok: false, error: 'locked', origin: 'https://example.com' } }); t.after(m.restore);
  m.visible(); await settle();
  assert.equal(m.context.document.querySelector('#status').textContent, 'locked');
  assert.match(m.context.document.querySelector('#state-icon').className, /glyph-lock/);
  const unlock = m.content.querySelectorAll('.kf-primary')[0];
  assert.equal(unlock.textContent, 'unlock');
  m.state.now = 1000;
  await unlock.listeners.click(KEYED);
  assert.equal(m.state.requests.filter(r => r.action === 'unlock').length, 1);
});
test('inline page treats a sub-pixel clip as fully visible but not a real one', async t => {
  const subpixel = await menuPage(); t.after(subpixel.restore);
  subpixel.visible({ intersectionRect: { width: 300, height: 159.5 } }); await settle();
  subpixel.state.now = 1000;
  await subpixel.login().listeners.click(KEYED);
  assert.equal(subpixel.fills(), 1, 'sub-pixel clip of 0.5px still allows fill');

  const clipped = await menuPage(); t.after(clipped.restore);
  clipped.visible({ intersectionRect: { width: 300, height: 150 } }); await settle();
  assert.equal(clipped.login(), undefined, 'real clip never loads rows');
  assert.equal(clipped.state.requests.length, 0);

  // Also verify clipping after rows have already loaded refuses clicks.
  clipped.visible(); await settle();
  clipped.state.now = 1000;
  clipped.visible({ intersectionRect: { width: 300, height: 150 } });
  await clipped.login().listeners.click(KEYED);
  assert.equal(clipped.fills(), 0, 'real clip after load refuses fill');
});
test('one trusted click on a row fills in both browsers, after the same visibility and delay rules', async t => {
  for (const supported of [true, false]) {
    const m = await menuPage({ supported }); t.after(m.restore);
    m.visible(); await settle(); m.state.now = 1000;
    await m.login().listeners.click({ isTrusted: false }); assert.equal(m.fills(), 0, `untrusted, v2 ${supported}`);
    await m.login().listeners.click(KEYED); assert.equal(m.fills(), 1, `v2 ${supported}`);
    assert.deepEqual(m.state.posted, []);
  }
  const early = await menuPage({ supported: false }); t.after(early.restore);
  early.visible(); await settle(); early.state.now = 100;
  await early.login().listeners.click(KEYED); assert.equal(early.fills(), 0);
});
test('a mouse or pen clicks once the content script vouches for it, or after 8 px in the menu', async t => {
  for (const pointerType of ['mouse', 'pen']) {
    const m = await menuPage({ pointer: 'travel' }); t.after(m.restore);
    const move = (clientX, clientY, isTrusted = true) => m.state.listeners.pointermove({ isTrusted, clientX, clientY, pointerType });
    const click = async (type = pointerType) => { m.login().listeners.click({ isTrusted: true, detail: 1, pointerType: type }); await settle(); };
    move(10, 10); m.visible(); await settle(); m.state.now = 1000;
    await click(); assert.equal(m.fills(), 0, 'no move seen');
    m.state.listeners.pointerdown({ isTrusted: true, clientX: 100, clientY: 90, pointerType }); move(100, 90);
    await click(); assert.equal(m.fills(), 0, 'a still cursor');
    move(107, 90); await click(); move(100, 83); await click(); move(300, 90, false); await click(); assert.equal(m.fills(), 0, 'less than 8 px');
    await click(undefined); assert.equal(m.fills(), 0);
    move(108, 90); await click(); assert.equal(m.fills(), 1);
    // Hidden and shown again: the pointer may be anywhere, so it starts over.
    m.visible({ isVisible: false }); m.visible(); await settle(); m.state.now = 2000;
    await click(); move(100, 90); await click(); assert.equal(m.fills(), 1);
    await m.login().listeners.click(KEYED); assert.equal(m.fills(), 2, 'keyboard and assistive technology need no pointer');
    for (const [pointer, expected] of [['outside', 1], ['cross', 0], [undefined, 0]]) {
      const other = await menuPage({ pointer }); t.after(other.restore);
      other.visible(); await settle(); other.state.now = 1000;
      other.state.listeners.pointermove({ isTrusted: true, clientX: 100, clientY: 90, pointerType });
      if (pointer !== 'outside') other.state.listeners.pointermove({ isTrusted: true, clientX: 150, clientY: 90, pointerType });
      other.login().listeners.click({ isTrusted: true, detail: 1, pointerType }); await settle();
      assert.equal(other.fills(), expected, `vouched: ${pointer}`);
    }
  }
});
test('a touch contact counts if it began in the settled menu', async t => {
  const m = await menuPage(); t.after(m.restore);
  const press = () => m.state.listeners.pointerdown({ isTrusted: true, clientX: 100, clientY: 90, pointerType: 'touch' });
  const click = async () => { m.login().listeners.click({ isTrusted: true, detail: 1, pointerType: 'touch' }); await settle(); };
  m.visible(); await settle(); m.state.now = 100; press(); m.state.now = 1000;
  await click(); assert.equal(m.fills(), 0, 'pressed before the menu had settled');
  press(); m.visible({ isVisible: false }); m.visible(); m.state.now = 2000;
  await click(); assert.equal(m.fills(), 0, 'covered meanwhile');
  press(); await click(); assert.equal(m.fills(), 1);
  await click(); assert.equal(m.fills(), 1, 'one contact, one click');
});
// Right-click fills: the browser's menu click is the only way to get a forced kind accepted.
function forcedSetup(kind, usable = true) {
  const s = setup(kind);
  s.api.contextMenus = { onClicked: new Event(), removed: 0, created: [], async removeAll() { this.removed++; this.created = []; }, create(properties, done) { this.created.push(properties); done(); } };
  s.api.runtime.getManifest = () => ({ content_scripts: [{ matches: ['https://*/*', 'http://localhost/*'] }] });
  s.api.i18n = { getMessage: key => key };
  const execute = s.api.scripting.executeScript;
  s.api.scripting.executeScript = async options => { const results = await execute(options); if (options.func === prepareInlineDocument) { assert.deepEqual(options.args, [kind]); results[0].result.usable = usable; } return results; };
  s.click = (menuItemId = { username: 'fill-username', password: 'fill-password', code: 'fill-code' }[kind], frameId = 3, frameUrl = 'https://frame.example/path') => s.b.contextClicked({ menuItemId, frameId, frameUrl }, { id: 7 });
  s.openForced = (forced = kind) => s.b.openMenu(s.sender, forced);
  return s;
}
test('a forced kind needs a browser menu click for that tab, frame, origin and kind, used once within ten seconds', async () => {
  let s = forcedSetup('password');
  await assert.rejects(s.openForced(), { code: 'target-required' });
  await s.click();
  assert.deepEqual(s.closed.at(-1), [7, { type: 'contextFill', kind: 'password' }, { frameId: 3 }]);
  assert.ok((await s.openForced()).token);
  await assert.rejects(s.openForced(), { code: 'target-required' });
  for (const [label, act] of [['wrong frame', s => s.click(undefined, 4)], ['wrong kind', s => s.click('fill-username')], ['other origin', s => s.click(undefined, 3, 'https://evil.example/')], ['expired', async s => { await s.click(); s.b.grants.get(7).expires = Date.now() - 1; }]]) {
    s = forcedSetup('password'); await act(s);
    await assert.rejects(s.openForced(), { code: 'target-required' }, label);
    assert.deepEqual(s.requests, []);
  }
  s = forcedSetup('password'); await s.b.contextClicked({ menuItemId: 'keeforge', frameId: 3 }, { id: 7 });
  assert.equal(s.b.grants.size, 0); assert.deepEqual(s.closed, []);
  s = forcedSetup('password'); await s.click();
  await assert.rejects(s.b.openMenu(s.sender, 'everything'), { code: 'bad-origin' });
});
test('a forced password session injects the password alone into the right-clicked field', async () => {
  const s = forcedSetup('password'); await s.click();
  const { token } = await s.openForced();
  assert.deepEqual(await s.call(token, 'fill', { entry: 'without-code', db: 'db' }), { ok: true });
  assert.deepEqual([s.fills[0].target.forced, s.fills[0].target.kind, s.fills[0].codeOnly], [true, 'password', false]);
  const { injectCredential } = await import('../src/fill.js');
  let args;
  await injectCredential({ scripting: { executeScript: async options => { args = options.args; return [{ frameId: 3, result: { password: true } }]; } } }, s.fills[0].target, { username: 'demo', password: 'secret' });
  assert.deepEqual([args[1], args[4], args[5]], [{ password: 'secret' }, 'forced', 'password']);
});
test('a forced code session lists only logins with a code and asks for the code alone', async () => {
  const s = forcedSetup('code'); await s.click();
  const { token } = await s.openForced();
  const state = await s.call(token, 'state');
  assert.deepEqual(state.entries.map(entry => entry.entry), ['with-code']);
  await s.call(token, 'fill', { entry: 'with-code', db: 'db' });
  assert.equal(s.requests.at(-1).fields.totp, true); assert.equal(s.fills[0].codeOnly, true);
});
test('a right-clicked field that cannot be filled gets a menu that explains it and does nothing else', async () => {
  const s = forcedSetup('username', false); await s.click();
  const { token } = await s.openForced();
  assert.deepEqual(await s.call(token, 'state'), { ok: false, error: 'field-unusable', origin: 'https://frame.example' });
  for (const action of ['fill', 'reveal', 'unlock', 'launchApp', 'pair']) await assert.rejects(s.call(token, action, { entry: 'without-code', db: 'db' }), { code: 'field-unusable' }, action);
  assert.deepEqual(s.requests, []); assert.deepEqual(s.fills, []);
});
test('the KeeForge context menu has three fill items on editable fields of the content-script sites', async () => {
  const s = forcedSetup('password');
  s.b.listen();
  await s.b.createContextMenus(); await s.b.createContextMenus();
  assert.equal(s.api.contextMenus.removed, 2);
  assert.deepEqual(s.api.contextMenus.created.map(item => [item.id, item.parentId, item.title]), [['keeforge', undefined, 'extensionName'], ['fill-username', 'keeforge', 'contextFillUsername'], ['fill-password', 'keeforge', 'contextFillPassword'], ['fill-code', 'keeforge', 'fillCode']]);
  for (const item of s.api.contextMenus.created) assert.deepEqual([item.contexts, item.documentUrlPatterns], [['editable'], ['https://*/*', 'http://localhost/*']]);
  assert.equal(s.api.contextMenus.onClicked.listeners.size, 1);
});
test('a right-click records the field; only the extension\'s own trusted menu message opens a forced menu', async () => {
  const page = contentPage();
  vm.runInNewContext(await contentSource(), page.context); page.frames();
  page.context.HTMLInputElement.prototype.matches = () => false;
  page.runtime({ type: 'contextFill', kind: 'password' }); await settle();
  assert.deepEqual(page.requests, []);
  page.fire('contextmenu', { isTrusted: false, clientX: 20, clientY: 40, composedPath: () => [page.input] });
  page.runtime({ type: 'contextFill', kind: 'username' }); await settle();
  assert.deepEqual(page.requests, []);
  page.fire('contextmenu', { isTrusted: true, clientX: 20, clientY: 40, composedPath: () => [page.input] });
  page.runtime({ type: 'contextFill', kind: 'username' }, { id: 'other' }); page.runtime({ type: 'contextFill', kind: 'everything' }); await settle();
  assert.deepEqual(page.requests, []);
  page.runtime({ type: 'contextFill', kind: 'username' }); await settle();
  assert.deepEqual(JSON.parse(JSON.stringify(page.requests)), [{ type: 'openInlineMenu', forced: 'username' }]);
  assert.equal(page.context.__keeforgeInlineField, page.input);
  page.fire('pagehide'); page.requests.length = 0;
  page.runtime({ type: 'contextFill', kind: 'username' }); await settle();
  assert.deepEqual(page.requests, []);
});
test('a new-password menu asks the app for a password only when it supports generating, fills it and closes', async () => {
  const s = setup('new'), generated = [];
  s.b.injectGenerated = async (target, password) => generated.push({ kind: target.kind, inline: target.inline, document: target.documentId, password });
  const request = s.connection.request;
  s.connection.request = async (type, fields) => type === 'generate' ? (s.requests.push({ type, fields }), { ok: true, password: 'generated-secret' }) : request(type, fields);
  s.connection.features = [];
  let { token } = await s.open();
  assert.equal((await s.call(token, 'state')).generate, false);
  await assert.rejects(s.call(token, 'generate'), { code: 'unavailable' }, 'an older app would close the connection on the request');
  assert.equal(s.requests.some(r => r.type === 'generate'), false);
  s.connection.features = ['generate', 'save'];
  assert.equal((await s.call(token, 'state')).generate, true);
  assert.deepEqual(await s.call(token, 'generate'), { ok: true });
  assert.deepEqual(s.requests.at(-1), { type: 'generate', fields: { origin: 'https://frame.example' } });
  assert.deepEqual(generated, [{ kind: 'new', inline: true, document: 'doc', password: 'generated-secret' }]);
  assert.equal(s.b.menus.size, 0, 'the menu closes after filling');
  const login = setup('login'); login.connection.features = ['generate'];
  ({ token } = await login.open());
  assert.equal('generate' in (await login.call(token, 'state')), false);
  await assert.rejects(login.call(token, 'generate'), { code: 'unavailable' }, 'only a new-password field gets a generated password');
});
test('a generated password that the page replaced in the meantime is not filled', async () => {
  const s = setup('new'); s.connection.features = ['generate'];
  let filled = 0; s.b.injectGenerated = async () => { filled++; };
  s.connection.request = async () => { s.navigate(); return { ok: true, password: 'generated-secret' }; };
  const { token } = await s.open();
  await assert.rejects(s.call(token, 'generate'));
  assert.equal(filled, 0);
});
test('inline page offers a strong password as one footer row under the logins, and asks only after the usual gates', async t => {
  const origin = 'https://example.com', row = { entry: 'e', db: 'd', title: 'title', username: 'user', exact: true, hasTotp: false };
  const footerOf = m => m.context.document.querySelector('#footer');
  const listed = await menuPage({ stateReply: { ok: true, origin, kind: 'new', generate: true, entries: [row], locked: 0 } }); t.after(listed.restore);
  listed.visible(); await settle();
  const footer = footerOf(listed), suggest = footer.children[0];
  assert.equal(footer.hidden, false); assert.equal(footer.children.length, 1);
  assert.equal(suggest.className, 'kf-suggest'); assert.equal(suggest.children[1].textContent, 'suggestPassword'); assert.equal(suggest.title, 'suggestPasswordHint');
  assert.equal(suggest.children[0].attributes['aria-hidden'], 'true');
  assert.equal(listed.content.querySelectorAll('.kf-login').length, 1, 'existing logins still fill, above the suggestion');
  assert.equal(listed.content.querySelectorAll('.kf-primary').length, 0, 'no large button in the list');
  await suggest.listeners.click(KEYED);
  assert.equal(listed.state.requests.filter(r => r.action === 'generate').length, 0, 'too soon after opening');
  listed.state.now = 1000;
  await suggest.listeners.click({ isTrusted: false });
  await suggest.listeners.click(KEYED);
  assert.equal(listed.state.requests.filter(r => r.action === 'generate').length, 1);
  const empty = await menuPage({ stateReply: { ok: true, origin, kind: 'new', generate: true, entries: [], locked: 0 } }); t.after(empty.restore);
  empty.visible(); await settle();
  assert.equal(empty.context.document.querySelector('#status').textContent, 'noLogins');
  assert.equal(empty.content.children.length, 0, 'the footer is the only action without logins');
  assert.equal(footerOf(empty).hidden, false);
  for (const reply of [{ ok: true, origin, kind: 'new', generate: false, entries: [], locked: 0 }, { ok: true, origin, kind: 'login', generate: true, entries: [row], locked: 0 }, { ok: true, origin, kind: 'new', generate: true, entries: [], locked: 1 }, { ok: false, error: 'locked', origin }]) {
    const m = await menuPage({ stateReply: reply }); t.after(m.restore);
    m.visible(); await settle();
    assert.equal(footerOf(m).hidden, true, JSON.stringify(reply)); assert.equal(footerOf(m).children.length, 0);
  }
});
test('a trusted submit hands the form\'s login to the background, then reports whether the sign-in went through', async () => {
  const page = contentPage();
  const intervals = [];
  page.context.setInterval = fn => intervals.push(fn); page.context.clearInterval = () => intervals.splice(0);
  class Form {} page.context.HTMLFormElement = Form;
  const Input = page.context.HTMLInputElement;
  Object.defineProperty(Input.prototype, 'value', { configurable: true, get() { return this.typed; } });
  class Button extends page.Node {} page.context.HTMLButtonElement = Button;
  let now = 1000; page.context.performance.now = () => now;
  const form = new Form(), user = page.input, pass = new Input('input'), button = new Button('button');
  Object.assign(user, { form, typed: 'demo' }); Object.assign(pass, { type: 'password', autocomplete: 'current-password', form, typed: 'secret', ownerDocument: page.document });
  button.form = form;
  page.document.querySelectorAll = selector => selector === 'input' ? [user, pass] : [];
  vm.runInNewContext(await contentSource(), page.context); page.frames();
  page.requests.length = 0;
  const click = (path = [button, form], isTrusted = true) => page.fire('click', { isTrusted, composedPath: () => path });
  const submit = () => page.fire('submit', { isTrusted: true, composedPath: () => [form] });
  click(); page.fire('submit', { isTrusted: false, composedPath: () => [form] });
  page.fire('submit', { isTrusted: true, composedPath: () => [user] });
  assert.deepEqual(page.requests, [], 'untrusted events and non-form targets are ignored');
  now += 2000;
  // Page script can raise a trusted submit; without the user's own click or Enter just before, it is not a sign-in.
  submit();
  click([button, form], false); submit();
  click([user, form]); submit();
  const other = new Form(), elsewhere = new Button('button'); elsewhere.form = other;
  click([elsewhere, other]); submit();
  click(); now += 1001; submit();
  page.fire('keydown', { isTrusted: true, key: 'a', composedPath: () => [user, form] }); submit();
  assert.deepEqual(page.requests, [], 'script submits, untrusted or stale gestures, other forms and non-buttons do not count');
  const outside = new Button('button'); outside.form = form;
  click([outside]); submit();
  assert.equal(page.requests.at(-1)?.type, 'loginSubmitted', 'a button tied to the form by its form attribute counts');
  page.fire('pagehide');
  page.fire('keydown', { isTrusted: true, key: 'Enter', composedPath: () => [pass, form] }); submit();
  assert.equal(page.requests.at(-1)?.type, 'loginSubmitted', 'Enter in one of its fields counts');
  page.fire('pagehide'); page.requests.length = 0;
  click(); submit();
  assert.deepEqual(JSON.parse(JSON.stringify(page.requests)), [{ type: 'loginSubmitted', username: 'demo', password: 'secret', generated: false }]);
  intervals[0](); assert.equal(page.requests.length, 1, 'still on the form: no answer yet');
  pass.rect = { left: 0, right: 0, top: 0, bottom: 0, width: 0, height: 0 };
  intervals[0]();
  assert.deepEqual(JSON.parse(JSON.stringify(page.requests.at(-1))), { type: 'loginOutcome', succeeded: true });
  assert.equal(intervals.length, 0, 'the watch stops at the first answer');
  pass.rect = { left: 10, right: 250, top: 80, bottom: 120, width: 240, height: 40 };
  click(); submit();
  now += 10000; intervals[0]();
  assert.deepEqual(JSON.parse(JSON.stringify(page.requests.at(-1))), { type: 'loginOutcome', succeeded: false });
  click(); submit();
  page.fire('pagehide');
  assert.deepEqual(JSON.parse(JSON.stringify(page.requests.at(-1))), { type: 'loginOutcome', succeeded: true });
  const count = page.requests.length; page.fire('pagehide');
  assert.equal(page.requests.length, count);
  pass.typed = '';
  click(); submit();
  assert.equal(page.requests.length, count, 'an empty password is not a login');
});
