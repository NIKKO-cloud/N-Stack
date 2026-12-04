import { clamp } from './model.js';
import { algorithmLabel, exportLabel, levelLabel, localize, sideLabel, t } from './labels.js';
import { centered, covers, inspectAt, pan, visiblePixels, zoomAt } from './viewport.js';

localize();
const api = window.burstPhoto;
const byID = id => document.getElementById(id);
const exportButton = byID('export');
const exportAll = byID('export-all');
const exportStatus = byID('export-status');
const revealExport = byID('reveal-export');
const zoomControl = byID('zoom');
const customZoom = byID('custom-zoom');
const layoutButtons = [...byID('layout').querySelectorAll('button')];
const entries = new Map();
const sides = ['a', 'b'];
const panels = Object.fromEntries(sides.map(side => {
  const element = byID('pane-' + side);
  const canvas = byID('canvas-' + side);
  const name = sideLabel(side.toUpperCase());
  const pick = byID('choose-' + side);
  const select = byID('active-' + side);
  const edges = [...element.querySelectorAll('.edge')];
  element.setAttribute('aria-label', name);
  pick.setAttribute('aria-label', name);
  select.setAttribute('aria-label', name);
  canvas.setAttribute('aria-label', name + '. ' + t('canvasHint'));
  for (const edge of edges) {
    const label = t(edge.dataset.step === '-1' ? 'previous' : 'next');
    edge.setAttribute('aria-label', label);
    edge.title = label;
  }
  return [side, {
    element, canvas, context: canvas.getContext('2d', { alpha: false }),
    message: byID('message-' + side), select, pick, edges
  }];
}));

let files = [];
let generated = false;
let fixedPair = false;
let separateExposure = false;
let active = 'b';
let layout = 'both';
const selected = { a: 0, b: 1 };
let camera = { ...centered };
let geometry;
let drawPending = false;
let pending = false;
let detailTimer;
let detailAfter = 0;
let saving = false;
let closed = false;

function showMessage(id, message) {
  const element = byID(id);
  element.textContent = message || '';
  element.hidden = !message;
}

function key(index, reference) { return index + '/' + (separateExposure ? index : reference); }

function referenceIndex() {
  if (layout !== 'b' || entries.get(key(selected.a, selected.a))?.overview) return selected.a;
  return selected.b;
}

function entry(side) { return entries.get(key(selected[side], referenceIndex())); }

function equalSizes() {
  const a = entry('a')?.overview;
  const b = entry('b')?.overview;
  return !a || !b || (a.sourceWidth === b.sourceWidth && a.sourceHeight === b.sourceHeight);
}

function mismatch(side) { return side === 'b' && layout === 'both' && !equalSizes(); }

function visibleSides() { return layout === 'both' ? sides : [layout]; }
function area() { return { ...geometry, ...camera }; }

function releaseFrames(value) {
  value.overview?.bitmap.close();
  value.detail?.bitmap.close();
}

function refreshSelection() {
  const reference = referenceIndex();
  const keep = new Set(sides.map(side => key(selected[side], reference)));
  for (const [id, value] of entries) {
    if (!keep.has(id)) {
      releaseFrames(value);
      entries.delete(id);
    }
  }
  for (const side of sides) {
    const panel = panels[side];
    panel.select.setAttribute('aria-pressed', String(active === side));
    panel.pick.value = selected[side];
    panel.element.hidden = layout !== 'both' && layout !== side;
    panel.edges.forEach(edge => { edge.hidden = !canStep(side, Number(edge.dataset.step)); });
  }
  for (const button of layoutButtons) {
    button.setAttribute('aria-pressed', String(button.dataset.layout === layout));
  }
  updateExport();
  measure();
  requestDraw();
}

