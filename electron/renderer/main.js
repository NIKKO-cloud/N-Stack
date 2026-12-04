import { algorithmPairFor, settingsFor, levelsFor, maximumStrength, supportsStaticDetail, variantSelects } from './model.js';
import { chinese, localize, levelLabel, t } from './labels.js';
import { routeName } from './advice.js';
import { showAdvice, analysisProgress } from './advice-view.js';

localize();
const api = window.burstPhoto;
const byID = id => document.getElementById(id);
const form = byID('settings');
const disableHQSharpening = byID('disable-hq-sharpening');
const refineStaticDetail = byID('static-detail');
const pairControls = ['a', 'b'].map(side => ({
  algorithm: byID('algorithm-' + side), detail: byID('static-detail-' + side),
  detailOption: byID('detail-' + side + '-option'), hint: byID('algorithm-' + side + '-hint'),
  sharpening: byID('disable-hq-sharpening-' + side),
  exposure: form.elements['exposure' + side.toUpperCase()],
  bitDepth: form.elements['bitDepth' + side.toUpperCase()],
  suffix: side.toUpperCase()
}));
for (const { suffix } of pairControls) {
  for (const name of ['algorithm', ...variantSelects]) {
    form.elements[name + suffix].replaceChildren(
      ...Array.from(form.elements[name].options, option => option.cloneNode(true))
    );
  }
}
const notice = byID('notice');
const error = byID('error');
const status = byID('job-status');
const progress = byID('job-progress');
const drop = byID('drop-zone');
const choose = byID('choose-inputs');
const storageKey = 'burst-photo-processing-v1';
let busy = false;
let selection;
let advice;
let adjustedAdviceId;

function setMessage(element, message) {
  element.textContent = message || '';
  element.hidden = !message;
}

function writeSettings(settings) {
  form.elements.strength.max = maximumStrength(settings.algorithm);
  for (const [key, value] of Object.entries(settings)) {
    if (typeof value !== 'boolean') form.elements[key].value = value;
  }
  disableHQSharpening.checked = !settings.postMergeGain;
  refineStaticDetail.checked = settings.staticDetail;
  for (const { suffix, sharpening, detail } of pairControls) {
    sharpening.checked = !settings['postMergeGain' + suffix];
    detail.checked = settings['staticDetail' + suffix];
  }
}

function readSettings() {
  const fields = Object.fromEntries(new FormData(form));
  fields.postMergeGain = !disableHQSharpening.checked;
  fields.staticDetail = refineStaticDetail.checked;
  for (const { suffix, sharpening, detail } of pairControls) {
    fields['postMergeGain' + suffix] = !sharpening.checked;
    fields['staticDetail' + suffix] = detail.checked;
  }
  return fields;
}

function showAlgorithmHint(element, algorithm) {
  setMessage(element, algorithm === 'Motion-safe HQ' ? t('motionHint') :
    algorithm === 'Clean background' ? t('cleanHint') : '');
}

