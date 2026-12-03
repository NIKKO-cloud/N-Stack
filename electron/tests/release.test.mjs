import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { copyFile, mkdir, readFile, readdir, realpath, rename, stat, symlink, writeFile } from 'node:fs/promises';
import { existsSync } from 'node:fs';
import { setTimeout as wait } from 'node:timers/promises';
import path from 'node:path';
import engine from '../engine.cjs';
import { defaults } from '../renderer/model.js';
import { comparisonWindow, playwright, profile, root } from './test-tools.mjs';

const bundle = path.resolve(process.env.BURST_PHOTO_APP || path.join(root, 'releases/local/N Stack.app'));
const worker = path.join(bundle, 'Contents/Resources/native/BurstWorker');
const executable = path.join(bundle, 'Contents/MacOS/Electron');
const nef = process.env.BURST_PHOTO_TEST_NEF;
const view = { width: 500, height: 420, zoom: null, centerX: 0.5, centerY: 0.5 };

function assertDNG(data) {
  assert.ok(data.length > 1000);
  assert.ok(['49492a00', '4d4d002a'].includes(data.subarray(0, 4).toString('hex')));
}

async function settle(assertion) {
  for (let i = 0; i < 39; i++) {
    try { await assertion(); return; } catch { await wait(50); }
  }
  await assertion();
}

test('native Fast and Higher quality bursts produce all requested levels and the same single-level pixels', { timeout: 105_000 }, async t => {
  const env = await profile(t, true);
  const native = new engine.NativeEngine(worker, env.env);
  const burst = path.join(env.photos, 'burst');
  try {
    assert.equal((await native.run('hello')).protocol, 1);
    const launcher = path.join(bundle, 'Contents/Resources/burst-analyze');
    const advice = await promisify(execFile)(launcher, ['--quick', '--json', burst],
      { cwd: env.directory, env: env.env });
    assert.equal(JSON.parse(advice.stdout).frames, 3);
    const original = await native.run('open', { paths: [path.join(burst, 'Frame 01.dng')] });
    const full = await native.run('preview', { session: original.session, index: 0,
      viewport: { ...view, width: 1024, height: 768, zoom: 1 } });
    const detail = await native.run('preview', { session: original.session, index: 0,
      viewport: { ...view, width: 138, height: 126, zoom: 1, centerX: 0.69, centerY: 0.29 } });
    let channelError = 0;
    for (let y = 15; y < detail.height - 15; y += 7) {
      for (let x = 15; x < detail.width - 15; x += 7) {
        const smallAt = (y * detail.width + x) * 4;
        const largeAt = ((detail.y + y) * full.width + detail.x + x) * 4;
        channelError = Math.max(channelError, Math.abs(detail.rgba[smallAt] - full.rgba[largeAt]));
      }
    }
    assert.ok(channelError <= 2, 'Native detail crop must match its source location: ' + channelError);
    await native.run('release', { session: original.session });
    let sharpenedHQ;
    for (const [algorithm, postMergeGain] of [['Fast', true], ['Higher quality', true], ['Higher quality', false]]) {
      const levels = algorithm === 'Fast' ? [2, 6, 10, 14, 18] : [2, 6, 10, 14];
      const settings = { ...defaults, mode: 'compare', from: 2, to: levels.at(-1), step: 4, algorithm, postMergeGain };
      const result = await native.run('process', { paths: [burst], settings });
      assert.equal(result.issue, null);
      assert.deepEqual(result.files.map(file => file.level), levels);
      assert.ok(result.files.every(file => file.name.includes('_no-gain') === !postMergeGain));
      const last = result.files.at(-1);
      const inBatch = await native.run('preview', { session: result.session, index: last.index, viewport: view });
      const single = await native.run('process', { paths: [burst], settings: { ...settings, mode: 'single', strength: last.level } });
      assertDNG(await readFile(single.savedPath));
      const alone = await native.run('preview', { session: single.session, index: 0, viewport: view });
      assert.equal(alone.sourceWidth, inBatch.sourceWidth);
      assert.equal(alone.sourceHeight, inBatch.sourceHeight);
      assert.deepEqual(alone.rgba, inBatch.rgba);
      if (algorithm === 'Higher quality' && postMergeGain) sharpenedHQ = alone.rgba;
      if (!postMergeGain) assert.ok(alone.rgba.some((sample, i) => sample !== sharpenedHQ[i]), 'HQ gain should change the pixels');
      const exportPath = path.join(env.output, algorithm + (postMergeGain ? '' : '-no-gain') + '.dng');
      assert.equal((await native.run('export', { session: result.session, index: 0, destination: exportPath })).path, exportPath);
      assertDNG(await readFile(exportPath));
      await native.run('release', { session: result.session });
      await native.run('release', { session: single.session });
    }
  } finally {
    await native.close();
  }
});

