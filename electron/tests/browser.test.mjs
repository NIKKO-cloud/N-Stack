import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import path from 'node:path';
import { playwright, root } from './test-tools.mjs';

const assets = {
  'icon.png': 'burstphoto/Assets.xcassets/AppIcon.appiconset/icon_128x128.png',
  'drop.svg': 'burstphoto/Assets.xcassets/drop_icon.imageset/drop_icon.svg'
};
const mime = { '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript', '.png': 'image/png', '.svg': 'image/svg+xml' };

async function desktopPage(browser) {
  const page = await browser.newPage({ locale: 'en-US', deviceScaleFactor: 2, viewport: { width: 630, height: 420 } });
  await page.route('https://burst.test/**', async route => {
    const filename = new URL(route.request().url()).pathname.slice(1);
    const contentType = mime[path.extname(filename)];
    const file = assets[filename] || 'electron/renderer/' + filename;
    await route.fulfill({ body: await readFile(path.join(root, file)), contentType });
  });
  await page.addInitScript(() => {
    const calls = { frames: [], requests: [], jobs: [], exports: [], picks: 0, concurrent: 0, peak: 0 };
    window.calls = calls;
    window.burstPhoto = {
      comparison: async () => ({ candidates: true, files: Array.from({ length: 4 }, (_, index) => ({ index, level: 2 + index * 4, name: 'Frame ' + index + '.dng' })) }),
      frame: async (index, reference, viewport) => {
        calls.concurrent++;
        calls.peak = Math.max(calls.peak, calls.concurrent);
        const scale = viewport.zoom ?? Math.min(1, viewport.width / 6000, viewport.height / 4000);
        const sampleScale = Math.min(scale, 1);
        const pad = viewport.zoom === null ? 0 : 140 / scale;
        const rw = Math.min(6000, viewport.width / scale);
        const rh = Math.min(4000, viewport.height / scale);
        const x = Math.max(0, Math.floor(viewport.centerX * 6000 - rw / 2 - pad));
        const y = Math.max(0, Math.floor(viewport.centerY * 4000 - rh / 2 - pad));
        const pixelWidth = Math.min(6000 - x, Math.ceil(rw + pad * 2) + 2);
        const pixelHeight = Math.min(4000 - y, Math.ceil(rh + pad * 2) + 2);
        const width = Math.ceil(pixelWidth * sampleScale);
        const height = Math.ceil(pixelHeight * sampleScale);
        calls.frames.push({ index, reference, ...viewport, x, y, pixelWidth, pixelHeight });
        await new Promise(resolve => setTimeout(resolve, 70));
        const rgba = new Uint8Array(width * height * 4);
        for (let row = 0; row < height; row++) {
          for (let col = 0; col < width; col++) {
            const at = (row * width + col) * 4;
            rgba[at] = (x + Math.floor(col / sampleScale)) % 251;
            rgba[at + 1] = (y + Math.floor(row / sampleScale)) % 241;
            rgba[at + 2] = 185;
            rgba[at + 3] = 255;
          }
        }
        calls.concurrent--;
        return { width, height, sourceWidth: 6000, sourceHeight: 4000, sampleScale, x, y, pixelWidth, pixelHeight, rgba };
      },
      export: async index => { calls.exports.push(index); return { name: 'Frame ' + index + '.dng' }; },
      revealExport: async () => {},
      onProgress: callback => { window.progressUpdate = callback; },
      onNotice: () => {},
      onAdviceInvalidated: () => {},
      chooseInputs: async () => window.cancelPick ? null : { id: 'burst-' + ++calls.picks, name: 'Night walk', count: 1 },
      runBurst: async job => {
        calls.jobs.push(job);
        calls.requests.push(job.settings);
        if (job.settings.mode === 'auto' && !job.action) {
          if (window.pauseAdvice) {
            window.pauseAdvice = false;
            window.progressUpdate({ preliminaryRoute: window.report.route, referenceName: window.report.referenceName });
            await new Promise(resolve => { window.finishAdvice = resolve; });
          }
          return { advice: { id: 'report-' + calls.jobs.length, report: window.report } };
        }
        return { compared: 4 };
      },
      openDNGs: async () => {}
    };
  });
  return page;
}