function updateSettings(rewrite) {
  const settings = settingsFor(readSettings());
  form.elements.strength.max = maximumStrength(settings.algorithm);
  if (rewrite) writeSettings(settings);
  const compare = settings.mode === 'compare';
  const compareAlgorithms = settings.mode === 'algorithms';
  const auto = settings.mode === 'auto';
  const motion = settings.algorithm === 'Motion-safe HQ';
  const usesHQ = auto || (!compareAlgorithms && settings.algorithm !== 'Fast' && (compare || settings.strength !== 23));
  const allowsDetail = !auto && !compareAlgorithms && usesHQ && supportsStaticDetail(settings.algorithm);
  const algorithmPair = compareAlgorithms ? algorithmPairFor(settings) : null;
  const invalidPair = compareAlgorithms && !algorithmPair;
  byID('analysis-options').hidden = !auto;
  byID('manual-levels').hidden = auto;
  byID('algorithm-option').hidden = auto || compareAlgorithms;
  byID('algorithm-pair').hidden = !compareAlgorithms;
  byID('algorithm-pair-note').hidden = !invalidPair;
  byID('manual-options').hidden = auto || compareAlgorithms;
  const fresh = advice && advice.gain === settings.postMergeGain && advice.depth === settings.analysisDepth;
  byID('advice-result').hidden = !auto || !fresh;
  byID('advice-changed').hidden = !auto || !advice || fresh;
  byID('run-current').textContent = t(auto ? 'reanalyze' : (compare || compareAlgorithms) ? 'compareCurrent' : 'processCurrent');
  byID('run-current').disabled = busy || invalidPair;
  choose.disabled = busy || invalidPair;
  byID('hq-sharpening-option').hidden = !usesHQ;
  byID('static-detail-option').hidden = !allowsDetail;
  showAlgorithmHint(byID('algorithm-hint'), settings.algorithm);
  for (const { algorithm, detailOption, hint, sharpening, exposure, bitDepth, suffix } of pairControls) {
    detailOption.hidden = !supportsStaticDetail(algorithm.value);
    showAlgorithmHint(hint, algorithm.value);
    sharpening.disabled = algorithm.value === 'Fast';
    const exposureOff = exposure.value === 'Off';
    bitDepth.querySelector('option[value="16Bit"]').disabled = exposureOff;
    bitDepth.value = settings['bitDepth' + suffix];
    bitDepth.title = exposureOff ? t('bitDepthExposure') : '';
  }
  byID('single-level').hidden = compare || compareAlgorithms;
  byID('compare-levels').hidden = !compare;
  byID('algorithm-level').hidden = !compareAlgorithms;
  byID('pair-strength-display').textContent = settings.pairStrength;
  byID('strength-display').textContent = settings.strength === 23 ? t('max') : String(settings.strength);
  byID('level-note').textContent = settings.strength === 23 ? t('maxHint') : t('strengthHint');
  byID('level-plan').textContent = t('planned') + ' · ' + levelsFor(settings).join('  /  ');
  try { localStorage.setItem(storageKey, JSON.stringify(settings)); } catch { /* Profile storage can be read-only. */ }
  if (compareAlgorithms) {
    return { ...settings, strength: settings.pairStrength, algorithmPair };
  }
  // The worker represents motion protection as an option on its HQ algorithm.
  return {
    ...settings, algorithm: motion ? 'Higher quality' : settings.algorithm, motionProtection: motion,
    staticDetail: allowsDetail && settings.staticDetail, postMergeGain: !usesHQ || settings.postMergeGain
  };
}

try {
  writeSettings(settingsFor(JSON.parse(localStorage.getItem(storageKey)) ?? { mode: 'auto' }));
} catch {
  writeSettings(settingsFor({ mode: 'auto' }));
}
updateSettings(false);
form.addEventListener('submit', event => event.preventDefault());
form.addEventListener('input', () => updateSettings(false));
form.addEventListener('change', () => {
  // Moving between fields preserves incomplete numeric edits.
  if (form.elements.from.value && form.elements.to.value && form.elements.step.value) updateSettings(true);
});

function showWarnings(warnings = []) {
  if (warnings.includes('algorithm')) form.elements.algorithm.value = 'Fast';
  if (warnings.includes('exposure')) form.elements.exposure.value = 'Off';
  if (warnings.includes('bitDepth')) form.elements.bitDepth.value = 'Native';
  if (warnings.length) updateSettings(true);
  setMessage(notice, warnings.map(warning => t(warning + 'Fallback')).join(' '));
}

async function processWith(pick, action) {
  if (busy) return;
  const settings = updateSettings(true);
  if (settings.mode === 'algorithms' && !settings.algorithmPair) return;
  const previousStatus = status.textContent;
  busy = true;
  byID('processing-options').disabled = true;
  byID('run-current').disabled = true;
  choose.disabled = true;
  status.textContent = t('reading');
  progress.hidden = false;
  progress.removeAttribute('value');
  setMessage(notice, '');
  setMessage(error, '');
  try {
    if (pick) {
      const chosen = await pick();
      if (!chosen) { status.textContent = previousStatus; return; }
      selection = chosen;
      advice = null;
      adjustedAdviceId = null;
      byID('current-burst').hidden = false;
      byID('saved-result').hidden = true;
      byID('advice-result').hidden = true;
      byID('burst-name').textContent = t('current') + ' · ' + chosen.name + (chosen.count > 1 ? '  (×' + chosen.count + ')' : '');
      byID('burst-name').title = byID('burst-name').textContent;
    }
    if (!selection) return;
    if (!action && settings.mode === 'auto') {
      advice = null;
      adjustedAdviceId = null;
      byID('advice-result').hidden = true;
      byID('advice-changed').hidden = true;
    }
    const adviceId = action ? advice.id : settings.mode === 'compare' ? adjustedAdviceId : null;
    const result = await api.runBurst({ id: selection.id, settings, action, adviceId });
    if (result.advice) {
      advice = { ...result.advice, gain: settings.postMergeGain, depth: settings.analysisDepth };
      showAdvice(advice.report);
      status.textContent = t('analyzed');
    } else if (result.name) {
      status.textContent = t('saved');
      const name = byID('saved-name');
      name.textContent = result.name;
      name.title = result.name;
      byID('saved-result').hidden = false;
    } else {
      status.textContent = t('compareReady');
      byID('saved-result').hidden = true;
    }
    byID('processing-options').disabled = false;
    showWarnings(result.warnings);
  } catch (failure) {
    status.textContent = t('dropHint');
    setMessage(error, failure.message);
  } finally {
    busy = false;
    byID('processing-options').disabled = false;
    progress.hidden = true;
    updateSettings(false);
  }
}