test('NEF conversion persists across a restarted worker and protects its converted bytes', { timeout: 135_000, skip: !nef }, async t => {
  const env = await profile(t);
  const paths = ['NEF 01.NEF', 'NEF 02.NEF'].map(name => path.join(env.directory, name));
  for (const name of paths) await copyFile(nef, name);
  const cache = path.join(env.caches, 'BurstPhotoCompare/ConvertedRAW-v1');
  async function run() {
    const native = new engine.NativeEngine(worker, env.env);
    try {
      assert.equal((await native.run('hello')).adobe, true);
      let converting = false;
      const result = await native.run('process', { paths, settings: { ...defaults, strength: 7 } },
        progress => { converting ||= progress.converting; });
      assertDNG(await readFile(result.savedPath));
      const files = (await readdir(cache)).filter(name => name.endsWith('.dng')).sort();
      assert.equal(files.length, 2);
      const inodes = await Promise.all(files.map(async name => [name, (await stat(path.join(cache, name))).ino]));
      return { converting, inodes };
    } finally { await native.close(); }
  }
  const cold = await run();
  const warm = await run();
  assert.equal(cold.converting, true);
  assert.equal(warm.converting, false);
  assert.deepEqual(cold.inodes, warm.inodes);
});

test('abandoned comparison workspaces are reclaimed while a live worker keeps its lease', { timeout: 55_000 }, async t => {
  const env = await profile(t, true);
  const native = new engine.NativeEngine(worker, env.env);
  const base = path.join(env.workspaces, 'BurstPhotoCompare-Runs-v1');
  const files = async () => (await readdir(base)).filter(name => !name.startsWith('.'));
  try {
    const result = await native.run('open', { paths: [path.join(env.photos, 'burst/Frame 01.dng')] });
    await native.run('preview', { session: result.session, index: 0, viewport: view });
    assert.equal((await files()).length, 1);
    const second = new engine.NativeEngine(worker, env.env);
    try {
      await second.run('hello');
      await second.close();
      assert.equal((await files()).length, 1);
    } catch (error) {
      await second.close();
      throw error;
    }
    native.child.kill('SIGKILL');
    await native.closed;
    const recovery = new engine.NativeEngine(worker, env.env);
    try {
      await recovery.run('hello');
      await settle(async () => assert.equal((await files()).length, 0));
    } finally {
      await recovery.close();
    }
  } finally {
    if (!native.ended) await native.close();
  }
});

