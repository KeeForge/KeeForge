// One visit to one site: load, detect, place, menu, match, fill, accept (docs/specs/2026-12-22-extension-site-sweep.md).
// Never submits: it clicks only a `reveal` or decline control that is not a form's submit button, and presses no Enter.
// The gate is shut before a row is clicked and stays shut until the browser has been killed.
import { sleep } from '../chrome-cdp.mjs';
import { MENU_SNAPSHOT, menuReport, rowPosition, rowSelector, settle } from '../e2e-driver.mjs';

const WALL = /confirm you are (a )?human|verify yourself|recommended system requirements|supported browsers|prove your humanity|verify (that )?(you('re| are)|it'?s) (a |not a )?(human|robot|bot|you)|are you a (robot|human)|robot or human|unusual (traffic|activity)|access (to this page has been |is )?(temporarily )?(denied|restricted)|pardon (our|the) interruption|press (&|and) hold|checking your browser|just a moment|performing security verification|request (could not be|was) (blocked|satisfied)|blocked by network security|(you have|you've) been blocked|enable javascript and cookies to continue|not available in your (region|country)|unsupported browser|browser (is )?not supported/i;
const DECLINE = '^(reject|decline|deny|refuse)( all| optional| non-essential)?( cookies)?$|^(use |allow |accept )?(only )?(strictly )?(necessary|essential|required)( cookies)?( only)?$|^continue without accepting$|^do not (accept|consent)$|^no,? thanks$|^opt out$';
const LOGIN = ['username', 'password'];

export function newRecord(site, browser) {
  return { site: site.id, name: site.name, rank: site.rank, browser, verdict: null, failedStep: null, reason: null, failures: [], rough: [], steps: {} };
}

export async function visit({ site, browser, gate, expected, record, shoot, setStep }) {
  const fail = (step, reason) => record.failures.push({ step, reason }), rough = (step, what) => record.rough.push({ step, what });
  const end = (verdict, step, reason) => { Object.assign(record, { verdict, failedStep: step, reason }); return record; };
  const frames = async () => (await browser.listFrames()).filter(f => !f.menu && /^(https?|about|blob|data):/.test(f.url));
  const ask = (frame, name, ...args) => browser.call(frame, name, ...args).catch(() => null);
  // Every visible text input in every frame, each tagged with its frame.
  async function survey({ closed = false, deep = false } = {}) {
    const list = await frames();
    if (closed) await browser.findClosedRoots(list, deep);
    const all = await Promise.all(list.map(async frame => (await ask(frame, 'listInputs') ?? []).map(input => ({ ...input, frame }))));
    return { frames: list, inputs: all.flat() };
  }
  const logins = inputs => inputs.filter(i => LOGIN.includes(i.role) && !i.hit.startsWith('covered:'));
  // With several candidates (a page with a sign-up form too) the user name is the one sharing the password's form or frame.
  function loginFields(inputs) {
    const password = logins(inputs).find(i => i.role === 'password');
    const names = inputs.filter(i => i.role === 'username' && !i.hit.startsWith('covered:'));
    let username = password ? names.filter(i => i.frame === password.frame && i.form === password.form).at(0) ?? names.find(i => i.frame === password.frame) : names[0];
    if (!username && password) { const before = inputs.filter(i => i.frame === password.frame && i.role === 'other' && ['text', 'email', 'tel'].includes(i.type)); username = before.at(-1); if (username) username.role = 'username'; }
    return { username, password };
  }
  const plain = ({ frame, ...input }) => ({ ...input, frameUrl: frame.url.split(/[?#]/)[0].slice(0, 160), topFrame: !frame.parent });

  async function buttons() {
    const list = await frames();
    await browser.findClosedRoots(list);
    return (await Promise.all(list.map(async frame => (await ask(frame, 'listButtons') ?? []).map(b => ({ ...b, frame }))))).flat();
  }

  // load
  setStep('load');
  const started = Date.now(), load = record.steps.load = {};
  try { await browser.open(site.login); } catch (error) { if (error.refused) return end('blocked', 'load', `bot check or refusal: ${error.message}`); throw error; }
  let state, wanted = site.expect ?? ['username', 'password'];
  const done = fields => site.steps === 'two-step' ? fields.username || fields.password : wanted.every(role => fields[role]);
  async function waitFields(ms) {
    for (const until = Date.now() + ms; ;) {
      state = await survey({ closed: Date.now() - started > 4000 });
      if (done(loginFields(state.inputs))) return true;
      if (Date.now() > until) return false;
      await sleep(400);
    }
  }
  async function press(options, what) {
    for (const frame of await frames()) {
      const control = await ask(frame, 'findControl', options);
      if (!control) continue;
      if (control.submits) { (load.notes ??= []).push(`${what} "${control.text}" is a form's submit button; not clicked`); return false; }
      await browser.click(frame, (control.rect.left + control.rect.right) / 2, (control.rect.top + control.rect.bottom) / 2);
      return control.text || control.tag;
    }
    return false;
  }
  let found = await waitFields(site.reveal?.length ? 6000 : 20000);
  const declined = await press({ pattern: DECLINE }, 'decline'); if (declined) { load.declined = declined; await sleep(1000); }
  for (const step of site.reveal ?? []) {
    if (found) break;
    for (const until = Date.now() + 8000; Date.now() < until; await sleep(500)) { const pressed = await press(step, 'reveal'); if (pressed) { (load.revealed ??= []).push(pressed); break; } }
    found = await waitFields(6000);
  }
  if (!found) { state = await survey({ closed: true, deep: true }); found = done(loginFields(state.inputs)); }
  await sleep(1500); // Let a framework finish hydrating and move what it moves.
  if (!load.declined) { const late = await press({ pattern: DECLINE }, 'decline'); if (late) { load.declined = late; await sleep(1200); } }
  state = await survey({ closed: true });
  let fields = loginFields(state.inputs);
  const [top] = state.frames, info = await ask(top, 'page');
  Object.assign(load, { ms: Date.now() - started, url: info?.url.split(/[?#]/)[0], title: info?.title, status: info?.status, viewport: info?.viewport, captcha: info?.captcha, frames: state.frames.length, inputs: state.inputs.map(plain) });
  await shoot('loaded');
  // A key whose field lies under a dialog is drawn over that dialog.
  const under = state.inputs.filter(i => i.hit.startsWith('covered:')), over = under.length ? (await buttons()).filter(b => under.some(i => i.frame.id === b.frame.id && i.n === b.field)) : [];
  if (over.length) rough('place', `${over.length} key button drawn over the dialog that covers its field`);
  // A mailing-list field is usually far down the page, where no key is drawn until it is scrolled to.
  for (const list of state.inputs.filter(i => i.role === 'newsletter').slice(0, 2)) {
    await ask(list.frame, 'show', list.n); await sleep(2500);
    const key = (await buttons()).some(b => b.frame.id === list.frame.id && b.field === list.n);
    (load.newsletters ??= []).push({ label: list.label || list.placeholder || list.name, key, ...(key ? { ancestry: await ask(list.frame, 'ancestry', list.n) } : {}) });
    if (key) (info?.captchaInFront ? rough : fail)('detect', `key button on the mailing-list field "${list.label || list.placeholder || list.name}"`);
  }
  if (info?.captchaInFront) return end('blocked', 'load', 'bot check or refusal: a CAPTCHA dialog covers the page');
  if (!fields.username && !fields.password) {
    const text = `${info?.title ?? ''} ${info?.text ?? ''}`, wall = text.match(WALL)?.[0];
    const covered = state.inputs.filter(i => LOGIN.includes(i.role));
    if (covered.length && !info?.captcha?.length) { load.text = info?.text.slice(0, 400); return end('blocked', 'load', `a dialog the sweep may not answer covers the login form (${covered[0].hit.slice(8)})`); }
    load.text = info?.text.slice(0, 400);
    if (wall || [401, 403, 429].includes(info?.status) || info?.captcha?.length) return end('blocked', 'load', `bot check or refusal: ${[wall && `"${wall}"`, info?.status && `HTTP ${info.status}`, info?.captcha?.length && 'CAPTCHA frame'].filter(Boolean).join(', ')}`);
    return end('no-form', 'load', `no login field became visible (HTTP ${info?.status || '?'})`);
  }
  const missing = wanted.filter(role => !fields[role]);
  if (missing.length && site.steps !== 'two-step') rough('load', `expected ${missing.join(' and ')} not shown; treated as a two-step sign-in`);
  const twoStep = !fields.password || !fields.username;

  // detect
  setStep('detect');
  const targets = LOGIN.map(role => fields[role]).filter(Boolean);
  for (const field of targets) await ask(field.frame, 'show', field.n);
  await sleep(700);
  const invalidAt = await Promise.all(targets.map(field => ask(field.frame, 'invalid', field.n)));
  const buttonOf = (list, field) => list.find(b => b.frame.id === field.frame.id && b.field === field.n);
  let shown = await buttons();
  for (let i = 0; i < 8 && !targets.every(field => buttonOf(shown, field)); ++i) { await sleep(400); shown = await buttons(); }
  state = await survey({ closed: true });
  const detect = record.steps.detect = { fields: [], unrelated: [] };
  for (const field of targets) {
    const button = buttonOf(shown, field), timing = (await ask(field.frame, 'timings') ?? []).find(t => t.n === field.n);
    const delay = timing?.button !== undefined ? timing.button - timing.field : null;
    detect.fields.push({ role: field.role, n: field.n, button: !!button, fieldVisibleMs: timing?.field ?? null, buttonVisibleMs: timing?.button ?? null, delayMs: delay });
    if (!button) fail('detect', `no key button on the ${field.role} field (${field.type}, name="${field.name}", label="${field.label || field.placeholder}")`);
    else if (delay > 1000) rough('detect', `the ${field.role} button appeared ${delay} ms after the field`);
  }
  for (const button of shown) {
    if (targets.some(field => buttonOf([button], field))) continue;
    const input = state.inputs.find(i => i.frame.id === button.frame.id && i.n === button.field);
    detect.unrelated.push({ n: button.field, role: input?.role ?? null, name: input?.name, label: input?.label || input?.placeholder });
    if (over.some(b => b.frame.id === button.frame.id && b.field === button.field)) continue;
    if (!input || LOGIN.includes(input.role)) rough('detect', `another button on ${input ? `a second ${input.role} field "${input.label || input.name}"` : 'no visible field'}`);
    else if (input.role !== 'code') fail('detect', `key button on an unrelated ${input.role} field "${input.label || input.placeholder || input.name}"`);
  }

  // place
  setStep('place');
  const place = record.steps.place = { buttons: [] };
  const watched = new Map(await Promise.all([...new Set(targets.map(f => f.frame))].map(async frame => [frame.id, await ask(frame, 'watch', 3000)])));
  shown = await buttons();
  for (const field of targets) {
    const button = buttonOf(shown, field);
    if (!button) continue;
    const { frame, ...geometry } = button, motion = watched.get(field.frame.id)?.fields.find(f => f.n === field.n);
    place.buttons.push({ role: field.role, ...geometry, motion });
    if (!button.inside) fail('place', `the ${field.role} button is not inside its field`);
    if (!button.clickable) fail('place', `the ${field.role} button is covered by ${button.hit}`);
    for (const o of button.overlaps) fail('place', `the ${field.role} button covers the site's ${o.control} "${o.text}"`);
    if (motion?.hides || motion?.replaced) rough('place', `the ${field.role} button flickered in 3 s (${motion.hides} hides, ${motion.replaced} replacements)`);
    if (motion?.shifts) rough('place', `the ${field.role} button jumped ${motion.shifts} times in 3 s, by up to ${motion.maxShift} px`);
    if (Math.abs(button.offCentre) > 3) rough('place', `the ${field.role} button sits ${button.offCentre} px off the visible box's middle`);
    if (button.gapToBox > 24 && !button.siteControls) rough('place', `the ${field.role} button floats ${button.gapToBox} px from the visible box's edge`);
  }

  // menu and match, for each field with a button
  const menuFrame = async () => (await browser.listFrames()).find(f => f.menu);
  const report = async frame => menuReport(await browser.menuEval(frame, MENU_SNAPSHOT));
  async function openMenu(field) {
    const button = buttonOf(await buttons(), field);
    if (!button) throw Error('the button is gone');
    await browser.call(field.frame, 'clearEvents'); await browser.call(field.frame, 'startTrace', field.n);
    const before = await ask(field.frame, 'rect', field.n), t = Date.now();
    await browser.click(field.frame, (button.rect.left + button.rect.right) / 2, (button.rect.top + button.rect.bottom) / 2);
    const result = { role: field.role, openMs: null, rowsMs: null };
    let frame = null;
    for (let i = 0; i < 40 && !frame; ++i) { frame = await menuFrame(); if (!frame) await sleep(75); }
    if (frame) {
      result.openMs = Date.now() - t;
      for (let i = 0; i < 80; ++i) { const s = await report(frame).catch(() => null); if (s) result.state = s; if (s && !['loading', 'unknown'].includes(s.state)) { result.rowsMs = Date.now() - t; break; } await sleep(75); }
    }
    result.trace = await ask(field.frame, 'trace');
    result.shownMs = result.trace?.find(t => t.menu)?.t ?? null;
    const after = await ask(field.frame, 'rect', field.n);
    if (before && after) result.fieldMoved = { dx: Math.round(after.left - before.left), dy: Math.round(after.top - before.top) };
    return { frame, result };
  }
  setStep('menu');
  const menu = record.steps.menu = { opened: [] }, match = record.steps.match = { expected: { host: expected.host, exact: expected.exact, possible: expected.possible }, shown: null };
  let usable = null;
  for (const field of targets) {
    if (!buttonOf(await buttons(), field)) continue;
    let opened;
    try { opened = await openMenu(field); } catch (error) { fail('menu', `${field.role}: ${error.message}`); continue; }
    menu.opened.push(opened.result);
    if (!opened.frame) {
      const { result } = opened, trace = result.trace ?? [], seen = trace.filter((state, i) => state.menu || trace[i - 1]?.menu);
      const travel = Object.fromEntries(['left', 'top', 'width', 'height'].map(key => [key, Math.round((Math.max(...trace.map(t => t[key])) - Math.min(...trace.map(t => t[key]))) * 10) / 10]).filter(([, by]) => by >= 1));
      result.travel = travel; result.events = await ask(field.frame, 'events');
      fail('menu', `a click on the ${field.role} button ${seen.length ? `opened a menu that vanished within ${seen.at(-1).t - seen[0].t + 17} ms` : 'opened no menu'}${Object.keys(travel).length ? `; the field changed meanwhile (${Object.entries(travel).map(([key, by]) => `${key} by ${by} px`).join(', ')})` : ''}`);
      // What a person does next.
      await sleep(600); opened = await openMenu(field).catch(() => ({ result: { role: field.role } })); opened.result.secondClick = true; menu.opened.push(opened.result);
      if (!opened.frame) continue;
    }
    const { frame, result } = opened;
    if (field === targets[0]) await shoot('menu');
    await sleep(2000);
    const still = await menuFrame();
    await browser.findClosedRoots(await frames());
    Object.assign(result, { stayedOpen: !!still, box: still ? await ask(field.frame, 'menuFrame') : null, events: await ask(field.frame, 'events'), focused: await ask(field.frame, 'focused'), fieldFocused: await ask(field.frame, 'holdsFocus', field.n) });
    // Where the field is now: the page may have moved it when it took the focus.
    const drawn = (await ask(field.frame, 'listInputs'))?.find(i => i.n === field.n)?.box ?? field.box;
    result.covers = (result.box?.covers ?? []).map(n => state.inputs.find(i => i.frame.id === field.frame.id && i.n === n)?.role ?? 'input');
    if (!still) { fail('menu', `the ${field.role} menu closed by itself within 2 s (focus events: ${result.events?.map(e => `${e.type}:${e.target}`).slice(0, 6).join(', ')})`); continue; }
    if (result.box && !result.box.inViewport) fail('menu', `the ${field.role} menu is cut off by the ${field.frame.parent ? 'frame' : 'window'}`);
    if (result.box && !result.box.uncovered) fail('menu', `something covers the ${field.role} menu`);
    const submit = (await ask(field.frame, 'acceptance', field.n))?.submit?.rect, m = result.box?.rect;
    if (submit && m) result.submitCovered = Math.round(100 * Math.max(0, Math.min(submit.right, m.right) - Math.max(submit.left, m.left)) * Math.max(0, Math.min(submit.bottom, m.bottom) - Math.max(submit.top, m.top)) / (submit.width * submit.height));
    if (m) result.leftOfBox = Math.round(m.left - drawn.left);
    if (m && (Math.abs(result.leftOfBox) > 3 || (m.top < drawn.bottom && m.bottom > drawn.top + 1))) result.drawing = await ask(field.frame, 'drawing', field.n);
    const across = m ? Math.min(m.right, drawn.right) - Math.max(m.left, drawn.left) : 0, overlap = across > 1 ? Math.min(m.bottom, drawn.bottom) - Math.max(m.top, drawn.top) : 0;
    if (overlap > 1) rough('menu', `the menu covers ${Math.round(overlap)} px of the height of the ${field.role} field's own box`);
    if (result.focused && result.focused !== 'keeforge' && !result.fieldFocused) rough('menu', `focus left the open ${field.role} menu for ${result.focused}`);
    if (result.state?.state !== 'logins') { fail(['empty'].includes(result.state?.state) ? 'match' : 'menu', `the ${field.role} menu shows ${result.state?.state}: ${result.state?.status}`); }
    else {
      const titles = result.state.rows.map(row => row.title);
      match.shown ??= titles; match.site ??= result.state.site;
      const absent = expected.titles.filter(title => !titles.includes(title)), wrong = titles.filter(title => !expected.titles.includes(title));
      if (match.site && match.site !== expected.host) rough('match', `the form is on ${match.site}, not ${expected.host} as entries.json assumes`);
      if (absent.length) fail('match', `not offered: ${absent.join(', ')}`);
      if (wrong.length) fail('match', `offered but belongs to another site: ${wrong.join(', ')}`);
      if (expected.login && titles.includes(expected.login.title)) usable ??= field;
    }
    // Judged before the next field's menu is opened: going there leaves this field, which a person would do too.
    const marked = async () => !invalidAt[targets.indexOf(field)] && await ask(field.frame, 'invalid', field.n);
    result.invalidWhileOpen = await marked();
    await browser.escape(still, field.frame, result.focused === 'keeforge'); await sleep(500);
    result.invalidAfter = await marked();
    if (result.invalidWhileOpen || result.invalidAfter) rough('menu', `opening and closing the menu made the page mark the ${field.role} field invalid`);
    if (await menuFrame()) rough('menu', 'Escape did not close the menu');
  }


  // fill
  if (usable) {
    setStep('fill');
    const login = expected.login, fill = record.steps.fill = { via: usable.role, title: login.title };
    const before = await Promise.all(targets.map(async field => (await ask(field.frame, 'acceptance', field.n))));
    const urlBefore = (await ask(top, 'page'))?.url;
    const buttonsBefore = await buttons();
    for (const field of targets) await ask(field.frame, 'census');
    gate.shut(); await sleep(400);
    if (!gate.stats.shut) throw Error('the network gate did not shut');
    const values = async () => (await Promise.all((await frames()).map(async frame => (await ask(frame, 'values', login) ?? []).map(v => ({ ...v, frame: frame.id }))))).flat();
    const { frame } = await openMenu(usable).catch(() => ({}));
    if (!frame) fail('fill', 'the menu did not open again once offline');
    else {
      await settle();
      const where = await browser.menuEval(frame, rowPosition(login.title)).catch(() => null);
      if (!where) fail('fill', 'the menu lost its row');
      else {
        const errorsAt = Date.now();
        let now = [];
        const filled = () => now.some(v => v.isUsername || v.isPassword);
        for (fill.clicks = 0; fill.clicks < 3 && !filled();) {
          if (!(await menuFrame())) break;
          ++fill.clicks; const t = Date.now();
          await browser.clickMenu(frame, rowSelector(where)).catch(error => { if (error.refusedClick) throw error; });
          for (let i = 0; i < 25 && !filled(); ++i) { now = await values(); if (!filled()) await sleep(60); }
          if (filled()) fill.ms = Date.now() - t;
        }
        await sleep(150); now = await values();
        const judge = list => Object.fromEntries(targets.map(field => { const v = list.find(x => x.frame === field.frame.id && x.n === field.n); return [field.role, !v ? 'empty' : (field.role === 'password' ? v.isPassword : v.isUsername) ? 'right' : 'wrong']; }));
        fill.after = judge(now);
        await sleep(1000); const later = await values(); fill.after1s = judge(later);
        fill.stray = later.filter(v => (v.isUsername || v.isPassword) && !targets.some(f => f.frame.id === v.frame && f.n === v.n)).map(v => ({ n: v.n, type: v.type, visible: v.visible }));
        fill.menuClosed = !(await menuFrame());
        if (!fill.menuClosed) {
          fill.menuAfter = await report(frame).catch(() => null);
          // The menu ignores clicks unless the browser vouches that it is fully visible; ask the browser the same question.
          fill.menuVisible = await browser.menuEval(frame, `new Promise(done => { const v2 = 'isVisible' in IntersectionObserverEntry.prototype; new IntersectionObserver((e, o) => { o.disconnect(); done({ ratio: e.at(-1).intersectionRatio, isVisible: e.at(-1).isVisible }); }, v2 ? { trackVisibility: true, delay: 100 } : {}).observe(document.querySelector('#viewport')); setTimeout(() => done(null), 2000); })`).catch(() => null);
        }
        await shoot('filled');
        const gone = await Promise.all(targets.map(async f => !(await ask(f.frame, 'rect', f.n))));
        targets.forEach((field, i) => {
          if (fill.after[field.role] !== 'right') fail('fill', `the ${field.role} field was ${fill.after[field.role]} after the fill`);
          else if (gone[i]) rough('fill', `the page replaced the ${field.role} field after the fill`);
          else if (fill.after1s[field.role] !== 'right') fail('fill', `the page reset the ${field.role} field within 1 s`);
        });
        // The extension writes one user name and one password, so with both in place any other copy is the page's own.
        if (Object.values(fill.after).includes('wrong') || Object.values(fill.after).includes('empty')) for (const stray of fill.stray) fail('fill', `a login value went into another ${stray.visible ? 'visible' : 'hidden'} ${stray.type} field`);
        if (later.some(v => v.isUsername && v.recased)) rough('page', 'the page changed the letter case of the user name (not the extension)');
        if (fill.clicks > 1) rough('fill', `the row needed ${fill.clicks} clicks`);
        if (!fill.menuClosed) rough('fill', `the menu stayed open after the fill${fill.menuAfter?.status ? `, saying "${fill.menuAfter.status}"` : ''}`);

        // accept
        setStep('accept');
        const accept = record.steps.accept = { fields: [] };
        for (const [i, field] of targets.entries()) {
          const a = await ask(field.frame, 'acceptance', field.n);
          if (!a || a.gone) continue;
          accept.fields.push({ role: field.role, before: before[i], after: a });
          if (a.overlapping.length) fail('accept', `the site's label "${a.overlapping[0]}" is drawn over the filled ${field.role}`);
          if (a.invalid === 'true' && before[i]?.invalid !== 'true') rough('accept', `the page marked the filled ${field.role} invalid`);
          if (a.textRunsUnderButton) rough('accept', `the filled ${field.role} runs under the key button`);
        }
        const buttonsAfter = await buttons();
        for (const field of targets) {
          const a = buttonOf(buttonsBefore, field), b = buttonOf(buttonsAfter, field), shift = a && b ? Math.round(Math.hypot(a.rect.left - b.rect.left, a.rect.top - b.rect.top)) : 0;
          if (shift > 2) { rough('accept', `the ${field.role} button moved ${shift} px once the field was filled`); (accept.arrivals ??= {})[field.role] = await ask(field.frame, 'arrivals', a.rect); }
          if (a && !b) rough('accept', `the ${field.role} button disappeared once the field was filled`);
        }
        const submit = accept.fields.at(-1);
        if (submit?.after.submit?.disabled && targets.every(f => fill.after1s[f.role] === 'right')) fail('accept', `the "${submit.after.submit.text}" button is still disabled`);
        accept.submit = submit ? { before: submit.before?.submit, after: submit.after.submit } : null;
        const events = await ask(usable.frame, 'events');
        if (events?.some(e => e.type === 'submit')) rough('accept', 'the page submitted its form by itself (offline)');
        if ((await ask(top, 'page'))?.url !== urlBefore) rough('accept', 'the page changed its address after the fill (offline)');
        accept.pageErrorsAfterFill = browser.errors.filter(e => e.t >= errorsAt && !/ERR_|NetworkError|Failed to (fetch|load)|net::/.test(e.text)).slice(0, 5);
      }
    }
  }
  record.extensionErrors = browser.errors.filter(browser.isExtensionError).slice(0, 10);
  if (record.extensionErrors.length) rough('page', `${record.extensionErrors.length} page errors name the extension`);
  if (!usable && !record.failures.length) fail('menu', 'no menu could be used');
  const order = ['load', 'detect', 'place', 'menu', 'match', 'fill', 'accept'];
  const first = record.failures.toSorted((a, b) => order.indexOf(a.step) - order.indexOf(b.step))[0];
  return first ? end('fail', first.step, first.reason) : twoStep ? end('partial', null, `only the ${targets[0].role} step can be reached without submitting`) : end('pass', null, null);
}
