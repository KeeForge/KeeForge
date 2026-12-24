// Reads entries.json for the sweep and its mock host.
// The registrable domain without a public-suffix list: two labels, or three under these second-level suffixes.
const SECOND_LEVEL = /^(co|com|org|net|gov|ac|edu)\.[a-z]{2}$/;
export function registrable(host) {
  if (/^[\d.]+$/.test(host) || host === 'localhost') return host;
  const labels = host.toLowerCase().split('.');
  return labels.slice(SECOND_LEVEL.test(labels.slice(-2).join('.')) ? -3 : -2).join('.');
}
const hostOf = url => { try { return new URL(/^[a-z]+:\/\//i.test(url) ? url : 'https://' + url).hostname.replace(/^www\./, ''); } catch { return null; } };

export function sweepEntries({ databases, entries }) {
  const uuids = Object.fromEntries(databases.map(database => [database.name, database.uuid]));
  return entries.map(entry => ({ ...entry, id: entry.uuid, dbId: uuids[entry.db] }));
}
export function matchEntries(entries, origin) {
  const host = hostOf(origin);
  return entries.flatMap(entry => {
    const own = entry.url ? hostOf(entry.url) : null;
    return own && registrable(own) === registrable(host) ? [{ entry, exact: own === host }] : [];
  });
}
// What a site's menu must and may list, and which entry the sweep fills (none when the site expects an empty menu).
export function expectations(site, data) {
  const { host, exact, possible } = data.sites[site.id] ?? {};
  if (!exact) throw Error(`entries.json has nothing for ${site.id}`);
  const titles = [...exact, ...possible], login = data.entries.find(entry => entry.title === titles[0]);
  return { host, exact, possible, titles, login: login ? { title: login.title, username: login.username, password: login.password } : null };
}
