#!/usr/bin/env node
// Writes TestFixtures/sites-main.kdbx, TestFixtures/sites-hard.kdbx and entries.json from sites.json.
// Needs keepassxc-cli ($KEEPASSXC_CLI, else PATH). Every value is made up and belongs to no account.
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const fixtures = join(here, '../../../TestFixtures');
const cli = process.env.KEEPASSXC_CLI || 'keepassxc-cli';
const databasePassword = 'testpassword123';
const { sites } = JSON.parse(readFileSync(join(here, 'sites.json'), 'utf8'));

// Mirrors SiteMatcher for the hosts used here only: all are under one-label public suffixes.
const hostOf = url => new URL(url).hostname.replace(/^www\./, '');
const domainOf = host => host.split('.').slice(-2).join('.');
function tier(url, host) {
  if (!url) return 'forbidden';
  const stored = hostOf(url), page = host.replace(/^www\./, '');
  return stored === page ? 'exact' : domainOf(stored) === domainOf(page) ? 'possible' : 'forbidden';
}

function stableUUID(name) {
  const bytes = createHash('sha256').update(`keeforge-site-sweep/${name}`).digest().subarray(0, 16);
  bytes[6] = bytes[6] & 0x0f | 0x80;
  bytes[8] = bytes[8] & 0x3f | 0x80;
  return bytes.toString('hex').replace(/^(.{8})(.{4})(.{4})(.{4})(.{12})$/, '$1-$2-$3-$4-$5').toUpperCase();
}

const entry = (db, id, title, url) => ({
  uuid: stableUUID(`${db}/${id}`), db, title, username: `kf-sweep-${id}@example.com`, password: `KfSweep-${id}-not-a-real-password`, url,
});
const site = id => sites.find(s => s.id === id) ?? (() => { throw new Error(`No site ${id}`); })();

const main = sites.map(s => entry('sites-main', s.id, s.name, s.home));
const hard = [
  ...['google', 'amazon', 'facebook', 'reddit', 'instagram'].map(id => entry('sites-hard', `${id}-2`, `${site(id).name} (second account)`, site(id).home)),
  // Sites whose saved home page names another domain than a login step: the entry that does match there.
  ...sites.flatMap(s => {
    const host = [s.loginHost, ...(s.laterHosts ?? [])].find(h => tier(s.home, h) === 'forbidden');
    return host ? [entry('sites-hard', `${s.id}-login`, `${s.name} (login host)`, `https://${host}`)] : [];
  }),
  entry('sites-hard', 'reddit-old', 'Reddit (sibling subdomain)', 'https://old.reddit.com'),
  entry('sites-hard', 'instagram-no-url', 'Instagram (title only)', ''),
  entry('sites-hard', 'reddit-suffix', 'Reddit (look-alike suffix)', 'https://reddit.com.example.net'),
  entry('sites-hard', 'reddit-prefix', 'Reddit (look-alike prefix)', 'https://notreddit.com'),
  entry('sites-hard', 'instagram-suffix', 'Instagram (look-alike suffix)', 'https://www.instagram.com.example.net'),
  entry('sites-hard', 'google-path', 'Google (look-alike path)', 'https://example.net/accounts.google.com'),
];
const entries = [...main, ...hard];
for (const key of ['title', 'uuid']) if (new Set(entries.map(e => e[key])).size !== entries.length) throw new Error(`Duplicate ${key}`);

function expected(host) {
  const result = { host, exact: [], possible: [], forbidden: [] };
  for (const e of entries) result[tier(e.url, host)].push(e.title);
  return result;
}

const escape = text => text.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
const field = (key, value) => `<String><Key>${key}</Key><Value${key === 'Password' ? ' ProtectInMemory="True"' : ''}>${escape(value)}</Value></String>`;
const base64 = uuid => Buffer.from(uuid.replaceAll('-', ''), 'hex').toString('base64');
// KeePassXC writes KDBX 3.1, which KeeForge opens read-only, unless the group holds custom data.
const xml = (name, rows) => `<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<KeePassFile><Meta><Generator>KeeForge site sweep</Generator><DatabaseName>${name}</DatabaseName></Meta><Root><Group><UUID>${base64(stableUUID(name))}</UUID><Name>${name}</Name><CustomData><Item><Key>KeeForgeSiteSweep</Key><Value>1</Value></Item></CustomData>
${rows.map(e => `<Entry><UUID>${base64(e.uuid)}</UUID>${field('Title', e.title)}${field('UserName', e.username)}${field('Password', e.password)}${field('URL', e.url)}${field('Notes', '')}</Entry>`).join('\n')}
</Group></Root></KeePassFile>
`;

const work = mkdtempSync(join(tmpdir(), 'kf-site-sweep-'));
try {
  const run = (args, input) => execFileSync(cli, args, { input, encoding: 'utf8', stdio: ['pipe', 'pipe', 'inherit'] });
  for (const [name, rows] of [['sites-main', main], ['sites-hard', hard]]) {
    const source = join(work, `${name}.xml`), database = join(work, `${name}.kdbx`);
    writeFileSync(source, xml(name, rows));
    run(['import', '-q', '-p', source, database], `${databasePassword}\n${databasePassword}\n`);
    const listed = run(['ls', '-q', '-f', database], `${databasePassword}\n`).split('\n').filter(Boolean).sort();
    if (JSON.stringify(listed) !== JSON.stringify(rows.map(e => e.title).sort())) throw new Error(`${name}: listed titles differ:\n${listed.join('\n')}`);
    if (readFileSync(database).readUInt16LE(10) !== 4) throw new Error(`${name}: not KDBX 4`);
    copyFileSync(database, join(fixtures, `${name}.kdbx`));
    console.log(`${name}.kdbx: ${rows.length} entries, listing verified`);
  }
} finally {
  rmSync(work, { recursive: true, force: true });
}

const lines = rows => rows.map(row => `    ${row}`).join(',\n');
writeFileSync(join(here, 'entries.json'), `{
  "databases": ${JSON.stringify(['sites-main', 'sites-hard'].map(name => ({ name, uuid: stableUUID(name), file: `TestFixtures/${name}.kdbx` })))},
  "entries": [
${lines(entries.map(e => JSON.stringify(e)))}
  ],
  "sites": {
${lines(sites.map(s => `${JSON.stringify(s.id)}: ${JSON.stringify({ ...expected(s.loginHost), ...(s.laterHosts ? { later: s.laterHosts.map(expected) } : {}) })}`))}
  }
}
`);