function measure() {
  if (!files.length) return;
  const visible = visibleSides();
  const dimensions = visible.map(side => {
    const panel = panels[side];
    panel.bounds = panel.element.getBoundingClientRect();
    return panel.bounds;
  });
  const w = Math.min(...dimensions.map(rect => rect.width));
  const h = Math.min(...dimensions.map(rect => rect.height));
  if (w < 1 || h < 1) return;
  const scale = Math.min(devicePixelRatio, 8192 / w, 8192 / h, Math.sqrt(16_777_216 / (w * h)));
  const width = Math.max(1, Math.floor(w * scale + 0.00001));
  const height = Math.max(1, Math.floor(h * scale + 0.00001));
  const resized = geometry?.width !== width || geometry?.height !== height;
  geometry = { width, height };
  for (const side of sides) {
    const canvas = panels[side].canvas;
    const shown = visible.includes(side);
    const canvasWidth = shown ? width : 1;
    const canvasHeight = shown ? height : 1;
    if (canvas.width !== canvasWidth) canvas.width = canvasWidth;
    if (canvas.height !== canvasHeight) canvas.height = canvasHeight;
  }
  if (resized) updateView();
}

function updateExport() {
  exportAll.hidden = !generated || files.length < 2;
  exportAll.disabled = saving;
  exportButton.textContent = saving ? t('exporting') : exportLabel(files.length > 1 ? active.toUpperCase() : null);
  exportButton.disabled = !files[selected[active]] || saving || (!generated && (!entry(active)?.overview || mismatch(active)));
  exportButton.title = files[selected[active]]?.name ? files[selected[active]].name + ' · ⌘S' : '';
}

function updateView() {
  detailAfter = performance.now() + 100;
  requestDraw();
}

function showZoom() {
  const preset = camera.zoom === null ? 'fit' : String(camera.zoom);
  const custom = !['fit', '0.5', '1', '2', '4'].includes(preset);
  if (customZoom.hidden === custom) customZoom.hidden = !custom;
  if (custom) {
    const label = Math.round(camera.zoom * 100) + '%';
    if (customZoom.textContent !== label) customZoom.textContent = label;
  }
  const value = custom ? 'custom' : preset;
  if (zoomControl.value !== value) zoomControl.value = value;
}

function requestDraw() {
  if (drawPending || closed) return;
  drawPending = true;
  requestAnimationFrame(() => {
    drawPending = false;
    if (!geometry || closed) return;
    showZoom();
    const view = area();
    for (const side of visibleSides()) drawPanel(side, view);
    schedule();
  });
}

function paint(ctx, frame, view) {
  if (!frame) return;
  const rect = visiblePixels(view, frame);
  const x = Math.max(rect.x, frame.x);
  const y = Math.max(rect.y, frame.y);
  const w = Math.min(rect.x + rect.width, frame.x + frame.pixelWidth) - x;
  const h = Math.min(rect.y + rect.height, frame.y + frame.pixelHeight) - y;
  if (w <= 0 || h <= 0) return;
  const sx = frame.width / frame.pixelWidth;
  const sy = frame.height / frame.pixelHeight;
  const dx = (view.width - rect.width * rect.scale) / 2 + (x - rect.x) * rect.scale;
  const dy = (view.height - rect.height * rect.scale) / 2 + (y - rect.y) * rect.scale;
  ctx.imageSmoothingEnabled = frame.sampleScale < 1 || rect.scale < 1;
  ctx.drawImage(frame.bitmap, (x - frame.x) * sx, (y - frame.y) * sy, w * sx, h * sy,
    dx, dy, w * rect.scale, h * rect.scale);
}

function drawPanel(side, view) {
  const { context: ctx, message } = panels[side];
  const value = entry(side);
  ctx.fillStyle = '#0f1012';
  ctx.fillRect(0, 0, view.width, view.height);
  const dimensionsError = mismatch(side);
  if (!dimensionsError) {
    if (covers(value?.detail, view)) {
      paint(ctx, value.detail, view);
    } else {
      paint(ctx, value?.overview, view);
      if (!covers(value?.overview, view) && value?.detail) paint(ctx, value.detail, view);
    }
  }
  const detailNeeded = !covers(value?.overview, view) && !covers(value?.detail, view);
  const detailError = value?.detailError && value.detailError.viewKey === JSON.stringify(view) ? value.detailError.message : '';
  const messageText = dimensionsError ? t('dimensions') :
    value?.error || detailError || (!value?.overview ? t('loading') : detailNeeded ? t('loadingDetail') : '');
  if (message.textContent !== messageText) message.textContent = messageText;
  const hidden = !messageText;
  if (message.hidden !== hidden) message.hidden = hidden;
  const detail = String(Boolean(value?.overview && !dimensionsError && detailNeeded));
  if (message.dataset.detail !== detail) message.dataset.detail = detail;
}

