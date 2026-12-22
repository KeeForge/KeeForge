// Shared by the end-to-end browser drivers, e2e-browser.mjs (Chromium over CDP) and e2e-firefox.mjs (WebDriver BiDi):
// one JSON command per stdin line, one JSON object per stdout line, and what does not depend on the browser's protocol.
// Passwords never leave the driver: `fieldReport` gives a password input's length and SHA-256.
import { spawn } from 'node:child_process';
import { accessSync, constants } from 'node:fs';
import { createInterface } from 'node:readline';
import { createHash } from 'node:crypto';
import { userInfo } from 'node:os';

const args = process.argv.slice(2);
export const option = name => { const index = args.indexOf(name); return index >= 0 ? args[index + 1] : undefined; };
export const account = userInfo();
// Only what a browser started from the Dock would pass on to the host it launches.
export const browserEnvironment = {
  PATH: '/usr/bin:/bin:/usr/sbin:/sbin', HOME: account.homedir, USER: account.username, LOGNAME: account.username,
  SHELL: account.shell ?? '/bin/zsh', LANG: process.env.LANG ?? 'en_US.UTF-8'
};

export function hostArgument(script) {
  const path = option('--host');
  if (!path) { process.stderr.write(`usage: ${script} --host <path> [--browser <path>] [--domain <name>]\n`); process.exit(2); }
  try { accessSync(path, constants.X_OK); } catch { process.stderr.write(`host not executable: ${path}\n`); process.exit(2); }
  return path;
}

export const emit = object => process.stdout.write(JSON.stringify(object) + '\n');
export const note = text => emit({ event: 'note', text: String(text).trim() });
export const need = (value, what) => { if (!value) throw Error(`${what} first`); return value; };
export const browserMissing = (kind, searched) => Object.assign(Error(`browser-missing: no ${kind}; searched ${searched.join(', ')}`), { code: 'browser-missing' });
// A menu click within 300 ms of the menu becoming visible or re-rendering is refused by design, so let it settle.
export const settle = () => new Promise(done => setTimeout(done, 1200));

// Evaluated in the menu frame.
export const MENU_SNAPSHOT = `(() => {
  const icon = document.querySelector('#state-icon').className, stateHidden = document.querySelector('#state').hidden;
  const rows = [...document.querySelectorAll('.kf-row')].map(row => ({ title: row.querySelector('.kf-title')?.textContent ?? '', username: row.querySelector('.kf-username')?.textContent ?? '', code: !!row.querySelector('.kf-code') }));
  return { icon, stateHidden, rows, status: document.querySelector('#status').textContent, site: document.querySelector('#site').textContent,
    actions: [...document.querySelectorAll('#content > button')].map(b => b.textContent), suggest: !!document.querySelector('.kf-suggest') };
})()`;
const GLYPH_STATES = { lock: 'locked', link: 'unpaired', power: 'app-unavailable', key: 'empty', alert: 'error', page: 'error' };
export function menuReport({ icon, stateHidden, ...shown }) {
  const glyph = icon.match(/glyph-(\w+)/)?.[1];
  const state = shown.rows.length && stateHidden ? 'logins' : icon.includes('kf-waiting') ? 'loading' : GLYPH_STATES[glyph] ?? 'unknown';
  return { open: true, state, ...shown };
}
// Rows are grouped into lists; finds [list, row], both 1-based, of the login titled `title`.
export const rowPosition = title => `(() => { const lists = [...document.querySelectorAll('#content > ul')];
  for (const [l, list] of lists.entries()) { const r = [...list.children].findIndex(row => row.querySelector('.kf-title')?.textContent === ${JSON.stringify(title)}); if (r >= 0) return [l + 1, r + 1]; }
  return null; })()`;
export const rowSelector = ([list, row]) => `#content > ul:nth-of-type(${list}) > li:nth-child(${row}) .login`;
export const PAIRING_CODE = `(() => { const code = document.querySelector('#code').textContent; return /^\\d{3} \\d{3}$/.test(code) && { code, browser: document.querySelector('#browser').textContent }; })()`;
export const PAIRING_STATE = `({ status: document.querySelector('#status').textContent, icon: document.querySelector('#state-icon').className, open: !document.querySelector('#open').hidden })`;

