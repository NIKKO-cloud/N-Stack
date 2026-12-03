import { chinese, levelLabel, t } from './labels.js';
import { recommendedSettings, routeName, reasonText } from './advice.js';

const byID = id => document.getElementById(id);
const percent = value => Number.isFinite(value) ? Math.round(value * 100) + '%' : '—';

export function analysisProgress(stage) {
  if (stage === 'Reading RAW frames') return t('reading');
  if (stage === 'Measuring camera and local motion') return t('analyzeMotion');
  if (stage === 'Checking the full RAW frame for local motion') return t('scanFrame');
  if (stage === 'Measuring original HQ at level 22') return t('measureHQ');
  const level = /^Measuring level (\d+)$/.exec(stage);
  return level ? (chinese ? '正在试算第 ' + level[1] + ' 档…' : 'Measuring level ' + level[1] + '…') : stage;
}

export function showAdvice(report) {
  const single = recommendedSettings(report, false);
  const range = recommendedSettings(report, true);
  const route = routeName(report.route, chinese);
  byID('advice-title').textContent = single ? route + ' · ' + levelLabel(single.strength) : route;
  const summary = [report.frames + ' ' + t('frames'), t(report.confidence)];
  if (report.referenceName) summary.push(t('reference') + ' ' + report.referenceName);
  if (report.settings?.staticDetail) summary.push(t('referenceDetail'));
  if (report.settings?.postMergeGain === false) summary.push(t('gainOff'));
  byID('advice-summary').textContent = summary.join(' · ');
  const reasons = report.reasons.map(reason => reasonText(reason, chinese));
  const reason = report.reasons.find(code => ['localizedTemporalDisagreement', 'stationaryAtMeasuredScales', 'alignmentPreferred'].includes(code));
  const finding = reason ? reasonText(reason, chinese) : reasons.at(-1);
  byID('advice-reason').textContent = [finding, single ? '' : t('noStrength')].filter(Boolean).join(chinese ? '。' : '. ');
  byID('apply-advice').hidden = !single;
  byID('compare-advice').hidden = !range;
  if (range) byID('compare-advice').textContent = chinese ? '比较 ' + range.from + '–' + range.to + ' 档' : 'Compare levels ' + range.from + '–' + range.to;

  const notes = [...reasons];
  if (report.settings) notes.push(t('recipeOutput'));
  if (report.maxCameraShiftPixels != null) notes.push((chinese ? '最大估计位移 ' : 'Maximum estimated shift ') + report.maxCameraShiftPixels.toFixed(2) + ' px');
  const scan = report.fullFrameCheck;
  if (scan) {
    notes.push(chinese ? '全幅复核发现 ' + scan.changedWindows + ' / ' + scan.checkedWindows + ' 个窗口有变化'
      : 'Full-frame check found changes in ' + scan.changedWindows + ' of ' + scan.checkedWindows + ' windows');
    if (scan.witnesses.length) notes.push('RAW (x, y) · ' + scan.witnesses.map(({area}) => '(' + area.x + ', ' + area.y + ')').join(', '));
  }
  if (report.originalHQ22?.trailFraction != null) notes.push((chinese ? '同主帧原版 HQ 22 档的边缘混入 ' : 'Original HQ level 22 edge mixing ') + percent(report.originalHQ22.trailFraction));
  if (report.probeIssue) notes.push(levelLabel(report.failedProbeLevel) + ' · ' + report.probeIssue);
  byID('advice-evidence').replaceChildren(...notes.map(note => {
    const item = document.createElement('li');
    item.textContent = note;
    return item;
  }));
  const table = byID('probe-table');
  table.hidden = !report.probes.length;
  table.tBodies[0].replaceChildren();
  for (const probe of report.probes) {
    const row = table.tBodies[0].insertRow();
    for (const value of [probe.level, percent(probe.noiseRatio), percent(probe.textureRatio), percent(probe.trailFraction)]) {
      row.insertCell().textContent = value;
    }
  }
  byID('advice-details').open = false;
}