async function loadFrame(index, reference, view, value, useOverview) {
  const id = key(index, reference);
  try {
    const { rgba, ...frame } = await api.frame(index, reference, view);
    if (entries.get(id) !== value || closed) return;
    if (!rgba || rgba.length !== frame.width * frame.height * 4) throw new Error('Invalid preview pixels.');
    const pixels = new Uint8ClampedArray(rgba.buffer, rgba.byteOffset, rgba.byteLength);
    frame.bitmap = await createImageBitmap(new ImageData(pixels, frame.width, frame.height));
    if (entries.get(id) !== value || closed) {
      frame.bitmap.close();
      return;
    }
    const slot = useOverview ? 'overview' : 'detail';
    value[slot]?.bitmap.close();
    value[slot] = frame;
    value.detailError = null;
  } catch (error) {
    if (useOverview) value.error = error.message;
    else value.detailError = { viewKey: JSON.stringify(view), message: error.message };
  }
}

function schedule() {
  if (pending || !geometry || !files.length || closed) return;
  const reference = referenceIndex();
  const indices = [...new Set(visibleSides().map(side => selected[side]))];
  const batch = [];
  for (const index of indices) {
    const id = key(index, reference);
    if (!entries.has(id)) entries.set(id, {});
    batch.push({ index, value: entries.get(id) });
  }
  const overview = batch.filter(({ value }) => !value.overview && !value.error);
  const view = area();
  let work = overview;
  let requestedArea = view;
  if (overview.length) {
    requestedArea = { ...centered, width: Math.min(1440, view.width), height: Math.min(1200, view.height) };
  } else {
    work = batch.filter(({ index, value }) => value.overview &&
      !(layout === 'both' && index === selected.b && !equalSizes()) &&
      !covers(value.detail, view) && !covers(value.overview, view) &&
      value.detailError?.viewKey !== JSON.stringify(view));
    if (!work.length) return;
    if (performance.now() < detailAfter) {
      if (detailTimer === undefined) {
        detailTimer = setTimeout(() => {
          detailTimer = undefined;
          schedule();
        }, detailAfter - performance.now());
      }
      return;
    }
  }
  pending = true;
  Promise.all(work.map(({ index, value }) => loadFrame(index, reference, requestedArea, value, overview.length > 0)))
    .finally(() => {
      pending = false;
      if (closed) return;
      updateExport();
      requestDraw();
    });
}

function selectSide(side) {
  if (active === side && (layout === 'both' || layout === side)) return;
  active = side;
  if (layout !== 'both') layout = side;
  refreshSelection();
}

function canStep(side, direction) {
  const next = selected[side] + direction;
  return !fixedPair && files.length > 1 && next >= 0 && next < files.length;
}

function step(side, direction) {
  if (!canStep(side, direction)) return;
  const next = selected[side] + direction;
  const other = side === 'a' ? 'b' : 'a';
  if (layout !== 'both' && next === selected[other]) {
    selectSide(other);
  } else {
    active = side;
    selected[side] = next;
    refreshSelection();
  }
}

function panelPoint(panel, event) {
  const rect = panel.bounds;
  return { x: (event.clientX - rect.left) * geometry.width / rect.width,
    y: (event.clientY - rect.top) * geometry.height / rect.height, rect };
}

