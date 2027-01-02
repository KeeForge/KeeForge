import { PopupState } from './popup-state.js';
import { loginRow, renderGroups } from './rows.js';
import { message, reason, localizePage } from './i18n.js';
localizePage();
const send = request => chrome.runtime.sendMessage(request);
const model = new PopupState(send);
// Kept in the extension's own localStorage: the manifest has no `storage` permission.
const SKIP_ASK = 'skipLocalQuestion';
model.skipAsk = localStorage.getItem(SKIP_ASK) === 'true';
function setSkipAsk(skip) {
  model.skipAsk = skip;
  if (skip) localStorage.setItem(SKIP_ASK, 'true'); else localStorage.removeItem(SKIP_ASK);
}
function skipAskBox(onChange) {
  const label = document.createElement('label'), box = document.createElement('input'), text = document.createElement('span');
  label.className = 'skip-ask'; box.type = 'checkbox'; box.checked = model.skipAsk; text.textContent = message('dontAskLocal'); label.append(box, text);
  // Nor may the second click of a double-click on a login tick it.
  label.addEventListener('click', event => { if (event.detail > 1) event.preventDefault(); });
  if (onChange) box.addEventListener('change', () => onChange(box.checked));
  return { label, box };
}
const status = document.querySelector('#status'), content = document.querySelector('#content'), site = document.querySelector('#site');
function button(label, action) {
  const node = document.createElement('button'); node.className = 'kf-primary'; node.type = 'button'; node.textContent = label;
  // The second click of a double-click on a login must not press the button that replaced it.
  node.addEventListener('click', event => { if (!(event?.detail > 1)) void action(); }); return node;
}
async function action(type, fields = {}) {
  try {
    const reply = await send({ type, ...fields });
    if (reply.ok === false) { model.reply(reply); render(); }
    else if (type === 'launchApp') await load();
    else window.close();
  } catch { model.reply({ ok: false, error: 'unavailable' }); render(); }
}
async function finish(pending) {
  render();
  if (await pending) window.close(); else if (model.state !== 'ask') render();
}
const fill = (index, totp = false) => finish(model.fill(index, totp));
// Cancel has the focus, so a second Enter goes back to the list.
function askUnencrypted() {
  const detail = document.createElement('p'); detail.id = 'ask-detail'; detail.textContent = message('unencryptedDetail', [model.asking.title]);
  const cancel = button(message('cancel'), () => { model.cancel(); render(); content.querySelector(`[data-index="${model.selected}"]`)?.focus(); });
  cancel.setAttribute('aria-describedby', 'status ask-detail');
  const { label, box } = skipAskBox();
  const proceed = button(message('fillAnyway'), () => { if (box.checked) setSkipAsk(true); return finish(model.confirm()); }); proceed.className = 'kf-secondary';
  const buttons = document.createElement('div'); buttons.className = 'ask-buttons'; buttons.append(cancel, proceed);
  content.append(detail, label, buttons); cancel.focus();
}
function render() {
  content.replaceChildren(); status.textContent = '';
  const host = model.target ? new URL(model.target.origin).host : '';
  site.textContent = host; site.title = host;
  const secure = document.querySelector('#secure');
  secure.hidden = !model.unencrypted && !model.target?.origin.startsWith('https:'); secure.className = `kf-icon glyph-${model.unencrypted ? 'alert' : 'lock'}`;
  document.querySelector('#unencrypted').hidden = !model.unencrypted;
  document.querySelector('#frame').hidden = !model.target || model.target.frameId === 0;
  const state = model.state;
  status.textContent = message({ loading: 'loading', 'host-missing': 'hostMissing', 'app-unavailable': 'appUnavailable', unpaired: 'notPaired', pairing: 'pairBusy', locked: 'locked', confirm: 'confirm', empty: 'noLogins', done: 'filled', ask: 'unencryptedTitle' }[state] || 'loading', state === 'empty' && model.target ? new URL(model.target.origin).host : undefined);
  if (state === 'error') status.textContent = reason(model.error);
  document.querySelector('#state').hidden = state === 'matches';
  const glyph = document.querySelector('#state-icon');
  const glyphs = { locked: 'lock', empty: 'key', done: 'check', 'app-unavailable': 'power', unpaired: 'link', pairing: 'link' };
  glyph.className = ['loading', 'confirm'].includes(state) ? 'kf-waiting' : `kf-icon kf-state-icon glyph-${glyphs[state] || (state === 'error' && ['bad-origin', 'no-fields'].includes(model.error) ? 'page' : 'alert')}`;
  if (['app-unavailable', 'empty'].includes(state)) content.append(button(message('openApp'), () => action('launchApp')));
  if (state === 'unpaired') content.append(button(message('pair'), async () => { await chrome.tabs.create({ url: chrome.runtime.getURL('pair.html') }); window.close(); }));
  if (state === 'locked') content.append(button(message('unlock'), () => action('unlock')));
  if (['error', 'host-missing'].includes(state)) content.append(button(message('tryAgain'), load));
  if (state === 'ask') askUnencrypted();
  if (state !== 'matches') return;
  status.textContent = '';
  let index = 0;
  renderGroups(content, model.entries, entry => {
    const current = index++;
    const { row, login, code, reveal } = loginRow(entry);
    row.dataset.selected = String(current === model.selected); login.dataset.index = current;
    login.addEventListener('click', () => void fill(current));
    login.addEventListener('focus', () => {
      model.selected = current;
      for (const item of content.querySelectorAll('.kf-row')) item.dataset.selected = String(item === row);
    });
    code?.addEventListener('click', () => void fill(current, true));
    reveal.addEventListener('click', () => void action('reveal', { entry: entry.entry, db: entry.db }));
    return row;
  });
  // The way back: clearing the box brings the question back from the next fill on.
  if (model.unencrypted && model.skipAsk) content.append(skipAskBox(setSkipAsk).label);
}
document.addEventListener('keydown', event => {
  if (model.state !== 'matches') return;
  if (['ArrowDown', 'ArrowUp'].includes(event.key)) {
    event.preventDefault(); model.move(event.key); content.querySelector(`[data-index="${model.selected}"]`)?.focus();
  } else if (event.key === 'Enter' && (event.target === document.body || event.target === document.documentElement)) { event.preventDefault(); void fill(); }
});
async function load() {
  try {
    model.state = 'loading'; model.entries = []; model.target = null; site.textContent = ''; render();
    await model.load();
    render();
  } catch { model.reply({ ok: false, error: 'bad-origin' }); render(); }
}
render(); void load();
