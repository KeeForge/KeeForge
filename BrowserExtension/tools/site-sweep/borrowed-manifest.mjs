// Firefox and Brave read per-user native hosts from one fixed folder in ~/Library, whatever their profile. A run puts its
// own manifest there, keeping an existing one, and puts that one back afterwards. Never run two at once for one folder.
import { existsSync } from 'node:fs';
import { mkdir, rename, rm, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { account } from '../e2e-driver.mjs';

export function borrowedManifest(folder) {
  const manifest = join(account.homedir, 'Library/Application Support', folder, 'NativeMessagingHosts/com.keevault.browser.json'), kept = manifest + '.keeforge-e2e-kept';
  let wrote = false;
  return {
    async write(content) {
      await mkdir(dirname(manifest), { recursive: true });
      // A kept manifest left by a killed run is the real one; never replace it with that run's.
      if (existsSync(manifest) && !existsSync(kept)) await rename(manifest, kept);
      wrote = true;
      await writeFile(manifest, JSON.stringify(content));
    },
    async restore() {
      if (!wrote) return;
      wrote = false;
      await rm(manifest, { force: true });
      if (existsSync(kept)) await rename(kept, manifest);
    }
  };
}