function wireInteractions(side) {
  const panel = panels[side];
  const { canvas } = panel;
  panel.select.addEventListener('click', () => selectSide(side));
  panel.pick.addEventListener('change', () => {
    selected[side] = Number(panel.pick.value);
    active = side;
    if (layout !== 'both') layout = side;
    refreshSelection();
  });
  for (const edge of panel.edges) {
    edge.addEventListener('click', () => step(side, Number(edge.dataset.step)));
  }
  let anchor;
  canvas.addEventListener('pointerdown', event => {
    if (event.button !== 0 || !geometry) return;
    canvas.focus({ preventScroll: true });
    selectSide(side);
    anchor = { pointer: event.pointerId, x: event.clientX, y: event.clientY, dragged: false };
    canvas.setPointerCapture(event.pointerId);
  });
  canvas.addEventListener('pointermove', event => {
    if (!anchor || event.pointerId !== anchor.pointer || !geometry) return;
    const dx = event.clientX - anchor.x;
    const dy = event.clientY - anchor.y;
    if (!anchor.dragged && Math.hypot(dx, dy) < 3) return;
    anchor.x = event.clientX;
    anchor.y = event.clientY;
    anchor.dragged = true;
    const source = entry(side)?.overview;
    if (!source || mismatch(side) || camera.zoom === null) return;
    const rect = panel.bounds;
    canvas.classList.add('dragging');
    camera = pan(area(), source, dx * geometry.width / rect.width, dy * geometry.height / rect.height);
    updateView();
  });
  canvas.addEventListener('pointerup', event => {
    if (!anchor || event.pointerId !== anchor.pointer || !geometry) return;
    const moved = anchor.dragged;
    anchor = null;
    canvas.classList.remove('dragging');
    if (moved) return;
    const { x, y, rect } = panelPoint(panel, event);
    if (x < 0 || x > geometry.width || y < 0 || y > geometry.height) return;
    const edge = Math.min(52, rect.width * 0.13);
    const cssX = event.clientX - rect.left;
    if (cssX <= edge && canStep(side, -1)) return step(side, -1);
    if (cssX >= rect.width - edge && canStep(side, 1)) return step(side, 1);
    const source = entry(side)?.overview;
    const next = source && !mismatch(side) && inspectAt(area(), source, x, y);
    if (next) {
      camera = next;
      updateView();
    }
  });
  for (const type of ['pointercancel', 'lostpointercapture']) {
    canvas.addEventListener(type, () => {
      anchor = null;
      canvas.classList.remove('dragging');
    });
  }
  canvas.addEventListener('wheel', event => {
    event.preventDefault();
    const source = entry(side)?.overview;
    if (!source || !geometry || mismatch(side) || !event.deltaY) return;
    selectSide(side);
    const { x, y } = panelPoint(panel, event);
    const multiplier = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? 100 : 1;
    const factor = Math.exp(clamp(-event.deltaY * multiplier * 0.004, -1, 1));
    const next = zoomAt(area(), source, factor, x, y);
    if (next) {
      camera = next;
      updateView();
    }
  }, { passive: false });
}

async function exportDNG(all = false) {
  if (saving || (all ? !generated || files.length < 2 : exportButton.disabled)) return;
  const index = all ? 'all' : selected[active];
  saving = true;
  showMessage('compare-error', '');
  updateExport();
  try {
    const result = await api.export(index);
    if (result) {
      exportStatus.textContent = t('exported') + ' · ' + result.name;
      exportStatus.title = result.name;
      revealExport.hidden = false;
    }
  } catch (error) {
    showMessage('compare-error', error.message);
  } finally {
    saving = false;
    updateExport();
  }
}

