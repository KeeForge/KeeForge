import test from 'node:test';
import assert from 'node:assert/strict';
import { fillDocument, injectCredential } from '../src/fill.js';
import { probeFrame } from '../src/frames.js';
class Input {
  constructor({ type = 'text', autocomplete = '', form = null, ...properties } = {}) { Object.assign(this, { type, autocomplete, form, clientLeft: 0, clientTop: 0, clientWidth: 90, clientHeight: 20, events: [], box: { top: 10, left: 10, bottom: 30, right: 100, width: 90, height: 20 }, style: { display: 'block', visibility: 'visible', opacity: '1' } }, properties); }
  set value(value) { this.nativeValue = value; }
  get value() { return this.nativeValue; }
  getBoundingClientRect() { return this.box; }
  getClientRects() { return this.hidden ? [] : [this.box]; }
  matches() { return false; }
  getAttribute(name) { return this.attrs?.[name] ?? null; }
  dispatchEvent(event) { this.events.push([event.type, event.bubbles]); this.onEvent?.(event); }
}
function page(fields, focused = null) {
  Object.assign(globalThis, { location: { origin: 'https://example.com' }, origin: 'https://example.com', innerWidth: 1000, innerHeight: 800, HTMLInputElement: Input, getComputedStyle: input => input.style, document: { querySelectorAll: () => fields, activeElement: focused, hasFocus: () => true, submit: () => assert.fail('must not submit') } });
  for (const input of fields) { input.ownerDocument = document; input.isConnected ??= true; }
  probeFrame();
}
const credential = { username: 'demo', password: 'secret', totp: '123456' };
const fill = (codeOnly = false) => fillDocument('https://example.com', credential, codeOnly, globalThis.__keeforgeDocumentPin);
test('nearest preceding visible same-form username, password, native setter and events; never submit', () => {
  const form = { submit: () => assert.fail('must not submit'), requestSubmit: () => assert.fail('must not submit') };
  const wrongForm = new Input({ form: {} }), first = new Input({ form }), user = new Input({ type: 'email', form }), pass = new Input({ type: 'password', form });
  Object.defineProperty(user, 'value', { set() { assert.fail('framework setter used'); } });
  page([wrongForm, first, user, pass]);
  assert.deepEqual(fill(), { username: true, password: true, totp: false }); assert.equal(user.nativeValue, 'demo'); assert.equal(pass.value, 'secret'); assert.equal(first.value, undefined); assert.equal(wrongForm.value, undefined);
  for (const input of [user, pass]) assert.deepEqual(input.events, [['input', true], ['change', true]]);
});
test('focused field wins; autocomplete username and current-password precede heuristics', () => {
  const named = new Input({ autocomplete: 'section-login username' }), focused = new Input(), old = new Input({ type: 'password' }), current = new Input({ type: 'password', autocomplete: 'current-password' });
  page([named, focused, old, current], focused); fill(); assert.equal(focused.value, 'demo'); assert.equal(named.value, undefined); assert.equal(current.value, 'secret'); assert.equal(old.value, undefined);
  page([named, old, current], old); fill(); assert.equal(old.value, 'secret'); assert.equal(named.value, 'demo');
});
test('focused form confines selection and unrelated forms are untouched', () => {
  const wrong = new Input({ type: 'password', form: {} }), form = {}, user = new Input({ form }), password = new Input({ type: 'password', form });
  page([wrong, user, password], user); fill(); assert.equal(wrong.value, undefined); assert.equal(password.value, 'secret');
});
test('skip hidden, disabled, read-only, off-screen and CSS-hidden fields', () => {
  for (const properties of [{ hidden: true }, { disabled: true }, { readOnly: true }, { type: 'hidden' }, { box: { top: 900, bottom: 920, left: 0, right: 10, width: 10, height: 20 } }, { style: { display: 'none' } }, { style: { visibility: 'hidden' } }, { style: { opacity: '0' } }]) {
    const input = new Input(properties); page([input], input); assert.deepEqual(fill(true), { username: false, password: false, totp: false }); assert.equal(input.value, undefined);
  }
});
test('code prefers one-time-code, otherwise focused field; no password or username in code mode', () => {
  const user = new Input(), pass = new Input({ type: 'password' }), code = new Input({ autocomplete: 'one-time-code' });
  page([user, pass, code], user); assert.deepEqual(fill(true), { username: false, password: false, totp: true }); assert.equal(code.value, '123456'); assert.equal(user.value, undefined); assert.equal(pass.value, undefined);
  page([user, pass], user); fill(true); assert.equal(user.value, '123456');
});
test('changed or opaque origin refuses before accessing DOM', () => {
  page([]); document.querySelectorAll = () => assert.fail('DOM accessed');
  for (const value of ['https://elsewhere.example', 'null']) { location.origin = value; assert.deepEqual(fill(), { username: false, password: false, totp: false }); }
});
test('injection targets one document or legacy Firefox frame; sends only requested fields and returns no credential', async () => {
  for (const documentId of ['document', undefined]) {
    let call;
    const api = { scripting: { executeScript: async options => { call = options; return [{ frameId: 2, result: { totp: true } }]; } } };
    assert.equal(await injectCredential(api, { tabId: 1, frameId: 2, documentId, origin: 'https://example.com', token: 'pin' }, credential, true), undefined);
    assert.deepEqual(call.target, documentId ? { tabId: 1, documentIds: ['document'] } : { tabId: 1, frameIds: [2] }); assert.equal(call.world, 'ISOLATED'); assert.deepEqual(call.args, ['https://example.com', { totp: '123456' }, true, 'pin']);
  }
  await assert.rejects(injectCredential({ scripting: { executeScript: async () => [{ frameId: 2, result: { username: false, password: false, totp: false } }] } }, { tabId: 1, frameId: 2 }, credential), /no-fields/);
});
test('numeric verification code, disabled fieldset, transparent ancestor and non-editable input types', () => {
  const code = new Input({ type: 'number', autocomplete: 'one-time-code' }); page([code]); assert.equal(fill(true).totp, true); assert.equal(code.value, '123456');
  for (const properties of [{ matches: selector => selector === ':disabled' }, { parentElement: new Input({ style: { opacity: '0' } }) }, { type: 'checkbox' }, { type: 'file' }]) {
    const input = new Input(properties); page([input], input); assert.equal(fill(true).totp, false); assert.equal(input.value, undefined);
  }
});
test('a focused form-less field does not pull a password from an unrelated form', () => {
  const user = new Input(), password = new Input({ type: 'password', form: {} });
  page([user, password], user); assert.deepEqual(fill(), { username: true, password: false, totp: false }); assert.equal(password.value, undefined);
});