test('HQ sharpening preference survives reload, Fast and level 23 averaging', async t => {
  const browser = await playwright().chromium.launch({ headless: true });
  t.after(() => browser.close());
  const page = await desktopPage(browser);
  await page.goto('https://burst.test/index.html');
  await page.evaluate(() => localStorage.setItem('burst-photo-processing-v1',
    JSON.stringify({ algorithm: 'Higher quality', strength: 13 })));
  await page.reload();
  const checkbox = page.locator('#disable-hq-sharpening');
  const algorithm = page.locator('[name=algorithm]');
  const submitGain = async () => {
    await page.locator('#choose-inputs').click();
    return page.evaluate(() => window.calls.requests.at(-1).postMergeGain);
  };
  assert.equal(await page.getByRole('checkbox', { name: 'Disable HQ sharpening' }).isChecked(), false);
  assert.equal(await submitGain(), true);
  await checkbox.check();
  assert.equal(await submitGain(), false);
  await page.reload();
  assert.equal(await checkbox.isChecked(), true);
  await algorithm.selectOption('Fast');
  assert.equal(await checkbox.isHidden(), true);
  assert.equal(await submitGain(), true);
  await algorithm.selectOption('Higher quality');
  await page.locator('#strength').press('End');
  assert.equal(await page.locator('#strength').inputValue(), '23');
  assert.equal(await checkbox.isHidden(), true);
  assert.equal(await submitGain(), true);
  await page.locator('input[value=compare]').check();
  assert.equal(await checkbox.isVisible(), true);
  assert.equal(await checkbox.isChecked(), true);
  assert.equal(await submitGain(), false);
  await checkbox.uncheck();
  assert.equal(await submitGain(), true);
});

test('advice, manual motion and cleaning reuse the selected burst and respect each method’s limits', async t => {
  const browser = await playwright().chromium.launch({ headless: true });
  t.after(() => browser.close());
  const page = await desktopPage(browser);
  await page.goto('https://burst.test/index.html');
  assert.equal(await page.locator('input[value=auto]').isChecked(), true);
  await page.evaluate(() => {
    window.pauseAdvice = true;
    window.report = {
      route: 'motionProtectedHQ', frames: 7, confidence: 'moderate', reasons: ['localizedTemporalDisagreement'],
      referenceName: 'Frame 03.dng', recommendedStrength: 13, comparisonRange: [11, 15],
      settings: { algorithm: 'Higher quality', motionProtection: true, staticDetail: true, exposure: 'Off', bitDepth: 'Native' },
      probes: [{ level: 13, noiseRatio: 0.67 }]
    };
  });
  await page.locator('#choose-inputs').click();
  await page.locator('#notice').waitFor();
  assert.match(await page.locator('#notice').textContent(), /Initial recommendation.*Motion-safe HQ.*Frame 03/);
  assert.equal(await page.locator('#apply-advice').isHidden(), true);
  await page.evaluate(() => window.finishAdvice());
  await page.locator('#apply-advice').waitFor();
  assert.match(await page.locator('#advice-title').textContent(), /Motion-safe HQ.*13/);
  await page.locator('#compare-advice').click();
  assert.equal(await page.evaluate(() => window.calls.jobs.at(-1).adviceId), 'report-1');
  await page.evaluate(() => { window.cancelPick = true; });
  await page.locator('#choose-inputs').click();
  assert.equal(await page.locator('#advice-result').isVisible(), true);
  await page.locator('#disable-hq-sharpening').check();
  assert.equal(await page.locator('#advice-result').isHidden(), true);
  await page.locator('#run-current').click();
  await page.locator('#adjust-advice').click();
  assert.equal(await page.locator('input[value=compare]').isChecked(), true);
  assert.equal(await page.locator('[name=algorithm]').inputValue(), 'Motion-safe HQ');
  assert.equal(await page.locator('[name=from]').inputValue(), '11');
  await page.locator('#run-current').click();
  const lastJob = () => page.evaluate(() => window.calls.jobs.at(-1));
  let job = await lastJob();
  assert.deepEqual([job.id, job.settings.algorithm, job.settings.motionProtection, job.settings.staticDetail, job.settings.postMergeGain],
    ['burst-1', 'Higher quality', true, true, false]);
  assert.ok(job.adviceId);
  await page.locator('input[value=algorithms]').check();
  await page.locator('#run-current').click();
  assert.equal((await lastJob()).adviceId, null);
  await page.locator('input[value=single]').check();
  await page.locator('[name=algorithm]').selectOption('Clean background');
  await page.locator('#strength').press('End');
  assert.equal(await page.locator('#static-detail').isHidden(), true);
  await page.locator('#run-current').click();
  job = await lastJob();
  assert.deepEqual([job.settings.algorithm, job.settings.strength, job.settings.motionProtection, job.settings.staticDetail, job.settings.postMergeGain],
    ['Clean background', 22, false, false, false]);
  await page.locator('[name=algorithm]').selectOption('Higher quality');
  await page.locator('#strength').press('End');
  await page.locator('#run-current').click();
  assert.equal((await lastJob()).settings.staticDetail, false);
  await page.locator('[name=algorithm]').selectOption('Motion-safe HQ');
  assert.equal(await page.locator('#strength').inputValue(), '22');
  assert.equal(await page.locator('#static-detail').isChecked(), true);
  await page.locator('input[value=auto]').check();
  await page.locator('[name=analysisDepth]').selectOption('quick');
  await page.evaluate(() => { window.report = {route: 'review', confidence:'low', frames:3, reasons:['illuminationChanged'], probes:[]}; });
  await page.locator('#run-current').click();
  assert.equal(await page.locator('#advice-title').textContent(), 'Compare manually');
  assert.equal(await page.locator('#apply-advice').isHidden(), true);
  assert.equal(await page.locator('#compare-advice').isHidden(), true);
  assert.equal(await page.evaluate(() => window.calls.picks), 1);
});