async function initialize() {
  const session = await api.comparison();
  files = session.files;
  generated = session.candidates;
  const pair = session.algorithmPair;
  fixedPair = pair?.length === 2 && files.length === 2;
  separateExposure = fixedPair && pair[0].exposure !== pair[1].exposure;
  if (fixedPair) exportAll.textContent = t('exportBoth');
  if (files.length < 2) {
    selected.b = 0;
    active = layout = 'a';
    document.querySelector('.compare-header').classList.add('one-image');
    byID('slot-b').hidden = true;
    byID('layout').hidden = true;
    panels.a.select.hidden = true;
  }
  byID('layout').setAttribute('aria-label', t('view'));
  zoomControl.setAttribute('aria-label', t('zoom'));
  for (const [index, side] of sides.entries()) {
    const panel = panels[side];
    if (fixedPair) {
      const recipe = pair[index];
      const other = pair[1 - index];
      const label = [algorithmLabel(recipe.algorithm), levelLabel(files[index].level)];
      const exposureLabels = { Off: 'off', LinearFullRange: 'linear', Linear1EV: 'linearPlus',
        Curve0EV: 'curve', Curve1EV: 'curvePlus' };
      const parameters = [
        ['postMergeGain', recipe.algorithm === 'Fast' ? '' : t(recipe.postMergeGain ? 'gainOn' : 'gainOff')],
        ['exposure', t('exposure') + ' · ' + t(exposureLabels[recipe.exposure])],
        ['tile', t('tile') + ' · ' + t(recipe.tile.toLowerCase())],
        ['search', t('search') + ' · ' + t(recipe.search.toLowerCase())],
        ['bitDepth', t('bitDepth') + ' · ' + t(recipe.bitDepth === 'Native' ? 'native' : 'sixteen')]
      ];
      if (recipe.staticDetail) label.push(t('referenceDetail'));
      else if (other.staticDetail && recipe.algorithm === other.algorithm) label.push(t('detailOff'));
      const name = byID('name-' + side);
      name.title = [...label, ...parameters.map(([, value]) => value).filter(Boolean)].join('\n');
      if (recipe.algorithm === other.algorithm && recipe.staticDetail === other.staticDetail) {
        const firstDifference = parameters.find(([field]) => recipe[field] !== other[field]);
        if (firstDifference) label.push(firstDifference[1]);
      }
      name.textContent = label.join(' · ');
      name.hidden = false;
      panel.pick.hidden = true;
      panel.element.setAttribute('aria-labelledby', name.id);
    } else {
      panel.pick.replaceChildren(...files.map(file => {
        const label = file.level === null ? file.name : levelLabel(file.level);
        const option = new Option(label, file.index);
        option.title = file.name;
        return option;
      }));
    }
    wireInteractions(side);
  }
  showMessage('compare-notice', session.issue);
  new ResizeObserver(measure).observe(byID('stage'));
  window.addEventListener('resize', measure);
  refreshSelection();
}

for (const button of layoutButtons) {
  button.addEventListener('click', () => {
    layout = button.dataset.layout;
    if (layout !== 'both') active = layout;
    refreshSelection();
  });
}
zoomControl.addEventListener('change', () => {
  if (zoomControl.value === 'fit') camera = { ...centered };
  else if (zoomControl.value !== 'custom') camera = { ...camera, zoom: Number(zoomControl.value) };
  updateView();
});
exportButton.addEventListener('click', () => exportDNG());
exportAll.addEventListener('click', () => exportDNG(true));
revealExport.addEventListener('click', () => api.revealExport().catch(error => showMessage('compare-error', error.message)));
window.addEventListener('keydown', event => {
  if ((event.metaKey || event.ctrlKey) && !event.altKey && !event.shiftKey && event.key.toLowerCase() === 's') {
    event.preventDefault();
    if (!event.repeat) exportDNG();
    return;
  }
  if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey ||
      ['INPUT', 'SELECT', 'TEXTAREA'].includes(event.target.tagName)) return;
  if (event.key === 'ArrowLeft' || event.key === 'ArrowRight') {
    event.preventDefault();
    const previous = event.key === 'ArrowLeft';
    if (fixedPair) selectSide(previous ? 'a' : 'b');
    else step(active, previous ? -1 : 1);
  } else if (event.code === 'Space' && files.length > 1 && event.target.tagName !== 'BUTTON') {
    event.preventDefault();
    if (!event.repeat) selectSide(active === 'a' ? 'b' : 'a');
  }
});
window.addEventListener('dragover', event => { event.preventDefault(); event.dataTransfer.dropEffect = 'copy'; });
window.addEventListener('drop', event => {
  event.preventDefault();
  const files = Array.from(event.dataTransfer.files);
  if (files.length) api.openDropped(files).catch(error => showMessage('compare-error', error.message));
});
window.addEventListener('pagehide', () => {
  closed = true;
  clearTimeout(detailTimer);
  for (const value of entries.values()) releaseFrames(value);
  entries.clear();
});
initialize().catch(error => showMessage('compare-error', error.message));
