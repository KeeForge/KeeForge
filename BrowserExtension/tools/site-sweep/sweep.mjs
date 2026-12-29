#!/usr/bin/env node
// Runs the shipped extension against live login pages (docs/specs/2026-12-22-extension-site-sweep.md).
//   sweep.mjs --browser chrome|firefox|brave --out <dir> [--sites a,b] [--host <native host>] [--serve]
//             [--window] [--extension <dir>] [--sites-file <sites.json>] [--entries <entries.json>] [--deadline <seconds, default 120>]
// --window opens ordinary browser windows instead of headless ones, which many sites refuse outright.
// It needs build/chrome and build/firefox (tools/build.sh), or a folder like build/ given with --extension. Pairing happens once, in a template profile; each visit then
// runs in its own copy of it, in a fresh browser behind its own network gate, and the browser is killed offline.
// Without --host a mock answers (sweep-host.mjs) and pairing needs nobody. With --host the pairing code is emitted as
// {"event":"pairing-code"} and someone presses Allow in the app; entries.json must then describe its open databases.
// --serve reads one JSON command per stdin line, like e2e-browser.mjs: start, pair (gives the code), waitPaired {timeout},
// runSite {site}, quit (`id` is the command's own number, echoed in its reply). <out> gets results.jsonl (appended) and <browser>-<site>-<loaded|menu|filled>.png.
// Exit codes: 0 when every site ran, whatever the verdicts; 1 on a harness error; 2 on bad arguments.
import { accessSync, constants } from 'node:fs';
import { appendFile, chmod, cp, mkdir, mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { root, sleep } from '../chrome-cdp.mjs';
import { option, emit, need, PAIRING_CODE, PAIRING_STATE, serveCommands } from '../e2e-driver.mjs';
import { openGate } from './gate.mjs';
import { newRecord, visit } from './site-run.mjs';
import { expectations } from './entries.mjs';

const here = fileURLToPath(new URL('.', import.meta.url)), kind = option('--browser'), realHost = option('--host'), inWindow = process.argv.includes('--window');
const usage = why => { process.stderr.write(`${why}\nusage: sweep.mjs --browser chrome|firefox|brave --out <dir> [--sites a,b] [--host <path>] [--serve]\n`); process.exit(2); };
if (!['chrome', 'firefox', 'brave'].includes(kind)) usage('--browser is missing');
if (!option('--out')) usage('--out is missing');
if (realHost) try { accessSync(realHost, constants.X_OK); } catch { usage(`host not executable: ${realHost}`); }
const out = resolve(option('--out')), deadline = Number(option('--deadline') ?? 120) * 1000;
const entriesFile = resolve(option('--entries') ?? join(here, 'entries.json'));
const { sites } = JSON.parse(await readFile(option('--sites-file') ?? join(here, 'sites.json'), 'utf8')), entries = JSON.parse(await readFile(entriesFile, 'utf8'));
const builds = resolve(option('--extension') ?? join(root, 'build'));
const driver = await import(`./sweep-${kind}.mjs`);
let work, pairing, paired = false, active = null;

async function start() {
  await mkdir(out, { recursive: true });
  work = await mkdtemp(join(tmpdir(), `keeforge-sweep-${kind}-`));
  let host = realHost && resolve(realHost);
  if (!host) {
    host = join(work, 'host.sh');
    await mkdir(join(work, 'control'));
    // The browser starts the host with a bare PATH, so node is named in full.
    await writeFile(host, `#!/bin/sh\nexec '${process.execPath}' '${join(here, 'sweep-host.mjs')}' --control '${join(work, 'control')}' --entries '${entriesFile}'\n`); await chmod(host, 0o755);
  }
  await driver.prepare(work, host, builds);
  return { work, sites: sites.length };
}
async function launch(profile) {
  const gate = await openGate();
  try { return { gate, browser: await driver.launch({ work, profile, port: gate.port, window: inWindow, builds }) }; } catch (error) { gate.close(); throw error; }
}
async function pair() {
  need(work, 'start');
  const run = active = await launch(join(work, 'template'));
  const evaluate = await run.browser.openPair();
  pairing = { ...run, evaluate };
  for (let i = 0; i < 100; ++i) { const shown = await evaluate(PAIRING_CODE).catch(() => null); if (shown) return { code: shown.code.replace(' ', ''), browserLabel: shown.browser }; const state = await evaluate(PAIRING_STATE).catch(() => null); if (state?.icon.includes('glyph-check')) return { code: null }; if (state?.open) throw Error(`pairing failed: ${state.status}`); await sleep(100); }
  throw Error('no pairing code');
}
async function waitPaired({ timeout = 120 } = {}) {
  need(pairing, 'pair');
  for (const until = Date.now() + timeout * 1000; Date.now() < until; await sleep(250)) {
    const state = await pairing.evaluate(PAIRING_STATE);
    if (state.icon.includes('glyph-check')) {
      await sleep(500); await pairing.browser.quit(); pairing.gate.close();
      const version = pairing.browser.version;
      pairing = active = null; paired = true;
      return { paired: true, version };
    }
    if (state.open) throw Error(`pairing failed: ${state.status}`);
  }
  throw Error(`not paired within ${timeout} s`);
}
// A visit that hangs is killed at the deadline, so nothing it started outlives it.
async function attempt(site, record) {
  const profile = join(work, `visit-${site.id}`);
  let step = 'load', timer, run;
  try {
    await cp(join(work, 'template'), profile, { recursive: true }); await driver.cleanProfile(profile);
    run = active = await launch(profile);
    record.version = run.browser.version;
    const shoot = async name => { try { await writeFile(join(out, `${kind}-${site.id}-${name}.png`), await run.browser.screenshot()); } catch (error) { record.rough.push({ step, what: `no ${name} screenshot: ${error.message}` }); } };
    const work_ = visit({ site, browser: run.browser, gate: run.gate, expected: expectations(site, entries), record, shoot, setStep: name => { step = name; } });
    work_.catch(() => {});
    await Promise.race([work_, new Promise((_, reject) => { timer = setTimeout(() => reject(Object.assign(Error(`no result within ${deadline / 1000} s`), { timedOut: true })), deadline); })]);
    return false;
  } catch (error) {
    const timedOut = error.timedOut || /^timeout/.test(error.message);
    Object.assign(record, { verdict: step === 'load' ? 'no-form' : 'fail', failedStep: step, reason: `${timedOut ? 'timed out' : 'harness error'}: ${error.message}`, ...(timedOut ? {} : { harnessError: true }) });
    return timedOut || !run; // A browser that never started says nothing about the site.
  } finally {
    clearTimeout(timer);
    if (run) record.network = { ...run.gate.stats };
    run?.gate.shut(); await run?.browser.kill().catch(() => {}); run?.gate.close(); active = null;
    await rm(profile, { recursive: true, force: true, maxRetries: 5 }).catch(() => {});
  }
}
async function runSite({ site: id }) {
  if (!paired) throw Error('pair first');
  const site = sites.find(s => s.id === id); if (!site) throw Error(`unknown site ${id}`);
  const started = new Date();
  let record;
  for (const number of [1, 2]) { record = newRecord(site, kind); record.attempts = number; if (!(await attempt(site, record))) break; }
  Object.assign(record, { startedAt: started.toISOString(), seconds: Math.round((Date.now() - started) / 100) / 10, host: realHost ? 'app' : 'mock', window: inWindow });
  await appendFile(join(out, 'results.jsonl'), JSON.stringify(record) + '\n');
  return { site: id, browser: kind, verdict: record.verdict, failedStep: record.failedStep, reason: record.reason, failures: record.failures, rough: record.rough };
}
async function quit() {
  const run = active; active = null;
  if (run) { run.gate.shut(); await run.browser.kill().catch(() => {}); }
  await driver.restore();
  if (work) await rm(work, { recursive: true, force: true, maxRetries: 5 }).catch(() => {});
  work = null;
}

if (process.argv.includes('--serve')) serveCommands({ start, pair, waitPaired, runSite }, quit, () => '');
else {
  for (const signal of ['SIGTERM', 'SIGINT', 'SIGHUP']) process.on(signal, async () => { await quit(); process.exit(1); });
  let code = 0;
  try {
    const chosen = option('--sites')?.split(',') ?? sites.map(site => site.id);
    for (const id of chosen) if (!sites.some(site => site.id === id)) throw Error(`unknown site ${id}`);
    await start();
    const { code: shown } = await pair();
    if (shown) emit({ event: 'pairing-code', code: shown });
    emit({ event: 'paired', ...(await waitPaired()) });
    for (const id of chosen) emit({ event: 'site', ...(await runSite({ site: id })) });
  } catch (error) { code = 1; emit({ event: 'error', message: error.message }); }
  await quit();
  process.exit(code);
}
