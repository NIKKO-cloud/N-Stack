import test from 'node:test';
import assert from 'node:assert/strict';
import { algorithmPairFor, settingsFor, levelsFor } from '../renderer/model.js';
import { recommendedSettings, verifiedAdvice } from '../renderer/advice.js';
import { centered, covers, inspectAt, pan, visiblePixels, zoomAt } from '../renderer/viewport.js';
import engine from '../engine.cjs';

test('strength ranges follow the start, end, and step and preserve single averaging', () => {
  assert.deepEqual(levelsFor(settingsFor({ mode: 'compare', from: 2, to: 14, step: 4 })), [2, 6, 10, 14]);
  assert.deepEqual(levelsFor(settingsFor({ mode: 'compare', from: 16, to: 4, step: -1 })), [16]);
  assert.deepEqual(levelsFor(settingsFor({ mode: 'compare', from: '', to: 6, step: 2 })), [1, 3, 5]);
  assert.deepEqual(levelsFor(settingsFor({ mode: 'single', strength: 23 })), [23]);
});

test('A/B accepts a single effective parameter difference and rejects inactive controls', () => {
  const same = { algorithmA: 'Higher quality', algorithmB: 'Higher quality' };
  assert.equal(algorithmPairFor(settingsFor(same)), null);
  for (const difference of [{ postMergeGainB: false }, { exposureB: 'Off' },
    { tileB: 'Large' }, { searchB: 'Large' }, { bitDepthB: '16Bit' }, { staticDetailB: true }]) {
    assert.ok(algorithmPairFor(settingsFor({ ...same, ...difference })));
  }
  assert.equal(algorithmPairFor(settingsFor({ ...same, exposure: 'Off', bitDepthB: '16Bit' })), null);
  assert.equal(algorithmPairFor(settingsFor({ algorithmA: 'Fast', algorithmB: 'Fast',
    staticDetailB: true, postMergeGainB: false })), null);
});

const source = { sourceWidth: 6000, sourceHeight: 4000 };

test('recommended exports require actual measurements or a full-frame average and preserve the RAW recipe', () => {
  const settings = { mode: 'compare', strength: 13, algorithm: 'Higher quality', exposure: 'Off',
    referenceIndex: 0, sourceFingerprint: 'f'.repeat(64), motionProtection: true, postMergeGain: false };
  const report = { route: 'motionProtectedHQ', settings, reasons: [], recommendedStrength: 11, comparisonRange: [11, 15] };
  assert.deepEqual(recommendedSettings(report, false), { ...settings, mode: 'single', strength: 11 });
  assert.deepEqual(recommendedSettings(report, true), { ...settings, mode: 'compare', from: 11, to: 15, step: 1 });
  assert.equal(recommendedSettings({ ...report, recommendedStrength: undefined }, false), null);
  assert.equal(recommendedSettings({ ...report, comparisonRange: [11, 11] }, true), null);
  const old = verifiedAdvice({ ...report, route: 'tripodAverage', recommendedStrength: 23 });
  assert.equal(old.route, 'review');
  assert.equal(recommendedSettings(old, false), null);
  assert.equal(recommendedSettings({ ...report, recommendedStrength: 23 }, false), null);
});
const viewport = { ...centered, width: 1000, height: 960 };

test('100 percent uses one source pixel per display pixel and panning clamps at the sensor edge', () => {
  const camera = inspectAt(viewport, source, 500, 480);
  const area = { ...viewport, ...camera };
  assert.deepEqual(visiblePixels(area, source), { x: 2500, y: 1520, width: 1000, height: 960, scale: 1 });
  const clamped = pan(area, source, 10_000, 10_000);
  assert.equal(visiblePixels({ ...area, ...clamped }, source).x, 0);
  assert.equal(visiblePixels({ ...area, ...clamped }, source).y, 0);
});

test('190 percent keeps the source under the pointer and uses an existing crop when it covers the view', () => {
  const area = { ...viewport, zoom: 1 };
  const pointer = { x: 743, y: 270 };
  const rect = visiblePixels(area, source, false);
  const next = { ...area, ...zoomAt(area, source, 1.9, pointer.x, pointer.y) };
  const visible = visiblePixels(next, source, false);
  assert.equal(visible.scale, 1.9);
  assert.ok(Math.abs(rect.x + pointer.x - visible.x - pointer.x / visible.scale) < 1e-8);
  assert.ok(Math.abs(rect.y + pointer.y - visible.y - pointer.y / visible.scale) < 1e-8);
  assert.ok(covers({ ...source, sampleScale: 1, x: 2000, y: 1300, pixelWidth: 2100, pixelHeight: 1600 }, next));
  assert.ok(!covers({ ...source, sampleScale: 0.2, x: 0, y: 0, pixelWidth: 6000, pixelHeight: 4000 }, next));
});

test('frame reader accepts split JSON and RGBA payloads on a busy pipe', () => {
  function frame(id, result, payload = Buffer.alloc(0)) {
    const header = Buffer.from(JSON.stringify({ id, result, byteLength: payload.length }));
    const prefix = Buffer.alloc(4);
    prefix.writeUInt32BE(header.length);
    return Buffer.concat([prefix, header, payload]);
  }
  const received = [];
  const reader = new engine.FrameReader((header, payload) => received.push([header.id, header.result, payload]));
  const pixels = Buffer.from([10, 20, 30, 255, 20, 40, 60, 255]);
  const data = Buffer.concat([frame(1, { progress: '图像' }), frame(2, { width: 2 }, pixels), frame(3, {})]);
  for (let start = 0; start < data.length; start += 7) reader.push(data.subarray(start, start + 7));
  assert.deepEqual(received, [[1, { progress: '图像' }, undefined], [2, { width: 2 }, pixels], [3, {}, undefined]]);
  const corrupt = Buffer.alloc(4);
  corrupt.writeUInt32BE(2 ** 24);
  assert.throws(() => reader.push(corrupt), /Invalid engine frame header/);
});