test('the packaged Electron app processes files and exports the selected DNG from a hidden window', { timeout: 200_000 }, async t => {
  assert.ok(existsSync(executable), 'Build the macOS app before running packaged tests.');
  const env = await profile(t, true);
  const { _electron } = playwright();
  const electron = await _electron.launch({ executablePath: executable,
    args: ['--user-data-dir=' + env.userData, '--lang=en-US'], env: env.env, timeout: 20_000 });
  const errors = [];
  const guardPage = page => page.on('pageerror', error => errors.push(error.message));
  electron.on('window', guardPage);
  async function selectFiles(files) {
    await electron.evaluate(({ dialog }, filePaths) => {
      dialog.showOpenDialog = async () => ({ canceled: false, filePaths });
    }, files);
  }
  async function saveAt(filename) {
    await electron.evaluate(({ dialog }, filePath) => {
      dialog.showSaveDialog = async () => ({ canceled: !filePath, filePath });
    }, filename);
  }

  try {
    const main = await electron.firstWindow();
    guardPage(main);
    await main.locator('#choose-inputs').waitFor();
    assert.equal(await main.title(), 'N Stack');
    assert.equal(await main.locator('h1').textContent(), 'N Stack');
    const [name, userData] = await electron.evaluate(({ app }) => [app.getName(), app.getPath('userData')]);
    assert.equal(name, 'N Stack');
    assert.equal(await realpath(userData), await realpath(env.userData));
    await main.locator('input[value=compare]').check();
    await main.locator('[name=from]').fill('2');
    await main.locator('[name=to]').fill('14');
    await main.locator('[name=step]').fill('4');
    assert.match(await main.locator('#level-plan').textContent(), /2\s+\/\s+6\s+\/\s+10\s+\/\s+14/);
    await selectFiles([path.join(env.photos, 'burst')]);
    const compared = await comparisonWindow(electron, 3, () => main.locator('#choose-inputs').click(), main);
    assert.equal(await compared.locator('#choose-a option').count(), 4);
    const reserved = path.join(env.output, 'N Stack DNGs');
    await mkdir(reserved);
    await writeFile(path.join(reserved, 'keep.txt'), 'existing');
    await selectFiles([env.output]);
    await compared.locator('#export-all').click();
    await compared.locator('#reveal-export').waitFor();
    const all = await readdir(path.join(env.output, 'N Stack DNGs 2'));
    assert.equal(all.length, 4);
    for (const name of all) assertDNG(await readFile(path.join(env.output, 'N Stack DNGs 2', name)));
    assert.deepEqual(await readdir(reserved), ['keep.txt']);
    await electron.evaluate(({ BrowserWindow }, id) => BrowserWindow.fromId(id).setSize(630, 420),
      await (await electron.browserWindow(compared)).evaluate(win => win.id));
    const button = await compared.locator('#export').boundingBox();
    assert.ok(button.x + button.width <= 630 && button.y < 45);
    const level6 = path.join(env.output, 'chosen-b.dng');
    await saveAt(level6);
    await compared.locator('#export').click();
    await compared.waitForFunction(() => document.querySelector('#export-status').textContent.endsWith('chosen-b.dng'));
    assertDNG(await readFile(level6));
    const level2 = path.join(env.output, 'chosen-a.dng');
    await saveAt(level2);
    await compared.locator('#active-a').click();
    await compared.keyboard.press('Meta+s');
    await settle(async () => assertDNG(await readFile(level2)));
    assert.notDeepEqual(await readFile(level2), await readFile(level6));
    await saveAt('');
    await compared.locator('#export').click();
    await compared.waitForFunction(() => !document.querySelector('#export').disabled);

    // Opening saved results pins the exact bytes the user saw, including when
    // another run replaces the source path or writes into the original inode.
    const original = path.join(env.photos, 'large/Frame 01.dng');
    const other = path.join(env.photos, 'large/Frame 02.dng');
    const backup = await readFile(original);
    await selectFiles([original, other]);
    const large = await comparisonWindow(electron, 1, () => main.locator('#open-dngs').click(), main);
    await large.locator('#message-a').waitFor({ state: 'hidden' });
    await large.locator('#message-b').waitFor({ state: 'hidden' });
    const left = large.locator('#canvas-a');
    const backing = await large.locator('canvas').evaluateAll(canvases => canvases.map(canvas => [canvas.width, canvas.height]));
    assert.deepEqual(backing[0], backing[1]);
    await large.waitForFunction(() => {
      const canvas = document.querySelector('#canvas-a');
      const pixel = canvas.getContext('2d').getImageData(canvas.width / 2, canvas.height / 2, 1, 1).data;
      return pixel[0] !== 15 || pixel[1] !== 16 || pixel[2] !== 18;
    });
    const size = await left.boundingBox();
    await large.locator('#zoom').selectOption('1');
    const x = size.x + size.width / 2, y = size.y + size.height / 2;
    await left.dispatchEvent('wheel', { deltaY: -Math.log(1.9) / 0.004, clientX: x, clientY: y });
    await large.waitForFunction(() => document.querySelector('#custom-zoom').textContent === '190%');
    await large.mouse.move(x, y);
    await large.mouse.down();
    await large.mouse.move(x + 151, y - 110, { steps: 36 });
    await large.mouse.up();
    await large.waitForFunction(() => document.querySelector('#active-a').getAttribute('aria-pressed') === 'true');
    await large.locator('#message-a').waitFor({ state: 'hidden' });
    await large.locator('#message-b').waitFor({ state: 'hidden' });
    assert.deepEqual(await large.locator('canvas').evaluateAll(canvases => canvases.map(canvas => [canvas.width, canvas.height])), backing);
    if (process.env.BURST_PHOTO_REPORT_DIR) {
      await mkdir(process.env.BURST_PHOTO_REPORT_DIR, { recursive: true });
      await main.screenshot({ path: path.join(process.env.BURST_PHOTO_REPORT_DIR, 'main.png') });
      await large.screenshot({ path: path.join(process.env.BURST_PHOTO_REPORT_DIR, 'comparison-190.png') });
    }
    const next = path.join(env.photos, 'replace.dng');
    await copyFile(other, next);
    await rename(next, original);
    await writeFile(other, 'replacement of the second source');
    await large.locator('#active-a').click();
    const a = path.join(env.output, 'pinned-a.dng');
    await saveAt(a);
    await large.locator('#export').click();
    await large.locator('#reveal-export').waitFor();
    assert.deepEqual(await readFile(a), backup);
    await large.locator('#active-b').click();
    const b = path.join(env.output, 'pinned-b.dng');
    await saveAt(b);
    await large.locator('#export').click();
    await settle(async () => assert.deepEqual(await readFile(b), await readFile(original)));
    await large.locator('#zoom').selectOption('4');
    await large.keyboard.press('ArrowLeft');
    assert.equal(await large.locator('#choose-b').inputValue(), '0');
    await large.locator('#message-a').waitFor({ state: 'hidden' });
    await large.locator('#message-b').waitFor({ state: 'hidden' });

    await selectFiles([path.join(env.photos, 'broken.dng'), path.join(env.photos, 'burst/Frame 01.dng'), path.join(env.photos, 'tall.dng')]);
    const mixed = await comparisonWindow(electron, 2, () => main.locator('#open-dngs').click(), main);
    await mixed.waitForFunction(() => document.querySelector('#message-a').textContent.includes('could not be decoded'));
    await mixed.locator('#message-b').waitFor({ state: 'hidden' });
    await mixed.locator('#choose-a').selectOption('2');
    await mixed.waitForFunction(() => /(different pixel dimensions|像素尺寸不同)/.test(document.querySelector('#message-b').textContent));
    await mixed.locator('[data-layout=b]').click();
    await mixed.locator('#message-b').waitFor({ state: 'hidden' });
    await mixed.locator('[data-layout=both]').click();
    await mixed.locator('#choose-a').selectOption('1');
    await mixed.locator('#message-a').waitFor({ state: 'hidden' });
    await mixed.locator('#message-b').waitFor({ state: 'hidden' });
    await main.locator('input[value=single]').check();
    const cdp = await main.context().newCDPSession(main);
    const coordinates = await main.locator('#drop-zone').boundingBox();
    const drag = { x: Math.round(coordinates.x + 20), y: Math.round(coordinates.y + 20),
      data: { items: [], files: [path.join(env.photos, 'burst')], dragOperationsMask: 1 } };
    for (const type of ['dragEnter', 'dragOver', 'drop']) await cdp.send('Input.dispatchDragEvent', { type, ...drag });
    await main.locator('#saved-result').waitFor({ state: 'visible', timeout: 20_000 });
    const outputName = await main.locator('#saved-name').textContent();
    assertDNG(await readFile(path.join(env.output, outputName)));
    await comparisonWindow(electron, 0, () => main.locator('#preview-saved').click(), main);
    await cdp.detach();
    assert.deepEqual(errors, []);
  } finally {
    await electron.close();
  }
});