export const PAGE_INPUTS = `[...document.querySelectorAll('input')].map(i => ({ id: i.id, type: i.type, value: i.value }))`;
export const CLEAR_INPUTS = `(document.querySelectorAll('input').forEach(i => { i.value = ''; }), true)`;
const digest = value => createHash('sha256').update(value).digest('hex');
export const fieldReport = inputs => ({ fields: Object.fromEntries(inputs.map(({ id, type, value }) => [id, type === 'password' ? { type, length: value.length, sha256: digest(value) } : { type, value }])) });

export async function waitForMenu(menuState, { state, title, suggest, timeout = 15 }) {
  let last;
  for (const deadline = Date.now() + timeout * 1000; Date.now() < deadline; await new Promise(done => setTimeout(done, 200))) {
    last = await menuState();
    if ((!state || last.state === state) && (!title || last.rows?.some(row => row.title === title)) && (!suggest || last.suggest)) return last;
  }
  throw Error(`menu not ${state ?? 'ready'}${title ? ` with ${title}` : ''}${suggest ? ' offering a password' : ''} within ${timeout} s: ${JSON.stringify(last)}`);
}

// A host started the way the browser starts it, before any browser runs: proves the host and app answer.
export async function probeHost(hostPath, hostArguments, { timeout = 10 }) {
  const started = performance.now();
  const child = spawn(hostPath, hostArguments, { stdio: ['pipe', 'pipe', 'pipe'], env: browserEnvironment });
  const body = Buffer.from(JSON.stringify({ cmd: 'connect', v: 1, t: 'host' })), header = Buffer.alloc(4);
  header.writeUInt32LE(body.length);
  child.stdin.on('error', () => {});
  child.stdin.write(Buffer.concat([header, body]));
  try {
    return await new Promise((resolve, reject) => {
      let input = Buffer.alloc(0);
      const timer = setTimeout(() => reject(Error(`host-silent: no reply within ${timeout} s`)), timeout * 1000);
      child.stdout.on('data', chunk => {
        input = Buffer.concat([input, chunk]);
        if (input.length >= 4 && input.length >= 4 + input.readUInt32LE(0)) {
          clearTimeout(timer);
          resolve({ frame: JSON.parse(input.subarray(4, 4 + input.readUInt32LE(0))), ms: Math.round(performance.now() - started) });
        }
      });
      child.on('exit', code => { clearTimeout(timer); reject(Error(`host exited (${code}) before replying`)); });
    });
  } finally { child.stdin.end(); setTimeout(() => child.kill(), 1000); }
}

// Runs commands in order until "quit" or stdin ends; `quit` closes the browser, `stderr` gives its last output.
export function serveCommands(commands, quit, stderr) {
  const finish = async () => { await quit(); process.exit(0); };
  let queue = Promise.resolve();
  const lines = createInterface({ input: process.stdin });
  lines.on('line', line => {
    let command;
    try { command = JSON.parse(line); } catch { emit({ error: 'bad-command' }); return; }
    queue = queue.then(async () => {
      if (command.cmd === 'quit') { await quit(); emit({ id: command.id, done: true, result: { quit: true } }); process.exit(0); }
      try {
        const run = Object.hasOwn(commands, command.cmd) && commands[command.cmd];
        if (!run) throw Error(`unknown command ${command.cmd}`);
        emit({ id: command.id, done: true, result: await run(command) });
      } catch (error) {
        const browserStderr = stderr();
        emit({ id: command.id, done: false, error: error?.code ?? 'failed', message: error?.message ?? String(error), ...(browserStderr ? { browserStderr: browserStderr.slice(-2000) } : {}) });
      }
    });
  });
  lines.on('close', () => { queue = queue.then(finish); });
  for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, finish);
}
