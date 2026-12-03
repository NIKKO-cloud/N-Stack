export const defaults = Object.freeze({
  mode: 'single', analysisDepth: 'measured', strength: 13, from: 1, to: 22, step: 4,
  algorithm: 'Fast', staticDetail: false, postMergeGain: true,
  exposure: 'LinearFullRange', tile: 'Medium', search: 'Medium', bitDepth: 'Native'
});

const options = {
  mode: ['auto', 'single', 'compare'],
  analysisDepth: ['measured', 'quick'],
  algorithm: ['Fast', 'Higher quality', 'Motion-safe HQ', 'Clean background'],
  exposure: ['LinearFullRange', 'Linear1EV', 'Curve0EV', 'Curve1EV', 'Off'],
  tile: ['Small', 'Medium', 'Large'], search: ['Small', 'Medium', 'Large'], bitDepth: ['Native', '16Bit']
};

export function clamp(number, minimum, maximum) {
  return Math.min(maximum, Math.max(minimum, number));
}

function boundedInteger(input, minimum, maximum, fallback) {
  if (input === '' || input === null || !Number.isFinite(Number(input))) return fallback;
  return clamp(Math.round(Number(input)), minimum, maximum);
}

export function maximumStrength(algorithm) {
  return algorithm === 'Motion-safe HQ' || algorithm === 'Clean background' ? 22 : 23;
}

export function settingsFor(input = {}) {
  const result = { ...defaults };
  for (const [name, values] of Object.entries(options)) {
    if (values.includes(input[name])) result[name] = input[name];
  }
  if (typeof input.staticDetail === 'boolean') result.staticDetail = input.staticDetail;
  if (typeof input.postMergeGain === 'boolean') result.postMergeGain = input.postMergeGain;
  result.strength = boundedInteger(input.strength, 1, maximumStrength(result.algorithm), defaults.strength);
  result.from = boundedInteger(input.from, 1, 22, defaults.from);
  result.to = Math.max(result.from, boundedInteger(input.to, 1, 22, defaults.to));
  result.step = boundedInteger(input.step, 1, 22, defaults.step);
  return result;
}

export function levelsFor(settings) {
  if (settings.mode === 'single') return [settings.strength];
  const levels = [];
  for (let level = settings.from; level <= settings.to; level += settings.step) levels.push(level);
  return levels;
}