test('algorithm comparison migrates its preferences and sends independent settings at one shared level', async t => {
  const browser = await playwright().chromium.launch({ headless: true });
  t.after(() => browser.close());
  const page = await desktopPage(browser);
  await page.setViewportSize({ width: 500, height: 490 });
  await page.goto('https://burst.test/index.html');
  await page.evaluate(() => localStorage.setItem('burst-photo-processing-v1',
    JSON.stringify({ algorithm: 'Higher quality', strength: 23, from: 7, to: 17, step: 2,
      exposure: 'Off', tile: 'Small', search: 'Medium', bitDepth: '16Bit', postMergeGain: false })));
  await page.reload();
  await page.getByRole('radio', { name: 'Compare algorithms' }).check();
  const level = page.getByRole('slider', { name: 'Shared denoising level' });
  const setting = name => page.getByRole('combobox', { name, exact: true });
  const sharpening = side => page.getByRole('checkbox', { name: 'Disable HQ sharpening ' + side, exact: true });
  assert.equal(await page.getByRole('slider').count(), 1);
  assert.equal(await level.inputValue(), '22');
  assert.equal(await page.locator('#compare-levels').isHidden(), true);
  assert.equal(await page.locator('#manual-options').isHidden(), true);
  assert.equal(await page.locator('#hq-sharpening-option').isHidden(), true);
  await level.press('ArrowLeft');
  await page.getByLabel('Algorithm B', { exact: true }).selectOption('Higher quality');
  assert.equal(await page.locator('#choose-inputs').isEnabled(), false);
  assert.equal(await page.locator('#algorithm-pair-note').isVisible(), true);
  for (const side of ['A', 'B']) {
    assert.equal(await setting('Exposure control ' + side).inputValue(), 'Off');
    assert.equal(await setting('Tile size ' + side).inputValue(), 'Small');
    assert.equal(await setting('Output bit depth ' + side).inputValue(), 'Native');
    assert.equal(await sharpening(side).isChecked(), true);
  }
  await page.locator('#static-detail-b').check();
  await sharpening('B').uncheck();
  await setting('Tile size A').selectOption('Large');
  await setting('Search distance B').selectOption('Large');
  await setting('Exposure control B').selectOption('Curve1EV');
  await setting('Output bit depth B').selectOption('16Bit');
  await page.locator('#choose-inputs').click();
  await page.waitForFunction(() => window.calls.requests.length === 1);
  const { mode, strength, algorithmPair } = await page.evaluate(() => window.calls.requests[0]);
  assert.deepEqual({ mode, strength, algorithmPair }, { mode: 'algorithms', strength: 21, algorithmPair: [
    { algorithm: 'Higher quality', staticDetail: false, postMergeGain: false, exposure: 'Off',
      tile: 'Large', search: 'Medium', bitDepth: 'Native' },
    { algorithm: 'Higher quality', staticDetail: true, postMergeGain: true, exposure: 'Curve1EV',
      tile: 'Small', search: 'Large', bitDepth: '16Bit' }
  ] });
  await page.reload();
  assert.equal(await level.inputValue(), '21');
  assert.equal(await page.locator('#static-detail-b').isChecked(), true);
  assert.equal(await setting('Tile size A').inputValue(), 'Large');
  assert.equal(await setting('Output bit depth B').inputValue(), '16Bit');
  await page.getByLabel('Algorithm B', { exact: true }).selectOption('Fast');
  assert.equal(await page.locator('#static-detail-b').isHidden(), true);
  assert.equal(await sharpening('B').isDisabled(), true);
  await setting('Exposure control B').selectOption('Off');
  assert.equal(await setting('Output bit depth B').inputValue(), 'Native');
  await page.locator('input[value=compare]').check();
  assert.equal(await page.locator('#level-plan').textContent(), 'Levels · 7  /  9  /  11  /  13  /  15  /  17');
  await page.locator('input[value=single]').check();
  assert.equal(await page.locator('#strength').inputValue(), '23');
  assert.equal(await page.locator('[name=tile]').inputValue(), 'Small');
  assert.equal(await page.locator('[name=bitDepth]').inputValue(), '16Bit');
});

