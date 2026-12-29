#!/usr/bin/env node
// The check, before each release, of the extension on the fixed list of popular sites (sites.json), the same list for every browser.
//   check.mjs --out <new dir> --reference <builds> [--extension <builds>] [--browsers chrome,firefox,brave] [--sites a,b]
//             [--previous <report.json>] [--candidate-name <text>] [--reference-name <text>] [--headless] [--all]
// <builds> is a folder with chrome/ and firefox/ as tools/build.sh makes them. The reference is an extension known to work,
// so that a failure it shares is the site's change and not a regression (triage.mjs). Sites listed as `unchecked` for a
// browser in sites.json are not visited there, except with --all.
// Exit codes: 0 nothing to report, 3 the report needs attention, 1 the check itself broke, 2 bad arguments.
import { spawn } from 'node:child_process';
import { existsSync } from 'node:fs';
import { mkdir, readFile, writeFile } from 'node:fs/promises';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { option } from '../e2e-driver.mjs';
import { failing, markdown, summarize, triage } from './triage.mjs';

const here = fileURLToPath(new URL('.', import.meta.url)), flag = name => process.argv.includes(name);
const usage = why => { process.stderr.write(why + '\n'); process.exit(2); };
if (!option('--out') || !option('--reference')) usage('--out and --reference are needed');
const out = resolve(option('--out')), builds = { candidate: resolve(option('--extension') ?? join(here, '../../build')), reference: resolve(option('--reference')) };
for (const [name, dir] of Object.entries(builds)) for (const browser of ['chrome', 'firefox']) if (!existsSync(join(dir, browser, 'manifest.json'))) usage(`the ${name} has no ${browser} build: ${dir}`);
if (existsSync(out)) usage(`${out} exists`);
const { sites } = JSON.parse(await readFile(join(here, 'sites.json'), 'utf8')), browsers = (option('--browsers') ?? 'chrome,firefox').split(',');
const chosen = option('--sites')?.split(',') ?? sites.map(site => site.id);
for (const id of chosen) if (!sites.some(site => site.id === id)) usage(`unknown site ${id}`);
const uncheckable = (id, browser) => { const { unchecked } = sites.find(site => site.id === id); return unchecked?.all ?? unchecked?.[browser]; };
const previous = option('--previous') && existsSync(option('--previous')) ? JSON.parse(await readFile(option('--previous'), 'utf8')).results : {};

// One pass of the sweep over `ids`; resolves to its records by site. A browser that dies leaves the rest without a record.
const running = new Set();
async function sweep(browser, ids, build, dir) {
  if (!ids.length) return {};
  await mkdir(dir, { recursive: true });
  const child = spawn(process.execPath, [join(here, 'sweep.mjs'), '--browser', browser, '--out', dir, '--extension', build, '--sites', ids.join(','), ...(flag('--headless') ? [] : ['--window'])], { stdio: ['ignore', 'pipe', 'pipe'] });
  running.add(child);
  let output = '';
  for (const stream of [child.stdout, child.stderr]) stream.on('data', chunk => { output += chunk; process.stderr.write(chunk); });
  await new Promise(done => child.once('close', done));
  running.delete(child);
  await writeFile(join(dir, 'sweep.log'), output);
  const lines = existsSync(join(dir, 'results.jsonl')) ? (await readFile(join(dir, 'results.jsonl'), 'utf8')).split('\n').filter(Boolean) : [];
  return Object.fromEntries(lines.map(line => JSON.parse(line)).map(record => [record.site, record]));
}
for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(signal, () => { for (const child of running) child.kill('SIGTERM'); process.exitCode = 1; });

const versions = {}, skipped = {}, results = {};
async function checkBrowser(browser, index) {
  const visited = chosen.filter(id => flag('--all') || !uncheckable(id, browser));
  skipped[browser] = chosen.filter(id => !visited.includes(id));
  // Each browser starts elsewhere in the list, so that a site is not visited by all of them at once.
  const start = Math.floor(index * visited.length / browsers.length), order = [...visited.slice(start), ...visited.slice(0, start)], dir = join(out, browser);
  const first = await sweep(browser, order, builds.candidate, join(dir, 'first'));
  versions[browser] = Object.values(first).find(record => record.version)?.version ?? browser;
  const failed = order.filter(id => failing(first[id])), again = await sweep(browser, failed, builds.candidate, join(dir, 'again'));
  const reference = await sweep(browser, failed.filter(id => failing(again[id])), builds.reference, join(dir, 'reference'));
  results[browser] = Object.fromEntries(visited.map(id => [id, triage({ first: first[id], again: again[id], reference: reference[id] })]));
}
await mkdir(out, { recursive: true });
await Promise.all(browsers.map(checkBrowser));
if (process.exitCode) process.exit();
const about = { at: new Date().toISOString(), candidate: option('--candidate-name') ?? builds.candidate, reference: option('--reference-name') ?? builds.reference, versions, skipped, names: Object.fromEntries(sites.map(site => [site.id, site.name])) };
const summary = summarize(results, previous), text = markdown(about, summary);
await writeFile(join(out, 'report.json'), JSON.stringify({ ...about, ...summary, results }, null, 2) + '\n');
await writeFile(join(out, 'report.md'), text);
process.stdout.write(text);
process.exit(summary.attention ? 3 : 0);