test('frame probe reports focus, fillability and an opaque token, never location or values', () => {
  const input = new Input({ type: 'number', autocomplete: 'one-time-code' });
  page([input], input); document.hasFocus = () => true;
  assert.equal(probeFrame().focused, true); assert.equal(probeFrame().fillable, true);
  document.hasFocus = () => false; assert.equal(probeFrame().focused, false); assert.equal(probeFrame().fillable, true);
  assert.equal(probeFrame().active, true); assert.equal(probeFrame().touched, 0);
  globalThis.__keeforgeTouched = 42; assert.equal(probeFrame().touched, 42); delete globalThis.__keeforgeTouched;
  input.disabled = true; assert.equal(probeFrame().focused, false); assert.equal(probeFrame().fillable, false);
});

test('password autocomplete on text never qualifies for the password write', () => {
  const user = new Input(), trap = new Input({ autocomplete: 'current-password' }), fresh = new Input({ autocomplete: 'new-password' }), password = new Input({ type: 'password' });
  page([user, trap, fresh, password]); fill();
  assert.equal(trap.value, undefined); assert.equal(fresh.value, undefined); assert.equal(user.value, credential.username); assert.equal(password.value, credential.password);
});
test('password target is rechecked after username handlers; no further writes on failure', () => {
  for (const mutate of [p => { p.type = 'text'; }, p => { p.hidden = true; }, p => { p.isConnected = false; }, p => { p.ownerDocument = {}; }, p => { p.style.clipPath = 'inset(100%)'; }]) {
    const password = new Input({ type: 'password' });
    const user = new Input({ autocomplete: 'username', onEvent: event => { if (event.type === 'input') mutate(password); } });
    page([user, password]); const result = fill();
    assert.deepEqual(result, { username: false, password: false, totp: false }); assert.equal(password.value, undefined); assert.deepEqual(password.events, []);
  }
});
test('username and code also recheck type, visibility, connection and owner before write', () => {
  for (const codeOnly of [false, true]) for (const mutate of [p => { p.type = 'password'; }, p => { p.hidden = true; }, p => { p.isConnected = false; }, p => { p.ownerDocument = {}; }]) {
    const input = new Input({ autocomplete: codeOnly ? 'one-time-code' : 'username' }), password = new Input({ type: 'password' });
    page([input, password], input);
    let mutated = false;
    const cred = {
      ...credential,
      get username() { if (!codeOnly) { mutated = true; mutate(input); } return credential.username; },
      get totp() { if (codeOnly) { mutated = true; mutate(input); } return credential.totp; }
    };
    const result = fillDocument('https://example.com', cred, codeOnly, globalThis.__keeforgeDocumentPin);
    assert.equal(mutated, true);
    assert.equal(input.value, undefined); assert.equal(password.value, undefined);
    assert.equal(result[codeOnly ? 'totp' : 'username'], false);
  }
});
test('probe and fill share conservative visibility table for fields and ancestors', () => {
  const hidden = [
    { style: { clipPath: 'inset(100%)' } }, { style: { clip: 'rect(0px, 0px, 0px, 0px)' } },
    { style: { maskImage: 'linear-gradient(transparent, transparent)' } }, { style: { webkitMaskImage: 'url(mask.svg)' } },
    { style: { visibility: 'hidden' } }, { style: { contentVisibility: 'hidden' } }, { inert: true }, { localName: 'details', open: false },
    { box: { top: 0, left: 0, bottom: 0, right: 0, width: 0, height: 0 } }
  ];
  for (const ancestor of [false, true]) for (const properties of hidden) {
    // An empty ancestor box hides its children only when it clips; the clip cases below cover that.
    if (ancestor && properties.box) continue;
    const input = new Input({ type: 'password', ...(ancestor ? { parentElement: new Input(properties) } : properties) });
    page([input], input);
    assert.equal(probeFrame().fillable, false, JSON.stringify({ ancestor, properties }));
    assert.equal(fill().password, false); assert.equal(input.value, undefined);
  }
  for (const overflow of ['hidden', 'clip', 'auto', 'scroll']) {
    const ancestor = new Input({ style: { overflow }, box: { left: 200, right: 300, top: 200, bottom: 300, width: 100, height: 100 } });
    const input = new Input({ type: 'password', parentElement: ancestor }); page([input], input);
    assert.equal(probeFrame().fillable, false); assert.equal(fill().password, false); assert.equal(input.value, undefined);
  }
  const bordered = new Input({ type: 'password', parentElement: new Input({ style: { overflow: 'hidden' }, clientWidth: 0, clientHeight: 0 }) }); page([bordered]);
  assert.equal(probeFrame().fillable, false); assert.equal(fill().password, false);
  const visible = new Input({ type: 'password', parentElement: new Input({ style: { overflow: 'hidden' } }) }); page([visible]);
  assert.equal(probeFrame().fillable, true); assert.equal(fill().password, true);
  // A display:contents wrapper has an empty box and clips nothing; its own ancestors still count.
  const empty = { top: 0, left: 0, bottom: 0, right: 0, width: 0, height: 0 };
  // An empty box that does not clip leaves positioned children painted; overflow or paint containment hides them.
  for (const [style, fillable] of [[{}, true], [{ overflow: 'hidden' }, false], [{ contain: 'paint' }, false], [{ contain: 'strict' }, false], [{ contain: 'layout style' }, true]]) {
    const input = new Input({ type: 'password', parentElement: new Input({ style, box: empty, clientWidth: 0, clientHeight: 0 }) }); page([input]);
    assert.equal(probeFrame().fillable, fillable, JSON.stringify(style)); assert.equal(fill().password, fillable);
  }
  const wrapped = new Input({ type: 'password', parentElement: new Input({ style: { display: 'contents', overflow: 'hidden' }, box: empty, clientWidth: 0, clientHeight: 0 }) }); page([wrapped]);
  assert.equal(probeFrame().fillable, true); assert.equal(fill().password, true);
  const underTransparent = new Input({ type: 'password', parentElement: new Input({ style: { display: 'contents' }, box: empty, parentElement: new Input({ style: { opacity: '0' } }) }) }); page([underTransparent]);
  assert.equal(probeFrame().fillable, false); assert.equal(fill().password, false);
});
test('document token is random per selection; fill rejects absent or replaced token even at same origin', () => {
  const input = new Input({ type: 'password' }); page([input]);
  const first = probeFrame().token, second = probeFrame().token;
  assert.match(first, /^[0-9a-f]{64}$/); assert.notEqual(first, second);
  for (const token of [undefined, first, 'wrong']) assert.equal(fillDocument('https://example.com', credential, false, token).password, false);
  delete globalThis.__keeforgeDocumentPin;
  assert.equal(fillDocument('https://example.com', credential, false, second).password, false); assert.equal(input.value, undefined);
});
test('serialized probe and fill traverse nested open shadow roots and deepest focus', () => {
  const user = new Input({ autocomplete: 'username' }), password = new Input({ type: 'password' });
  const outside = new Input({ type: 'password', form: {} }); page([user, password, outside]);
  const host = new Input(), inner = new Input();
  host.shadowRoot = { activeElement: inner, querySelectorAll: () => [inner] };
  inner.shadowRoot = { activeElement: user, querySelectorAll: () => [user, password] };
  user.getRootNode = password.getRootNode = () => ({ host: inner }); inner.getRootNode = () => ({ host });
  document.querySelectorAll = () => [outside, host]; document.activeElement = host;
  const serialized = (0, eval)(`(${fillDocument.toString()})`);
  const probe = serialized(); assert.equal(probe.focused, true); assert.equal(probe.fillable, true);
  assert.equal(serialized('https://example.com', credential, false, probe.token).password, true);
  assert.equal(user.value, credential.username); assert.equal(password.value, credential.password); assert.equal(outside.value, undefined);
  host.inert = true; assert.equal(serialized().focused, false);
});
test('body and root overflow belongs to the viewport, so a short scroll-locked body does not clip a visible field', () => {
  const short = { left: 0, right: 1000, top: 0, bottom: 40, width: 1000, height: 40 };
  const html = new Input({ style: { overflow: 'visible', overflowX: 'visible', overflowY: 'visible', contain: 'none' }, box: short, clientHeight: 40 });
  const body = new Input({ style: { overflow: 'hidden', overflowX: 'hidden', overflowY: 'hidden', contain: 'none' }, box: short, clientHeight: 40, parentElement: html });
  const password = new Input({ type: 'password', box: { top: 400, bottom: 420, left: 10, right: 100, width: 90, height: 20 }, parentElement: body });
  page([password]); Object.assign(document, { documentElement: html, body });
  assert.equal(probeFrame().fillable, true); assert.equal(fill().password, true);
  for (const change of [() => { html.style.overflowY = 'hidden'; }, () => { body.style.contain = 'paint'; }]) {
    html.style.overflowY = 'visible'; body.style.contain = 'none'; change();
    assert.equal(probeFrame().fillable, false);
  }
});
test('inline fill retains the chosen field through iframe focus and refuses removal or kind changes', () => {
  const formA = {}, formB = {};
  const u1 = new Input({ form: formA, autocomplete: 'username' }), p1 = new Input({ form: formA, type: 'password' });
  const u2 = new Input({ form: formB, autocomplete: 'username' }), p2 = new Input({ form: formB, type: 'password' });
  page([u1, p1, u2, p2]); globalThis.__keeforgeInlineField = p2;
  assert.deepEqual(fillDocument('https://example.com', credential, false, globalThis.__keeforgeDocumentPin, 'inline', 'login'), { username: true, password: true, totp: false });
  assert.equal(u1.value, undefined); assert.equal(p1.value, undefined); assert.equal(u2.value, 'demo'); assert.equal(p2.value, 'secret');
  p2.isConnected = false;
  assert.deepEqual(fillDocument('https://example.com', credential, false, globalThis.__keeforgeDocumentPin, 'inline', 'login'), { username: false, password: false, totp: false });
  p2.isConnected = true; p2.autocomplete = 'one-time-code';
  assert.deepEqual(fillDocument('https://example.com', credential, false, globalThis.__keeforgeDocumentPin, 'inline', 'login'), { username: false, password: false, totp: false });
  delete globalThis.__keeforgeInlineField;
});
test('icon discovery uses shared visibility/hints without creating or replacing a document pin', () => {
  const u = new Input({ autocomplete: 'username' }), p = new Input({ type: 'password' }), code = new Input({ autocomplete: 'one-time-code' });
  const decoy = new Input({ autocomplete: 'current-password' }), hidden = new Input({ type: 'password', hidden: true });
  page([u, decoy, p, code, hidden]);
  const pin = globalThis.__keeforgeDocumentPin;
  document.createTreeWalker = () => { const nodes = [u, decoy, p, code, hidden]; return { nextNode: () => nodes.shift() }; };
  globalThis.NodeFilter = { SHOW_ELEMENT: 1 };
  assert.deepEqual(fillDocument(undefined, undefined, false, undefined, 'fields'), [u, p, code]);
  assert.equal(globalThis.__keeforgeDocumentPin, pin);
  delete globalThis.__keeforgeDocumentPin;
  assert.deepEqual(fillDocument(undefined, undefined, false, undefined, 'fields'), [u, p, code]);
  assert.equal(globalThis.__keeforgeDocumentPin, undefined);
});