test('the web interface works at minimum window size, including range editing and Retina A/B gestures', { timeout: 50_000 }, async t => {
  const { chromium } = playwright();
  const browser = await chromium.launch({ headless: true });
  t.after(() => browser.close());
  const page = await desktopPage(browser);
  const errors = [];
  page.on('pageerror', error => errors.push(error.message));
  await page.goto('https://burst.test/index.html');
  await page.locator('input[value=compare]').check();
  for (const [name, value] of Object.entries({ from: '2', to: '14', step: '4' })) {
    await page.locator('[name=' + name + ']').fill(value);
  }
  assert.equal(await page.locator('#level-plan').textContent(), 'Levels · 2  /  6  /  10  /  14');
  await page.locator('#choose-inputs').click();
  await page.waitForFunction(() => window.calls.requests.length === 1);
  assert.deepEqual(await page.evaluate(() => {
    const { mode, from, to, step } = window.calls.requests[0];
    return { mode, from, to, step };
  }), { mode: 'compare', from: 2, to: 14, step: 4 });

  await page.goto('https://burst.test/compare.html');
  await page.locator('#choose-a option').nth(3).waitFor({ state: 'attached' });
  await page.waitForFunction(() => ['a', 'b'].every(side => document.querySelector('#message-' + side).hidden) && window.calls.frames.length >= 2);
  const button = await page.locator('#export').boundingBox();
  assert.ok(button.x + button.width <= 630 && button.y < 45);
  await page.locator('#export').click();
  await page.locator('#active-a').click();
  await page.keyboard.press('Meta+s');
  await page.waitForFunction(() => window.calls.exports.length === 2);
  assert.deepEqual(await page.evaluate(() => window.calls.exports), [1, 0]);

  const left = page.locator('#canvas-a');
  const box = await left.boundingBox();
  const center = { x: box.x + box.width / 2, y: box.y + box.height / 2 };
  assert.equal(await left.evaluate(canvas => canvas.width), Math.floor(box.width * 2));
  await page.locator('#zoom').selectOption('1');
  const writes = await left.evaluate(async (canvas, point) => {
    let changes = 0;
    const observer = new MutationObserver(records => { changes += records.length; });
    observer.observe(document.querySelector('#custom-zoom'), { childList: true });
    for (let i = 0; i < 120; i++) {
      canvas.dispatchEvent(new WheelEvent('wheel', {
        bubbles: true, cancelable: true, clientX: point.x, clientY: point.y, deltaY: i % 2 === 0 ? -1 : 1
      }));
    }
    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    observer.disconnect();
    return changes;
  }, center);
  assert.ok(writes <= 1, 'Wheel samples in one animation frame should coalesce their UI updates');
  await page.locator('#zoom').selectOption('1');
  await page.mouse.move(center.x, center.y);
  await left.dispatchEvent('wheel', { deltaY: -Math.log(1.9) / 0.004, clientX: center.x, clientY: center.y });
  await page.waitForFunction(() => document.querySelector('#custom-zoom').textContent === '190%');
  await page.mouse.down();
  await page.mouse.move(center.x + 135, center.y - 100, { steps: 40 });
  await page.mouse.up();
  await page.waitForFunction(() => {
    const crops = window.calls.frames.filter(frame => Math.abs(frame.zoom - 1.9) < 0.001 && frame.centerX < 0.49);
    return crops.length >= 2 && document.querySelector('#message-b').hidden;
  });
  const frames = await page.evaluate(() => window.calls.frames.slice(-2));
  assert.equal(frames[0].x, frames[1].x);
  assert.equal(frames[0].y, frames[1].y);
  assert.equal(await page.evaluate(() => window.calls.peak), 2);
  await page.keyboard.press('ArrowRight');
  assert.equal(await page.locator('#choose-a').inputValue(), '1');
  await page.locator('#pane-a .next').click();
  assert.equal(await page.locator('#choose-a').inputValue(), '2');
  await page.locator('#zoom').selectOption('4');
  assert.equal(await page.locator('#zoom').inputValue(), '4');
  assert.deepEqual(errors, []);
});