test('the desktop advisor exports its measured recipe and rejects a changed burst', { timeout: 100_000 }, async t => {
  const env = await profile(t, true);
  const burst = path.join(env.directory, 'tripod');
  await mkdir(burst);
  // Pixel-identical frames on distinct paths make the static recommendation deterministic.
  for (const name of ['a.dng', 'b.dng', 'c.dng']) {
    await copyFile(path.join(env.photos, 'burst/Frame 01.dng'), path.join(burst, name));
  }
  const folderLink = path.join(env.directory, 'Tripod photos');
  await symlink(burst, folderLink, 'dir');
  const electron = await playwright()._electron.launch({ executablePath: executable,
    args: ['--user-data-dir=' + env.userData, '--lang=en-US'], env: env.env });
  try {
    const page = await electron.firstWindow();
    await electron.evaluate(({ dialog }, directory) => {
      dialog.showOpenDialog = async () => ({ canceled: false, filePaths: [directory] });
    }, folderLink);
    await page.waitForFunction(() => JSON.parse(localStorage.getItem('burst-photo-processing-v1'))?.mode === 'auto');
    assert.equal(await page.locator('input[value=auto]').isChecked(), true);
    await page.locator('#choose-inputs').click();
    await page.locator('#apply-advice').waitFor();
    assert.match(await page.locator('#advice-title').textContent(), /23/);
    await page.locator('#advice-details summary').click();
    assert.equal(await page.locator('#probe-table tbody tr').count(), 1);
    const reportPath = path.join(env.output, 'diagnosis.json');
    await electron.evaluate(({ dialog }, filePath) => {
      dialog.showSaveDialog = async () => ({ canceled: false, filePath });
    }, reportPath);
    await page.locator('#save-report').click();
    await page.waitForFunction(() => document.querySelector('#notice').textContent.includes('diagnosis.json'));
    const report = JSON.parse(await readFile(reportPath, 'utf8'));
    assert.equal(report.fullFrameCheck.changedWindows, 0);
    assert.equal(report.recommendedStrength, 23);
    const cli = path.join(bundle, 'Contents/Resources/burst-analyze');
    const { stdout } = await promisify(execFile)(cli, [burst, '--json'], { env: env.env });
    const { exported, ...cliReport } = JSON.parse(stdout);
    assert.deepEqual(exported, []);
    assert.deepEqual(report, cliReport);
    await page.locator('#apply-advice').click();
    await page.locator('#saved-result').waitFor();
    const name = await page.locator('#saved-name').textContent();
    assert.ok(name.includes('_merged_avg_ref' + (report.referenceIndex + 1)));
    assertDNG(await readFile(path.join(env.output, name)));

    await copyFile(path.join(env.photos, 'burst/Frame 02.dng'), path.join(burst, 'c.dng'));
    await page.locator('#apply-advice').click();
    await page.locator('#error').waitFor();
    assert.equal(await page.locator('#advice-result').isHidden(), true);

    await page.locator('input[value=single]').check();
    await page.locator('[name=algorithm]').selectOption('Clean background');
    await page.locator('#run-current').click();
    await page.waitForFunction(() => /four|4/.test(document.querySelector('#error').textContent));
    await copyFile(path.join(env.photos, 'burst/Frame 03.dng'), path.join(burst, 'd.dng'));
    await page.locator('#disable-hq-sharpening').check();
    await page.locator('#run-current').click();
    await page.waitForFunction(() => document.querySelector('#saved-name').textContent.includes('_clean_no-gain'));
    await page.locator('[name=algorithm]').selectOption('Motion-safe HQ');
    await page.locator('#static-detail').check();
    await page.locator('#run-current').click();
    await page.waitForFunction(() => document.querySelector('#saved-name').textContent.includes('_motion-hq_static-detail_no-gain'));
    assertDNG(await readFile(path.join(env.output, await page.locator('#saved-name').textContent())));
  } finally { await electron.close(); }
});
