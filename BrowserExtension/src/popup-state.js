import { localHTTP } from './protocol.js';
export function groupsFor(entries) {
  const multiple = new Set(entries.map(e => e.db)).size > 1;
  const groups = [];
  for (const exact of [true, false]) {
    const section = entries.filter(e => e.exact === exact);
    const databases = [...new Set(section.map(e => e.db))].sort((a, b) => section.find(e => e.db === a).dbName.localeCompare(section.find(e => e.db === b).dbName));
    for (const db of databases) groups.push({ exact, name: multiple ? section.find(e => e.db === db).dbName : null, entries: section.filter(e => e.db === db) });
  }
  return groups;
}
export class PopupState {
  constructor(send) { this.send = send; this.state = 'loading'; this.entries = []; this.selected = 0; this.target = null; this.asking = null; this.skipAsk = false; }
  get unencrypted() { return localHTTP(this.target?.origin); }
  reply(reply) {
    this.entries = []; this.selected = 0; this.error = null; this.asking = null;
    if (reply.state) { this.state = reply.state; this.error = reply.reason; }
    else if (reply.ok === false) { this.state = reply.error === 'locked' ? 'locked' : 'error'; this.error = reply.error; }
    else if (Array.isArray(reply.entries)) {
      this.entries = groupsFor(reply.entries).flatMap(group => group.entries);
      this.state = this.entries.length ? 'matches' : reply.locked > 0 ? 'locked' : 'empty';
    } else { this.state = 'error'; this.error = 'unavailable'; }
  }
  async load() {
    this.target = null; this.entries = []; this.state = 'loading';
    this.reply(await this.send({ type: 'getState', reconnect: true }));
    if (this.state !== 'ready') return;
    // A worker restart can invalidate selection between these two requests.
    for (let attempt = 0; attempt < 2; ++attempt) {
      const target = await this.send({ type: 'getTarget' });
      if (target.ok === false) { this.reply(target); return; }
      const reply = await this.send({ type: 'getMatches', tabId: target.tabId, frameId: target.frameId, token: target.token });
      if (reply.error === 'target-required' && attempt === 0) continue;
      this.target = reply.ok === false ? null : target;
      this.reply(reply); return;
    }
  }
  move(key) {
    if (this.state !== 'matches' || !this.entries.length) return;
    if (key === 'ArrowDown') this.selected = (this.selected + 1) % this.entries.length;
    if (key === 'ArrowUp') this.selected = (this.selected + this.entries.length - 1) % this.entries.length;
  }
  // Filling a local HTTP page waits in the `ask` state until the user confirms this one fill, unless they chose not to be asked again.
  async confirm() {
    if (this.state !== 'ask') return false;
    const { index, totp } = this.asking;
    this.cancel();
    return this.fill(index, totp, true);
  }
  cancel() { if (this.state === 'ask') { this.asking = null; this.state = 'matches'; } }
  async fill(index = this.selected, totp = false, confirmed = false) {
    if (this.state !== 'matches') return false;
    const entry = this.entries[index];
    if (!entry || !this.target || (totp && !entry.hasTotp)) return false;
    if (this.unencrypted && !confirmed && !this.skipAsk) { this.selected = index; this.asking = { index, totp, title: entry.title }; this.state = 'ask'; return false; }
    const request = { type: 'fill', tabId: this.target.tabId, frameId: this.target.frameId, token: this.target.token, entry: entry.entry, db: entry.db, ...(totp ? { totp: true } : {}), ...(this.unencrypted ? { unencrypted: true } : {}) };
    this.state = 'confirm';
    try {
      const reply = await this.send(request);
      if (reply.ok === true) { this.entries = []; this.target = null; this.selected = 0; this.state = 'done'; return true; }
      this.reply(reply);
      if (reply.error === 'target-required') await this.load();
    } catch { this.reply({ ok: false, error: 'unavailable' }); }
    return false;
  }
}
