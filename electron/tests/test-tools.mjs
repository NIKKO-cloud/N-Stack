import { createRequire } from 'node:module';
import { mkdtemp, mkdir, rm } from 'node:fs/promises';
import { execFileSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { tmpdir } from 'node:os';
import path from 'node:path';

export const root = fileURLToPath(new URL('../../', import.meta.url));
const require = createRequire(import.meta.url);
export const playwright = () => require(process.env.BURST_PHOTO_PLAYWRIGHT || 'playwright');

export async function profile(t, fixture = false, fixtureArgs = []) {
  const directory = await mkdtemp(path.join(tmpdir(), 'burst-photo-verify-'));
  t.after(() => rm(directory, { recursive: true, force: true }));
  const photos = path.join(directory, 'photos');
  const output = path.join(directory, 'output');
  const userData = path.join(directory, 'profile');
  const caches = path.join(directory, 'cache');
  const workspaces = path.join(directory, 'workspaces');
  await mkdir(output);
  if (fixture) execFileSync('python3', ['electron/tests/generate-fixtures.py', photos, '--large', ...fixtureArgs], { cwd: root });
  return {
    directory, photos, output, userData, caches, workspaces,
    env: {
      ...process.env, BURST_PHOTO_HIDDEN: '1',
      BURST_PHOTO_OUTPUT_DIR: output, BURST_PHOTO_CACHE_DIR: caches, BURST_PHOTO_WORKSPACE_DIR: workspaces
    }
  };
}

export async function comparisonWindow(electron, index, action, main) {
  const opened = electron.waitForEvent('window', { timeout: 25_000 });
  await action();
  const problem = main.locator('#error').waitFor({ state: 'visible', timeout: 26_000 }).then(async () => {
    throw new Error('Main window: ' + await main.locator('#error').textContent());
  });
  const page = await Promise.race([opened, problem]);
  await page.locator('#choose-a option').nth(index).waitFor({ state: 'attached', timeout: 15_000 });
  return page;
}
