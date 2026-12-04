import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { copyFile, readdir, stat, writeFile } from 'node:fs/promises';
import path from 'node:path';
import { performance } from 'node:perf_hooks';
import { setTimeout as delay } from 'node:timers/promises';
import { defaults } from '../renderer/model.js';
import engine from '../engine.cjs';
import { profile, root } from './test-tools.mjs';

function percentile(samples, fraction) {
  const sorted = [...samples].sort((a, b) => a - b);
  return Math.round(sorted[Math.ceil(sorted.length * fraction) - 1] * 10) / 10;
}

const target = path.resolve(process.argv[2] || path.join(root, 'releases/local/N Stack.app'));
const worker = target.endsWith('.app') ? path.join(target, 'Contents/Resources/native/BurstWorker') : target;
const cleanup = [];
const isolated = await profile({ after: fn => cleanup.push(fn) }, true);
const samples = [];
const digest = createHash('sha256');
const iterations = 3;
const run = new engine.NativeEngine(worker, isolated.env);

try {
  const hello = await run.run('hello');
  const large = path.join(isolated.photos, 'large');
  const small = path.join(isolated.photos, 'burst');
  const files = ['Frame 01.dng', 'Frame 02.dng'].map(name => path.join(large, name));
  const session = (await run.run('open', { paths: files })).session;
  const viewport = { width: 1020, height: 1110, zoom: null, centerX: 0.5, centerY: 0.5 };
  async function draw(index, view) {
    const start = performance.now();
    const frame = await run.run('preview', { session, index, reference: 0, viewport: view });
    const duration = performance.now() - start;
    digest.update(frame.rgba);
    return duration;
  }
  for (const index of [0, 1]) await draw(index, viewport);
  for (let repetition = 0; repetition < 3; repetition++) {
    for (const zoom of [1, 1.9]) {
      for (const [centerX, centerY] of [[0.31, 0.38], [0.65, 0.61], [0.46, 0.29]]) {
        for (const index of [0, 1]) {
          samples.push(await draw(index, { ...viewport, zoom, centerX, centerY }));
        }
      }
    }
  }
  const residentMiB = () => Math.round(Number(execFileSync('ps', ['-o', 'rss=', '-p', String(run.child.pid)], { encoding: 'utf8' })) / 1024);
  const activeMiB = residentMiB();
  await delay(4500);
  const idleMiB = residentMiB();
  await run.run('release', { session });
  console.log(JSON.stringify({ fixture: '24 MP Bayer DNG', cases: samples.length,
    previewMedianMs: percentile(samples, 0.5), previewP95Ms: percentile(samples, 0.95), activeMiB, idleMiB,
    pixelDigest: digest.digest('hex') }));

  const settings = { ...defaults, mode: 'compare', from: 2, to: 14, step: 4 };
  for (const [name, dir] of [['1 MP', small], ['24 MP', large]]) {
    for (const algorithm of name === '1 MP' ? ['Fast', 'Higher quality'] : ['Fast']) {
      const time = [];
      for (let i = -1; i < iterations; i++) {
        const start = performance.now();
        const result = await run.run('process', { paths: [dir], settings: { ...settings, algorithm } });
        if (result.issue || result.files.map(file => file.level).join() !== '2,6,10,14') {
          throw new Error(result.issue || 'Unexpected set of output levels');
        }
        if (i >= 0) time.push(performance.now() - start);
        await run.run('release', { session: result.session });
      }
      console.log(JSON.stringify({ fixture: name, algorithm, fourLevelsMedianMs: percentile(time, 0.5), adobe: hello.adobe }));
    }
  }

  const nef = process.env.BURST_PHOTO_TEST_NEF;
  if (nef && hello.adobe) {
    const paths = ['Probe 01.NEF', 'Probe 02.NEF'].map(name => path.join(isolated.directory, name));
    for (const file of paths) await copyFile(nef, file);
    const settings = { ...defaults, strength: 7 };
    async function mergeWarmBurst() {
      const began = performance.now();
      const result = await run.run('process', { paths, settings });
      const duration = performance.now() - began;
      if ((await stat(result.savedPath)).size < 1000) throw new Error('Missing warm-cache result');
      await run.run('release', { session: result.session });
      return duration;
    }
    await mergeWarmBurst();
    const cache = path.join(isolated.caches, 'BurstPhotoCompare/ConvertedRAW-v1');
    // Small files isolate the cost of enumerating a large cache from disk pressure.
    const valid = (await readdir(cache)).filter(file => file.endsWith('.dng'));
    for (let i = 0; i < 8000; i++) {
      const key = createHash('sha256').update(String(i)).digest('hex') + '.dng';
      if (!valid.includes(key)) await writeFile(path.join(cache, key), 'probe');
    }
    const warmTimings = [];
    for (let i = 0; i < iterations; i++) warmTimings.push(await mergeWarmBurst());
    console.log(JSON.stringify({ fixture: 'Nikon NEF warm cache, 8000 additional entries',
      warmMedianMs: percentile(warmTimings, 0.5) }));
  }
} finally {
  await run.close();
  for (const finish of cleanup) await finish();
}
