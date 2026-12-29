// Brave for the site sweep: Chrome's driver and extension build, but Brave reads native hosts from Chrome's own folder.
import { accessSync, constants } from 'node:fs';
import * as chrome from './sweep-chrome.mjs';
import { borrowedManifest } from './borrowed-manifest.mjs';

const executable = process.env.BRAVE || '/Applications/Brave Browser.app/Contents/MacOS/Brave Browser';
const manifest = borrowedManifest('Google/Chrome');
export const label = 'brave', { cleanProfile } = chrome;

export async function prepare(work, hostPath, builds) {
  try { accessSync(executable, constants.X_OK); } catch { throw Error(`Brave is not at ${executable} (set BRAVE)`); }
  await chrome.prepare(work, hostPath, builds);
  await manifest.write(chrome.hostManifest(hostPath));
}
export const { restore } = manifest;
export const launch = options => chrome.launch({ ...options, executable });
