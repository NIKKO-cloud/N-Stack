import { defaults, settingsFor, levelsFor } from './model.js';
import { localize, levelLabel, t } from './labels.js';

localize();
const api = window.burstPhoto;
const byID = id => document.getElementById(id);
const form = byID('settings');
const disableHQSharpening = byID('disable-hq-sharpening');
const notice = byID('notice');
const error = byID('error');
const status = byID('job-status');
const progress = byID('job-progress');
const drop = byID('drop-zone');
const choose = byID('choose-inputs');
const storageKey = 'burst-photo-processing-v1';
let busy = false;

function setMessage(element, message) {
  element.textContent = message || '';
  element.hidden = !message;
}

function writeSettings({ postMergeGain, ...fields }) {
  for (const [key, value] of Object.entries(fields)) form.elements[key].value = value;
  disableHQSharpening.checked = !postMergeGain;
}

function updateSettings(rewrite) {
  const values = Object.fromEntries(new FormData(form));
  const settings = settingsFor({ ...values, postMergeGain: !disableHQSharpening.checked });
  if (rewrite) writeSettings(settings);
  const compare = settings.mode === 'compare';
  const usesHQ = settings.algorithm === 'Higher quality' && (compare || settings.strength !== 23);
  byID('hq-sharpening-option').hidden = !usesHQ;
  byID('single-level').hidden = compare;
  byID('compare-levels').hidden = !compare;
  byID('strength-display').textContent = settings.strength === 23 ? t('max') : String(settings.strength);
  byID('level-note').textContent = settings.strength === 23 ? t('maxHint') : t('strengthHint');
  byID('level-plan').textContent = t('planned') + ' · ' + levelsFor(settings).join('  /  ');
  try { localStorage.setItem(storageKey, JSON.stringify(settings)); } catch { /* Profile storage can be read-only. */ }
  // Keep the user's HQ preference even while a Fast or average job is selected.
  return usesHQ ? settings : { ...settings, postMergeGain: true };
}

try {
  writeSettings(settingsFor(JSON.parse(localStorage.getItem(storageKey)) ?? {}));
} catch {
  writeSettings(defaults);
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

async function processWith(action) {
  if (busy) return;
  const settings = updateSettings(true);
  busy = true;
  byID('processing-options').disabled = true;
  choose.disabled = true;
  status.textContent = t('reading');
  progress.hidden = false;
  progress.removeAttribute('value');
  setMessage(notice, '');
  setMessage(error, '');
  try {
    const result = await action(settings);
    if (!result) status.textContent = byID('saved-result').hidden ? t('dropHint') : t('saved');
    else if (result.name) {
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
    showWarnings(result?.warnings);
  } catch (failure) {
    status.textContent = t('dropHint');
    setMessage(error, failure.message);
  } finally {
    busy = false;
    choose.disabled = false;
    byID('processing-options').disabled = false;
    progress.hidden = true;
  }
}

function use(action) {
  setMessage(error, '');
  action().catch(failure => setMessage(error, failure.message));
}

choose.addEventListener('click', () => processWith(settings => api.chooseInputs(settings)));
byID('open-dngs').addEventListener('click', () => use(api.openDNGs));
byID('preview-saved').addEventListener('click', () => use(api.openSingle));
byID('reveal-saved').addEventListener('click', () => use(api.revealSingle));

api.onNotice(message => setMessage(error, message.error));
api.onProgress(job => {
  if (!busy) return;
  if (job.converting || job.finishing) progress.removeAttribute('value');
  else progress.value = job.fraction;
  const match = /Level (\d+)\s+·\s+(\d+) of (\d+)/.exec(job.levelStatus || '');
  status.textContent = job.converting ? t('converting') : job.finishing ? t('finishing') :
    match ? levelLabel(match[1]) + '  ·  ' + match[2] + ' / ' + match[3] : t('processing');
});

window.addEventListener('dragover', event => {
  event.preventDefault();
  event.dataTransfer.dropEffect = busy ? 'none' : 'copy';
  drop.classList.toggle('drop-target', !busy && event.dataTransfer.types.includes('Files'));
});
window.addEventListener('dragleave', event => {
  if (!event.relatedTarget) drop.classList.remove('drop-target');
});
window.addEventListener('drop', event => {
  event.preventDefault();
  drop.classList.remove('drop-target');
  if (event.dataTransfer.files.length) {
    const files = Array.from(event.dataTransfer.files);
    processWith(settings => api.dropInputFiles(files, settings));
  }
});
