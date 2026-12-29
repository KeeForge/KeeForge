// The sweep's eyes, injected into an isolated world of every frame at document start. It must not share the
// extension's own field rules (src/fill.js): what it finds is the ground truth the extension is judged against.
// The driver hands over closed shadow roots (`addRoot`), which page-level script cannot reach.
function installSweepProbe() {
  if (globalThis.__sweep) return;
  const closed = new Set(), numbers = new WeakMap(), nodes = new Map();
  let ours = null, next = 0;
  const number = node => { if (!numbers.has(node)) { numbers.set(node, ++next); nodes.set(next, node); } return numbers.get(node); };
  const now = () => Math.round(performance.now());
  const rect = node => { const r = node.getBoundingClientRect(); return { left: r.left, top: r.top, right: r.right, bottom: r.bottom, width: r.width, height: r.height }; };
  const round = r => r && Object.fromEntries(Object.entries(r).map(([k, v]) => [k, typeof v === 'number' ? Math.round(v * 10) / 10 : v]));
  const area = (a, b) => Math.max(0, Math.min(a.right, b.right) - Math.max(a.left, b.left)) * Math.max(0, Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top));
  const parentOf = node => node.assignedSlot || node.parentElement || node.getRootNode().host || null;
  const words = text => (text || '').replace(/\s+/g, ' ').trim();
  // The extension's host: zero-sized, top z-index, closed root. The page may restyle it, so the root wins once known.
  const isOurs = node => !!node && (ours ? node === ours.host : node.localName === 'div' && node.style?.zIndex === '2147483647' && node.style.width === '0px' && !node.shadowRoot);
  function roots() {
    const found = [document], seen = new Set(found);
    for (let i = 0; i < found.length; ++i) {
      for (const node of found[i].querySelectorAll('*')) if (node.shadowRoot && !seen.has(node.shadowRoot)) { seen.add(node.shadowRoot); found.push(node.shadowRoot); }
      if (i === found.length - 1) for (const root of closed) if (root.host?.isConnected && root !== ours && !seen.has(root)) { seen.add(root); found.push(root); }
    }
    return found;
  }
  const NOT_TEXT = ['hidden', 'submit', 'button', 'image', 'reset', 'checkbox', 'radio', 'file', 'range', 'color'];
  const shown = node => {
    const r = node.getBoundingClientRect();
    return r.width > 0 && r.height > 0 && r.right + scrollX > 0 && r.bottom + scrollY > 0 && node.checkVisibility({ opacityProperty: true, visibilityProperty: true, contentVisibilityAuto: true });
  };
  // Inside a box closed to nothing (an accordion's next step), a field still has a size of its own.
  const collapsed = input => { for (let node = parentOf(input), i = 0; node && i < 12; node = parentOf(node), ++i) { const r = node.getBoundingClientRect(); if ((r.height < 4 || r.width < 4) && !/visible/.test(getComputedStyle(node).overflow)) return true; } return false; };
  const visibleInput = input => !NOT_TEXT.includes(input.type) && shown(input) && !collapsed(input) && input.getBoundingClientRect().width >= 20 && input.getBoundingClientRect().height >= 8;
  const inputs = () => roots().flatMap(root => [...root.querySelectorAll('input')]);
  function hits(x, y) {
    const out = [];
    for (let root = document; root;) {
      const list = root.elementsFromPoint(x, y).filter(node => !out.includes(node));
      if (!list.length) break;
      out.unshift(...list);
      const top = list[0];
      root = isOurs(top) ? null : top.shadowRoot || [...closed].find(r => r !== ours && r.host === top) || null;
    }
    return out;
  }
  const describe = node => !node ? null : isOurs(node) ? 'keeforge' : `${node.localName}${node.id ? '#' + node.id : ''}${typeof node.className === 'string' && node.className ? '.' + node.className.trim().split(/\s+/).slice(0, 2).join('.') : ''}`.slice(0, 80);
  const related = (input, node) => { for (let n = input; n; n = parentOf(n)) if (n === node) return true; for (let n = node; n; n = parentOf(n)) if (n === input) return true; return false; };
  function labelOf(input) {
    const byId = (input.getAttribute('aria-labelledby') || '').split(/\s+/).filter(Boolean).map(id => input.getRootNode().getElementById?.(id)?.textContent);
    return words([...(input.labels || [])].map(l => l.textContent).concat(byId, input.getAttribute('aria-label')).filter(Boolean).join(' ')).slice(0, 120);
  }
  const formText = input => words([input.form?.id, input.form?.getAttribute('name'), input.form?.getAttribute('action'), input.form?.getAttribute('aria-label'), input.closest('[role=search],search') ? 'search' : ''].join(' '));
  // The words drawn around the field, for a mailing-list box that is named only "email".
  function mailingList(input) {
    let text = '';
    for (let node = parentOf(input); node && node.getBoundingClientRect().height < 420; node = parentOf(node)) text = words(node.innerText).toLowerCase();
    return /newsletter|subscribe|sign up for|get (the )?(top|latest|best)|deals|updates/.test(text) && !/(sign|log) ?in\b|password|continue/.test(text);
  }
  // Why a person may not see a field that style and hit testing call visible; reported for triage.
  function doubts(input) {
    const found = [];
    if (input.tabIndex < 0) found.push('tabindex -1');
    for (let node = input, i = 0; node && i < 12; node = parentOf(node), ++i) {
      const style = getComputedStyle(node);
      if (node.getAttribute('aria-hidden') === 'true') found.push('aria-hidden ' + describe(node));
      if (Number(style.opacity) < 0.2) found.push(`opacity ${style.opacity} ${describe(node)}`);
      if (style.clipPath !== 'none' || (style.maskImage && style.maskImage !== 'none')) found.push('clipped ' + describe(node));
    }
    return found;
  }
  // What a person would call the field, from its rendered label and type. `other` is reported, never hidden.
  function roleOf(input) {
    if (input.type === 'password') return 'password';
    const text = `${labelOf(input)} ${input.placeholder} ${input.name} ${input.id} ${input.autocomplete}`.toLowerCase(), form = formText(input).toLowerCase();
    if (input.type === 'search' || /\bsearch\b|query/.test(text) || /search/.test(form)) return 'search';
    if (/newsletter|subscri|sign up for/.test(text + ' ' + form)) return 'newsletter';
    if (/one.?time|\botp\b|verification code|passcode/.test(text)) return 'code';
    if (/user|e-?mail|phone/.test(text) && mailingList(input)) return 'newsletter';
    if (/user|e-?mail|phone|mobile|account|log.?in|sign.?in|member|identifier|\bid\b/.test(text)) return 'username';
    return 'other';
  }
  // The box a person sees as "the field": the nearest ancestor that draws a border or its own background around it.
  function visualBox(input) {
    const own = rect(input);
    for (let node = input, i = 0; node && i < 6; node = parentOf(node), ++i) {
      const r = node.getBoundingClientRect(), style = getComputedStyle(node);
      if (r.height > own.height * 3 + 20 || r.width > own.width + 160) break;
      const line = ['Top', 'Bottom'].some(side => parseFloat(style[`border${side}Width`]) > 0 && style[`border${side}Style`] !== 'none' && !/, 0\)$|^transparent$/.test(style[`border${side}Color`]));
      if (line || (node !== input && !/, 0\)$|^transparent$/.test(style.backgroundColor)) || style.boxShadow !== 'none') return { ...rect(node), of: describe(node) };
    }
    return { ...own, of: 'input' };
  }
  function hitState(input) {
    const r = input.getBoundingClientRect(), x = r.left + r.width / 3, y = r.top + r.height / 2;
    if (y < 0 || y > innerHeight || x < 0 || x > innerWidth) return 'offscreen';
    const top = hits(x, y).find(node => !isOurs(node));
    if (!top || top === input || related(input, top)) return 'self';
    // The field's own label or icon shares a small wrapper with it; a dialog or banner does not.
    let shared = input; for (let i = 0; shared && i < 6 && !shared.contains(top); ++i) shared = parentOf(shared);
    const c = top.getBoundingClientRect(), near = !!shared && shared.contains(top) && shared.getBoundingClientRect().height <= r.height * 4 + 40 && c.height <= r.height * 2 + 10 && c.width <= r.width + 80 && !top.closest('button,a,img,[role=button],dialog');
    return (near ? 'overlay:' : 'covered:') + describe(top);
  }
  const listInputs = () => inputs().filter(visibleInput).map(input => ({
    n: number(input), role: roleOf(input), type: input.type, name: input.name, htmlId: input.id, autocomplete: input.autocomplete, placeholder: input.placeholder, label: labelOf(input),
    rect: round(rect(input)), box: round(visualBox(input)), hit: hitState(input), doubts: doubts(input), readOnly: input.readOnly, disabled: input.disabled, form: input.form ? number(input.form) : null,
    shadow: input.getRootNode() === document ? null : input.getRootNode().mode, dir: getComputedStyle(input).direction, focused: input.getRootNode().activeElement === input, origin: globalThis.origin
  }));
  const CONTROL = 'button,a[href],[role=button],[onclick],input[type=checkbox],input[type=button],input[type=submit],select';
  const ourButtons = () => ours ? [...ours.querySelectorAll('button')] : [];
  const fieldAt = r => { const x = (r.left + r.right) / 2, y = (r.top + r.bottom) / 2; return inputs().filter(visibleInput).find(input => { const f = input.getBoundingClientRect(); return x >= f.left && x <= f.right && y >= f.top && y <= f.bottom; }); };
  function listButtons() {
    return ourButtons().filter(b => b.style.display !== 'none').map(button => {
      const r = rect(button), field = fieldAt(r), top = hits((r.left + r.right) / 2, (r.top + r.bottom) / 2);
      const result = { rect: round(r), field: field ? number(field) : null, tone: button.dataset.tone, hit: describe(top[0]), clickable: isOurs(top[0]), beneath: describe(top.find(node => !isOurs(node))), overlaps: [] };
      if (!field) return result;
      const f = field.getBoundingClientRect(), box = visualBox(field);
      result.inside = r.left >= f.left - 1 && r.right <= f.right + 1 && r.top >= f.top - 1 && r.bottom <= f.bottom + 1;
      result.gapToBox = Math.round((getComputedStyle(field).direction === 'rtl' ? r.left - box.left : box.right - r.right) * 10) / 10;
      result.offCentre = Math.round(((r.top + r.bottom) / 2 - (box.top + box.bottom) / 2) * 10) / 10;
      // A site control the button is drawn over, or that is drawn so close that the two run together.
      const near = new Set();
      for (let node = parentOf(field), i = 0; node && i < 5; node = parentOf(node), ++i) for (const scope of [node, node.getRootNode()]) if (scope !== document) for (const c of scope.querySelectorAll?.(CONTROL) ?? []) near.add(c);
      for (const c of near) {
        if (!shown(c) || related(field, c)) continue;
        const cr = c.getBoundingClientRect(), hit = area(r, cr);
        if (cr.width > f.width * 0.8 && cr.height > f.height * 1.5) continue;
        if (hit > 4) result.overlaps.push({ control: describe(c), text: words(c.textContent || c.getAttribute('aria-label')).slice(0, 40), rect: round(rect(c)) });
        else if (area(cr, f) > 4 || area(cr, box) > 4) (result.siteControls ??= []).push({ control: describe(c), text: words(c.textContent || c.getAttribute('aria-label')).slice(0, 40), rect: round(rect(c)) });
      }
      return result;
    });
  }
  // Each animation frame for `ms`: does a button vanish, get replaced or move relative to its field, and does the field move?
  function watch(ms) {
    return new Promise(done => {
      const start = performance.now(), last = new Map(), log = new Map(); let frames = 0;
      const step = () => {
        ++frames;
        const buttons = ourButtons().filter(b => b.style.display !== 'none');
        for (const input of inputs().filter(visibleInput)) {
          const n = number(input), f = input.getBoundingClientRect(), before = last.get(n);
          const button = buttons.find(b => { const r = b.getBoundingClientRect(), y = (r.top + r.bottom) / 2; return y >= f.top && y <= f.bottom && r.left >= f.left - 2 && r.right <= f.right + 2; });
          const at = button?.getBoundingClientRect(), state = { button, dx: at ? at.left - f.right : null, dy: at ? at.top - f.top : null, left: f.left, top: f.top };
          const entry = log.get(n) ?? { n, hides: 0, replaced: 0, shifts: 0, maxShift: 0, fieldMoves: 0, everShown: false };
          log.set(n, entry); entry.everShown ||= !!button;
          if (before) {
            if (before.button && !button) ++entry.hides;
            if (before.button && button && before.button !== button) ++entry.replaced;
            if (before.button && button) { const shift = Math.max(Math.abs(before.dx - state.dx), Math.abs(before.dy - state.dy)); if (shift > 1) { ++entry.shifts; entry.maxShift = Math.max(entry.maxShift, Math.round(shift)); } }
            if (Math.abs(before.left - state.left) > 1 || Math.abs(before.top - state.top) > 1) ++entry.fieldMoves;
          }
          last.set(n, state);
        }
        if (performance.now() - start < ms) requestAnimationFrame(step); else done({ frames, fields: [...log.values()] });
      };
      requestAnimationFrame(step);
    });
  }
  // From document start: when each field became visible and when our button first covered part of its trailing half.
  const timings = new Map();
  (function sample(count) {
    if (performance.now() > 45000) return;
    if (count % 3 === 0 && document.documentElement) {
      const list = [...document.querySelectorAll('input')]; if (!list.length && count % 30 === 0) list.push(...inputs());
      for (const input of new Set([...list, ...[...timings.keys()].filter(i => i.isConnected)])) {
        const known = timings.get(input);
        if (known?.button || !visibleInput(input)) continue;
        if (!known) timings.set(input, { field: now() });
        const r = input.getBoundingClientRect(), y = r.top + r.height / 2;
        for (let d = 8; d < Math.min(140, r.width / 2); d += 12) if (isOurs(document.elementFromPoint(r.right - d, y)) || isOurs(document.elementFromPoint(r.left + d, y))) { timings.get(input).button = now(); break; }
      }
    }
    requestAnimationFrame(() => sample(count + 1));
  })(0);
  const events = [];
  const target = event => describe(event.composedPath()[0]?.nodeType === 1 ? event.composedPath()[0] : null) ?? 'window';
  for (const type of ['focus', 'blur', 'submit']) addEventListener(type, event => { if (events.length < 200) events.push({ t: now(), type, target: target(event) }); }, true);
  // The menu's frame loads off screen first; it counts as shown only where a person could see it.
  const onScreen = frame => { const r = frame?.getBoundingClientRect(); return !!r && r.bottom > 0 && r.top < innerHeight; };
  // What a click on the key button does, frame by frame: when the menu is there, and where the field is.
  let trace = null;
  function startTrace(n) {
    const input = nodes.get(n), at = performance.now(), log = trace = [];
    const step = () => {
      if (trace !== log || performance.now() - at > 3000) return;
      const r = input.getBoundingClientRect(), state = { t: Math.round(performance.now() - at), menu: onScreen(ours?.querySelector('iframe')), left: Math.round(r.left * 10) / 10, top: Math.round(r.top * 10) / 10, width: Math.round(r.width * 10) / 10, height: Math.round(r.height * 10) / 10 }, last = log.at(-1);
      if (log.length < 80 && (!last || ['menu', 'left', 'top', 'width', 'height'].some(key => last[key] !== state[key]))) log.push(state);
      requestAnimationFrame(step);
    };
    step(); return true;
  }
  // The site's own text near the field (a floating label), as painted.
  function textNear(input) {
    const found = new Map(), f = input.getBoundingClientRect();
    for (let node = parentOf(input), i = 0; node && i < 5; node = parentOf(node), ++i) {
      if (node.getBoundingClientRect().height > f.height * 4 + 40) break;
      const scopes = node.parentElement ? [node] : [node, node.getRootNode()];
      for (const scope of scopes) if (scope !== document) for (const element of [...scope.querySelectorAll('*')].slice(0, 200)) {
        for (const child of element.childNodes) {
          if (child.nodeType !== 3 || !words(child.data) || found.has(child) || !shown(element) || related(input, element)) continue;
          const range = document.createRange(); range.selectNodeContents(child);
          const r = rect(range);
          // Text kept for screen readers only is clipped to nothing.
          for (let n = element, j = 0; n && j < 4; n = parentOf(n), ++j) { const s = getComputedStyle(n), c = n.getBoundingClientRect(); if (s.clipPath !== 'none' || s.clip !== 'auto' || (s.overflow !== 'visible' && (c.width < 3 || c.height < 3))) r.width = 0; }
          if (r.width > 0 && !/, 0\)$/.test(getComputedStyle(element).color)) found.set(child, { text: words(child.data).slice(0, 60), rect: r });
        }
      }
    }
    return [...found.values()];
  }
  function writtenArea(input) {
    const style = getComputedStyle(input), f = input.getBoundingClientRect(), size = parseFloat(style.fontSize), px = name => parseFloat(style[name]) || 0;
    const context = document.createElement('canvas').getContext('2d'); context.font = `${style.fontWeight} ${style.fontSize} ${style.fontFamily}`;
    const left = f.left + px('borderLeftWidth') + px('paddingLeft'), limit = f.right - px('borderRightWidth') - px('paddingRight');
    const top = f.top + px('borderTopWidth') + px('paddingTop'), bottom = f.bottom - px('borderBottomWidth') - px('paddingBottom'), middle = (top + bottom) / 2;
    // How wide a browser draws password dots cannot be measured, so for a password this is a guess.
    const width = input.type === 'password' ? input.value.length * size * 0.5 : context.measureText(input.value).width;
    return { left, right: Math.min(limit, left + width), top: middle - size * 0.45, bottom: middle + size * 0.45, limit };
  }
  function acceptance(n) {
    const input = nodes.get(n);
    if (!input?.isConnected) return { gone: true };
    const written = writtenArea(input), texts = textNear(input), button = ourButtons().find(b => b.style.display !== 'none' && area(rect(b), rect(input)) > 0);
    const overlaps = texts.filter(({ rect: r }) => input.value && area(r, written) > 0.2 * r.width * r.height && r.width > 4);
    return { labels: texts.map(t => ({ text: t.text, rect: round(t.rect) })).slice(0, 8), overlapping: overlaps.map(t => t.text), textRunsUnderButton: input.type !== 'password' && !!button && area(rect(button), written) > 4, submit: submitControl(input), invalid: input.getAttribute('aria-invalid'), written: round(written) };
  }
  const CAPTCHA = /captcha|arkose|funcaptcha|turnstile|challenges\.cloudflare|datadome|perimeterx|px-cloud/i;
  const SUBMIT = /^(log ?in|sign ?in|continue|next|submit|log ?on|sign ?on|enter)\b/i;
  function submitControl(input) {
    for (let node = parentOf(input), i = 0; node && i < 14; node = parentOf(node), ++i) {
      const scope = node.parentElement ? node : node.getRootNode();
      const list = [...scope.querySelectorAll?.('button,input[type=submit],[role=button]') ?? []].filter(shown);
      const found = list.find(b => SUBMIT.test(words(b.value || b.textContent))) || list.find(b => b.type === 'submit' && b.form && b.form === input.form && !/show|hide|clear|toggle|visib/i.test(b.textContent + (b.getAttribute('aria-label') || '')));
      if (found) { const style = getComputedStyle(found); return { text: words(found.value || found.textContent).slice(0, 40), disabled: !!found.disabled || found.getAttribute('aria-disabled') === 'true', background: style.backgroundColor, opacity: style.opacity, rect: round(rect(found)) }; }
    }
    return null;
  }
  // Clickable by its visible text (exact, then prefix) or selector. The driver refuses one that would submit a form.
  function findControl({ text, selector, pattern }) {
    const list = selector ? roots().flatMap(root => [...root.querySelectorAll(selector)]) : roots().flatMap(root => [...root.querySelectorAll('button,a,[role=button],[role=link],input[type=button],summary,label,[tabindex]')]);
    const usable = list.filter(shown), name = node => words(node.innerText || node.value || node.getAttribute('aria-label')).toLowerCase();
    const wanted = text?.toLowerCase();
    const node = selector ? usable[0] : pattern ? usable.find(n => new RegExp(pattern, 'i').test(name(n))) : usable.find(n => name(n) === wanted) || usable.find(n => name(n).startsWith(wanted));
    if (!node) return null;
    node.scrollIntoView({ block: 'nearest' });
    const button = node.closest('button,input') || node;
    return { rect: round(rect(node)), text: name(node).slice(0, 60), tag: describe(node), submits: !!button.form && (button.type === 'submit' || button.type === 'image') };
  }
  function menuFrame() {
    const frame = ours?.querySelector('iframe');
    if (!frame) return null;
    const r = rect(frame), points = [[0.05, 0.05], [0.95, 0.05], [0.5, 0.5], [0.05, 0.95], [0.95, 0.95]].map(([x, y]) => describe(document.elementFromPoint(r.left + r.width * x, r.top + r.height * y)));
    return { rect: round(r), inViewport: r.left >= 0 && r.top >= 0 && r.right <= innerWidth && r.bottom <= innerHeight, uncovered: points.every(p => p === 'keeforge'), covers: inputs().filter(visibleInput).filter(i => area(rect(i), r) > 20).map(number) };
  }
  // What stands where a key was before it moved: was it in the page, unseen, before the fill, or added by it?
  let known = null;
  const state = node => { const s = getComputedStyle(node); return { shown: shown(node), display: s.display, visibility: s.visibility, opacity: s.opacity, rect: round(rect(node)) }; };
  function arrivals({ left, right, top, bottom }) {
    const node = hits((left + right) / 2, (top + bottom) / 2).find(hit => !isOurs(hit)), out = [];
    for (let at = node; at && out.length < 4 && !inputs().some(input => at.contains(input)); at = parentOf(at)) out.push({ node: describe(at), before: known?.get(at) ?? 'absent', now: state(at) });
    return out;
  }
  globalThis.__sweep = {
    census: () => { known = new Map(roots().flatMap(root => [...root.querySelectorAll('*')]).map(node => [node, state(node)])); return known.size; }, arrivals,
    addRoot(root) {
      if (root.querySelector('style')?.textContent.includes('data-tone=dark')) ours = root; else closed.add(root);
      return true;
    },
    ready: () => ({ ours: !!ours?.host.isConnected, state: document.readyState }),
    listInputs, listButtons, watch, acceptance, findControl, menuFrame,
    startTrace, trace: () => trace ?? [], invalid: n => nodes.get(n)?.getAttribute('aria-invalid') === 'true',
    timings: () => [...timings].map(([input, t]) => ({ n: number(input), ...t })),
    show(n) { const input = nodes.get(n), r = input.getBoundingClientRect(); if (r.top < 0 || r.bottom > innerHeight) input.scrollIntoView({ block: 'center', behavior: 'instant' }); return true; },
    // What each box around the field paints, to explain a menu that does not line up.
    drawing: n => { const out = []; for (let node = nodes.get(n); node && out.length < 7; node = parentOf(node)) { const s = getComputedStyle(node), r = node.getBoundingClientRect(), paint = q => [q.borderTopWidth, q.borderTopColor, q.boxShadow, q.backgroundColor, q.outlineStyle].join(' ').slice(0, 160); out.push({ node: describe(node).slice(0, 40), at: [r.left, r.top, r.width, r.height].map(Math.round), paint: paint(s), before: getComputedStyle(node, '::before').content === 'none' ? null : paint(getComputedStyle(node, '::before')), after: getComputedStyle(node, '::after').content === 'none' ? null : paint(getComputedStyle(node, '::after')), empty: [...node.children].filter(c => !c.children.length && !c.textContent).map(c => describe(c).slice(0, 30) + ' ' + paint(getComputedStyle(c))).slice(0, 4), inputs: node.querySelectorAll('input:not([type=hidden]),select,textarea').length }); } return out; },
    ancestry: n => { const out = []; for (let node = nodes.get(n); node && out.length < 25; node = parentOf(node)) out.push([describe(node).slice(0, 60), node.getAttribute?.('role'), node === nodes.get(n)?.form && 'its form'].filter(Boolean).join(' ')); return out; },
    rect: n => nodes.get(n)?.isConnected ? round(rect(nodes.get(n))) : null,
    clearEvents: () => { events.length = 0; return now(); }, events: () => events,
    // Which fields hold which made-up value. Only comparisons and lengths leave the page.
    values: ({ username, password }) => inputs().filter(i => !NOT_TEXT.slice(1).includes(i.type) && i.value).map(i => ({ n: number(i), type: i.type, visible: visibleInput(i), isUsername: i.value.toLowerCase() === username.toLowerCase(), recased: i.value !== username, isPassword: i.value === password, length: i.value.length })),
    holdsFocus(n) { let node = document.activeElement; while (node?.shadowRoot?.activeElement) node = node.shadowRoot.activeElement; return node === nodes.get(n); },
    focused: () => { let node = document.activeElement; while (node?.shadowRoot?.activeElement) node = node.shadowRoot.activeElement; return isOurs(node) ? 'keeforge' : describe(node); },
    page: () => ({
      url: location.href, title: document.title, text: words(document.body?.innerText).slice(0, 1500), status: performance.getEntriesByType('navigation')[0]?.responseStatus ?? 0, viewport: [innerWidth, innerHeight],
      captcha: [...document.querySelectorAll('iframe')].filter(f => CAPTCHA.test(f.src + f.title + f.id) && shown(f) && f.getBoundingClientRect().height > 40).map(f => (f.src || f.id).split('?')[0].slice(0, 120)),
      captchaInFront: CAPTCHA.test((top => top ? top.id + top.src + top.title : '')(document.elementFromPoint(innerWidth / 2, innerHeight / 2)))
    })
  };
}
export const probeSource = installSweepProbe.toString();