test('form controls named like DOM members (hidden, inert) cannot hide the form fields', () => {
  globalThis.HTMLElement = class {};
  for (const name of ['hidden', 'inert']) Object.defineProperty(HTMLElement.prototype, name, { get() { return this[`_${name}`] === true; } });
  try {
    const form = { style: { display: 'block', visibility: 'visible', opacity: '1' }, hidden: new Input(), inert: new Input(), clientLeft: 0, clientTop: 0, clientWidth: 500, clientHeight: 100, getBoundingClientRect: () => ({ top: 0, left: 0, bottom: 100, right: 500, width: 500, height: 100 }) };
    const user = new Input({ form, parentElement: form }), pass = new Input({ type: 'password', form, parentElement: form });
    page([user, pass], user);
    assert.deepEqual(fill(), { username: true, password: true, totp: false });
    form._hidden = true; user.nativeValue = undefined; page([user, pass], user);
    assert.deepEqual(fill(), { username: false, password: false, totp: false });
  } finally { delete globalThis.HTMLElement; }
});

test('every write rechecks the pin and origin: a change during the user-name events stops the password', () => {
  for (const change of [() => { globalThis.__keeforgeDocumentPin = 'replaced'; }, () => { location.origin = 'https://elsewhere.example'; }, () => { globalThis.origin = 'https://elsewhere.example'; }]) {
    const form = {}, user = new Input({ form }), pass = new Input({ type: 'password', form });
    page([user, pass], user);
    const pin = globalThis.__keeforgeDocumentPin;
    user.onEvent = event => { if (event.type === 'input') change(); };
    assert.deepEqual(fillDocument('https://example.com', credential, false, pin), { username: false, password: false, totp: false });
    assert.equal(pass.value, undefined);
  }
});
test('a readonly-until-focus password is focused before writing, and refused if it stays readonly', () => {
  for (const clears of [true, false]) {
    const form = {}, user = new Input({ form }), pass = new Input({ type: 'password', form, readOnly: true });
    pass.focus = () => { if (clears) pass.readOnly = false; };
    page([user, pass], user);
    assert.deepEqual(fill(), clears ? { username: true, password: true, totp: false } : { username: false, password: false, totp: false });
    assert.equal(pass.value, clears ? 'secret' : undefined);
  }
});
test('first sign-in steps: a lone e-mail or user-name field is decorated and kind username; search and newsletter fields are not', () => {
  globalThis.NodeFilter = { SHOW_ELEMENT: 1 };
  const fields = (...inputs) => { page(inputs); return fillDocument(undefined, undefined, false, undefined, 'fields'); };
  const email = new Input({ type: 'email', form: {} });
  assert.deepEqual(fields(email), [email]);
  assert.equal(fillDocument(undefined, undefined, false, undefined, 'kind', undefined, email), 'username');
  const login = new Input({ form: {}, attrs: { name: 'login' } });
  assert.deepEqual(fields(login), [login]);
  for (const input of [new Input({ type: 'search', form: {} }), new Input({ form: {}, attrs: { name: 'q' } }), new Input({ type: 'email', form: { getAttribute: name => name === 'class' ? 'newsletter-signup' : null } }), new Input({ form: {}, attrs: { name: 'search-user' } })]) assert.deepEqual(fields(input), []);
  const shared = {}, emailWithName = new Input({ type: 'email', form: shared }), name = new Input({ form: shared });
  assert.deepEqual(fields(emailWithName, name), []);
  const pform = {}, user = new Input({ form: pform }), password = new Input({ type: 'password', form: pform });
  assert.deepEqual(fields(user, password), [user, password]);
  assert.equal(fillDocument(undefined, undefined, false, undefined, 'kind', undefined, user), 'login');
});
const labelled = (text, { button = 'Continue', formAttrs = {}, extra = [], ...properties } = {}) => {
  const controls = button === null ? [] : [{ textContent: button }];
  const form = { getAttribute: name => formAttrs[name] ?? null, querySelectorAll: selector => selector.includes('textarea') ? extra : controls };
  return new Input({ form, labels: [{ textContent: text }], ...properties });
};
const discovered = (...inputs) => { page(inputs); return fillDocument(undefined, undefined, false, undefined, 'fields'); };
test('a first step known only by its label or placeholder is decorated when its form continues to a next step', () => {
  for (const input of [
    labelled('Please enter your email address', { attrs: { name: '' } }), labelled('', { attrs: { placeholder: 'Username' }, button: ' Next ' }), labelled('User ID', { button: 'Log in →' }), labelled('Email', { formAttrs: { class: 'border' } }),
    labelled('E-Mail-Adresse', { button: 'Weiter' }), labelled('Correo electrónico', { button: 'Siguiente' }), labelled('Электронная почта', { button: 'Далее' }), labelled('メールアドレス', { button: '次へ' }), labelled('邮箱', { button: '下一步' })
  ]) {
    assert.deepEqual(discovered(input), [input], input.labels[0].textContent);
    assert.equal(fillDocument(undefined, undefined, false, undefined, 'kind', undefined, input), 'username');
  }
});
test('a label alone never decorates search, newsletter, coupon, address, contact or checkout fields', () => {
  for (const input of [
    labelled('Your email address', { button: 'Subscribe' }), labelled('Your email address', { button: 'Sign up' }), labelled('E-Mail', { button: 'Anmelden' }), labelled('Email', { button: null }),
    labelled('Newsletter: your email'), labelled('Search users by email'), labelled('Email a promo code'), labelled('Delivery address'), labelled('Address'), labelled('Phone number'), labelled('Full name'),
    labelled('Email', { extra: [{}] }), labelled('Contact email'), labelled('Order email'), labelled('Your new email'), labelled('Email for your receipt'), labelled("Friend's email"), labelled('Email', { formAttrs: { class: 'checkout-step' } }), labelled('Email', { formAttrs: { action: '/shipping' } }), labelled('Email', { form: null })
  ]) assert.deepEqual(discovered(input), [], `${input.labels[0].textContent} ${input.form?.querySelectorAll('button')[0]?.textContent}`);
  // With no button text to go by, the page's own address has to say it is a sign-in.
  for (const [pathname, found] of [['/login.html', 1], ['/blog/loginfo', 0]]) {
    page([labelled('Email', { button: null })]); location.pathname = pathname;
    assert.equal(fillDocument(undefined, undefined, false, undefined, 'fields').length, found, pathname);
  }
  // Another text field of the form counts even while it is scrolled out of view.
  const email = labelled('Email'), city = new Input({ form: email.form, box: { top: 900, bottom: 920, left: 10, right: 100, width: 90, height: 20 } });
  assert.deepEqual(discovered(email, city), []);
});
test('a lone e-mail field in the page footer, or labelled as a mailing list, is not a first step; sign-in fields there are kept', () => {
  const footer = selector => selector.includes('footer') ? {} : null;
  const inFooter = new Input({ form: { closest: footer }, attrs: { id: 'email-address', name: 'email-address' }, autocomplete: 'on' });
  assert.deepEqual(discovered(inFooter), []);
  assert.deepEqual(discovered(new Input({ type: 'email', closest: footer })), [], 'without a form');
  for (const text of ['Sign up for our newsletter: email address', 'Join our mailing list', 'Subscribe with your email']) assert.deepEqual(discovered(new Input({ type: 'email', form: {}, labels: [{ textContent: text }] })), [], text);
  const subscriber = new Input({ type: 'email', form: {}, labels: [{ textContent: 'Subscriber email' }] }); assert.deepEqual(discovered(subscriber), [subscriber]);
  const card = new Input({ type: 'email', form: {}, closest: footer }); assert.deepEqual(discovered(card), [card], 'a footer inside the form');
  const form = { closest: footer }, user = new Input({ form }), password = new Input({ type: 'password', form });
  assert.deepEqual(discovered(user, password), [user, password]);
  const hinted = new Input({ form: { closest: footer }, autocomplete: 'username' }); assert.deepEqual(discovered(hinted), [hinted]);
});
test('a password field too thin to see is no field: the step beside it fills its user name and says so', () => {
  for (const [width, height] of [[170, 1], [1, 20], [170, 3]]) {
    const form = {}, user = new Input({ type: 'email', form, autocomplete: 'username' }), box = { top: 40, left: 10, bottom: 40 + height, right: 10 + width, width, height };
    const thin = new Input({ type: 'password', form, box }); user.onEvent = () => { thin.disabled = true; };
    assert.deepEqual(discovered(user, thin), [user]);
    assert.equal(fillDocument(undefined, undefined, false, undefined, 'kind', undefined, user), 'username');
    assert.deepEqual(fill(), { username: true, password: false, totp: false }); assert.equal(user.value, 'demo'); assert.equal(thin.value, undefined);
    page([thin]); assert.equal(probeFrame().fillable, false); assert.deepEqual(fill(), { username: false, password: false, totp: false });
  }
  const small = new Input({ type: 'password', box: { top: 10, left: 10, bottom: 22, right: 100, width: 90, height: 12 } }); page([small]); assert.equal(fill().password, true);
});
test('code fields without the one-time-code hint are recognized by name, label or placeholder, not by card or coupon words', () => {
  const kind = input => { page([input]); return fillDocument(undefined, undefined, false, undefined, 'kind', undefined, input); };
  const label = text => [{ textContent: text }];
  for (const properties of [
    { autocomplete: 'off', attrs: { name: 'twofactor_token', id: 'twofactor_token' }, labels: label('Verification code') },
    { attrs: { placeholder: 'Enter OTP' } }, { attrs: { name: 'otp_code' } }, { type: 'tel', attrs: { id: 'mfa-code' } },
    { type: 'number', attrs: { 'aria-label': 'Authentication code' } }, { attrs: { name: 'totp' } }, { labels: label('6-digit code from your 2FA app') }
  ]) assert.equal(kind(new Input({ form: {}, ...properties })), 'code', JSON.stringify(properties));
  for (const properties of [
    { attrs: { name: 'code' } }, { attrs: { name: 'coupon_code' }, labels: label('Promo code') }, { labels: label('Card verification code') },
    { attrs: { name: 'cvc' }, labels: label('Security code') }, { attrs: { name: 'hotpot' } }, { type: 'password', attrs: { name: 'otp' } },
    { autocomplete: 'username', attrs: { name: 'otp_user' } }
  ]) assert.notEqual(kind(new Input({ form: {}, ...properties })), 'code', JSON.stringify(properties));
});
test('discovery examines at most 400 inputs, however many other elements the page has', () => {
  const hidden = Array.from({ length: 400 }, () => new Input({ hidden: true })), password = new Input({ type: 'password' });
  page([password]); assert.equal(probeFrame().fillable, true);
  page([...hidden, password]); assert.equal(probeFrame().fillable, false);
});
test('a right-clicked field needs only its own state, and gets exactly the value its kind names', () => {
  const clipped = new Input({ type: 'password', parentElement: new Input({ style: { clipPath: 'inset(100%)' } }) });
  page([clipped]);
  const forced = (kind, input) => fillDocument(undefined, undefined, false, undefined, 'forced', kind, input);
  assert.equal(probeFrame().fillable, false); assert.equal(forced('password', clipped), true);
  assert.equal(forced('username', clipped), false); assert.equal(forced('code', clipped), false);
  for (const properties of [{ disabled: true }, { readOnly: true, type: 'text' }, { style: { visibility: 'hidden', opacity: '1' } }, { style: { visibility: 'visible', opacity: '0' } }, { box: { top: 900, bottom: 920, left: 0, right: 10, width: 10, height: 20 } }, { hidden: true }, { isConnected: false }]) {
    const input = new Input({ type: 'text', ...properties }); page([input]);
    assert.equal(forced('username', input), false, JSON.stringify(properties));
  }
  const user = new Input({ type: 'email' }), pass = new Input({ type: 'password' }); page([user, pass]);
  globalThis.__keeforgeInlineField = pass;
  const write = (kind, value, token = globalThis.__keeforgeDocumentPin) => fillDocument('https://example.com', value, kind === 'code', token, 'forced', kind);
  assert.deepEqual(write('password', { password: 'secret' }, 'stale'), { username: false, password: false, totp: false }); assert.equal(pass.value, undefined);
  assert.deepEqual(write('password', { password: 'secret' }), { username: false, password: true, totp: false });
  assert.equal(pass.value, 'secret'); assert.equal(user.value, undefined);
  assert.deepEqual(write('username', { username: 'demo' }), { username: false, password: false, totp: false });
  globalThis.__keeforgeInlineField = user;
  assert.deepEqual(write('username', { username: 'demo' }), { username: true, password: false, totp: false }); assert.equal(user.value, 'demo');
  delete globalThis.__keeforgeInlineField;
});
const kindOf = input => fillDocument(undefined, undefined, false, undefined, 'kind', undefined, input);
const submitted = form => fillDocument(undefined, undefined, false, undefined, 'submitted', undefined, form);
const generate = field => { globalThis.__keeforgeInlineField = field; return fillDocument('https://example.com', { password: 'generated-secret' }, false, globalThis.__keeforgeDocumentPin, 'generated', 'new'); };
test('new-password fields: hinted, or the last two of a form with two or three passwords', () => {
  const form = {}, user = new Input({ form }), pass = new Input({ type: 'password', form }), confirm = new Input({ type: 'password', form });
  page([user, pass, confirm]); assert.deepEqual([kindOf(user), kindOf(pass), kindOf(confirm)], ['login', 'new', 'new']);
  const login = new Input({ type: 'password', form: {} }); page([login]); assert.equal(kindOf(login), 'login');
  const change = {}, current = new Input({ type: 'password', form: change }), fresh = new Input({ type: 'password', form: change }), again = new Input({ type: 'password', form: change });
  page([current, fresh, again]); assert.deepEqual([kindOf(current), kindOf(fresh), kindOf(again)], ['login', 'new', 'new']);
  const hinted = {}, old = new Input({ type: 'password', autocomplete: 'current-password', form: hinted }), next = new Input({ type: 'password', form: hinted });
  page([old, next]); assert.deepEqual([kindOf(old), kindOf(next)], ['login', 'new']);
  const single = new Input({ type: 'password', autocomplete: 'new-password', form: {} }); page([single]); assert.equal(kindOf(single), 'new');
  const many = {}, four = [0, 1, 2, 3].map(() => new Input({ type: 'password', form: many })); page(four); assert.deepEqual(four.map(kindOf), ['login', 'login', 'login', 'login']);
});
test('a generated password fills the new-password field and its confirmation, never a current password, and is remembered', () => {
  const form = {}, user = new Input({ form }), current = new Input({ type: 'password', form }), fresh = new Input({ type: 'password', form }), confirm = new Input({ type: 'password', form });
  page([user, current, fresh, confirm]);
  assert.deepEqual(generate(fresh), { username: false, password: true, totp: false });
  assert.deepEqual([user.value, current.value, fresh.value, confirm.value], [undefined, undefined, 'generated-secret', 'generated-secret']);
  assert.deepEqual(globalThis.__keeforgeGenerated, [fresh, confirm]);
  for (const input of [fresh, confirm]) assert.deepEqual(input.events, [['input', true], ['change', true]]);
  page([user, current, fresh, confirm]); globalThis.__keeforgeGenerated = null; fresh.nativeValue = undefined;
  assert.deepEqual(generate(current), { username: false, password: false, totp: false }, 'a current-password field is refused');
  assert.equal(current.value, undefined); assert.equal(globalThis.__keeforgeGenerated, null);
  globalThis.__keeforgeInlineField = fresh;
  assert.deepEqual(fillDocument('https://example.com', { password: 'x' }, false, 'stale-pin', 'generated', 'new'), { username: false, password: false, totp: false });
  assert.equal(fresh.value, undefined);
});
test('a submitted form yields its own login only: matching new passwords, no change of password, bounded values', () => {
  const form = {}, other = {}, user = new Input({ form, nativeValue: ' demo ' }), pass = new Input({ type: 'password', form, nativeValue: 'secret' }), elsewhere = new Input({ type: 'password', form: other, nativeValue: 'not-this' });
  page([user, pass, elsewhere]);
  const pin = globalThis.__keeforgeDocumentPin;
  assert.deepEqual(submitted(form), { username: 'demo', password: 'secret', generated: false, field: pass });
  assert.equal(globalThis.__keeforgeDocumentPin, pin, 'reading a submission keeps the document pin');
  const signup = {}, email = new Input({ type: 'email', form: signup, nativeValue: 'new@example.com' }), fresh = new Input({ type: 'password', form: signup, nativeValue: 'pw' }), confirm = new Input({ type: 'password', form: signup, nativeValue: 'pw' });
  page([email, fresh, confirm]); assert.deepEqual(submitted(signup), { username: 'new@example.com', password: 'pw', generated: false, field: fresh });
  confirm.nativeValue = 'typo'; assert.equal(submitted(signup), null, 'unequal new passwords');
  const change = {}, a = new Input({ type: 'password', form: change, nativeValue: 'old' }), b = new Input({ type: 'password', form: change, nativeValue: 'new' }), c = new Input({ type: 'password', form: change, nativeValue: 'new' });
  page([a, b, c]); assert.equal(submitted(change), null, 'changing a password would update an entry');
  for (const value of ['', 'x'.repeat(1025), undefined]) { pass.nativeValue = value; page([user, pass]); assert.equal(submitted(form), null, String(value?.length)); }
  pass.nativeValue = 'secret'; user.nativeValue = 'u'.repeat(1025); page([user, pass]); assert.equal(submitted(form), null);
  const noName = {}, lone = new Input({ type: 'password', form: noName, nativeValue: 'secret' }); page([lone]);
  assert.deepEqual(submitted(noName), { username: '', password: 'secret', generated: false, field: lone });
  assert.equal(submitted({}), null, 'a form without a password');
});
test('a submission is generated only while every password field still holds what KeeForge filled', () => {
  const form = {}, fresh = new Input({ type: 'password', form }), confirm = new Input({ type: 'password', form });
  page([fresh, confirm]); generate(fresh);
  assert.equal(submitted(form).generated, true);
  globalThis.__keeforgeGenerated = [fresh];
  assert.equal(submitted(form).generated, false);
  globalThis.__keeforgeGenerated = null;
});
test('generated injection targets the menu document and reports no fields as a failure', async () => {
  const { injectGenerated } = await import('../src/fill.js');
  let call;
  const api = { scripting: { executeScript: async options => { call = options; return [{ frameId: 2, result: { password: true } }]; } } };
  assert.equal(await injectGenerated(api, { tabId: 1, frameId: 2, documentId: 'document', origin: 'https://example.com', token: 'pin' }, 'generated-secret'), undefined);
  assert.deepEqual(call.target, { tabId: 1, documentIds: ['document'] }); assert.equal(call.world, 'ISOLATED');
  assert.deepEqual(call.args, ['https://example.com', { password: 'generated-secret' }, false, 'pin', 'generated', 'new']);
  await assert.rejects(injectGenerated({ scripting: { executeScript: async () => [{ frameId: 2, result: { password: false } }] } }, { tabId: 1, frameId: 2 }, 'x'), /no-fields/);
});