function use(action) {
  setMessage(error, '');
  action().catch(failure => setMessage(error, failure.message));
}

choose.addEventListener('click', () => processWith(() => api.chooseInputs()));
byID('run-current').addEventListener('click', () => processWith());
byID('apply-advice').addEventListener('click', () => processWith(null, 'saveRecommended'));
byID('compare-advice').addEventListener('click', () => processWith(null, 'compareRecommended'));
byID('adjust-advice').addEventListener('click', () => {
  const { settings: recipe, comparisonRange } = advice.report;
  const fields = readSettings();
  const options = recipe ? {
    algorithm: recipe.motionProtection ? 'Motion-safe HQ' : recipe.algorithm, exposure: recipe.exposure,
    tile: recipe.tile, search: recipe.search, bitDepth: recipe.bitDepth, staticDetail: recipe.staticDetail === true
  } : {};
  if (comparisonRange) Object.assign(options, { from: comparisonRange[0], to: comparisonRange[1], step: 1 });
  adjustedAdviceId = recipe ? advice.id : null;
  writeSettings(settingsFor({ ...fields, ...options, mode: 'compare' }));
  updateSettings(true);
  byID('run-current').focus();
});
byID('save-report').addEventListener('click', () => use(async () => {
  const name = await api.saveReport(selection.id, advice.id);
  if (name) setMessage(notice, t('exported') + ' · ' + name);
}));
byID('open-dngs').addEventListener('click', () => use(api.openDNGs));
byID('preview-saved').addEventListener('click', () => use(api.openSingle));
byID('reveal-saved').addEventListener('click', () => use(api.revealSingle));

api.onNotice(message => setMessage(error, message.error));
api.onAdviceInvalidated(id => {
  if (selection?.id === id) {
    advice = null;
    adjustedAdviceId = null;
    byID('advice-result').hidden = true;
    byID('saved-result').hidden = true;
  }
});
api.onProgress(job => {
  if (!busy) return;
  if (job.preliminaryRoute) {
    const parts = [t('preliminary'), routeName(job.preliminaryRoute, chinese)];
    if (job.referenceName) parts.push(t('reference') + ' ' + job.referenceName);
    setMessage(notice, parts.join(' · '));
    return;
  }
  if (job.analysisStage) {
    progress.removeAttribute('value');
    status.textContent = analysisProgress(job.analysisStage);
    return;
  }
  if (job.converting || job.finishing) progress.removeAttribute('value');
  else progress.value = job.fraction;
  const match = /^(Level (\d+)|[AB])\s+·\s+(\d+) of (\d+)/.exec(job.levelStatus || '');
  status.textContent = job.converting ? t('converting') : job.finishing ? t('finishing') :
    match ? (match[2] ? levelLabel(match[2]) : match[1]) + '  ·  ' + match[3] + ' / ' + match[4] : t('processing');
});

window.addEventListener('dragover', event => {
  event.preventDefault();
  event.dataTransfer.dropEffect = choose.disabled ? 'none' : 'copy';
  drop.classList.toggle('drop-target', !choose.disabled && event.dataTransfer.types.includes('Files'));
});
window.addEventListener('dragleave', event => {
  if (!event.relatedTarget) drop.classList.remove('drop-target');
});
window.addEventListener('drop', event => {
  event.preventDefault();
  drop.classList.remove('drop-target');
  if (event.dataTransfer.files.length) {
    const files = Array.from(event.dataTransfer.files);
    processWith(() => api.dropInputFiles(files));
  }
});
