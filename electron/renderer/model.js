export const defaults = Object.freeze({
  mode: 'single', analysisDepth: 'measured', strength: 13, from: 1, to: 22, step: 4,
  algorithm: 'Fast', staticDetail: false, postMergeGain: true,
  algorithmA: 'Higher quality', algorithmB: 'Motion-safe HQ', pairStrength: 13,
  staticDetailA: false, staticDetailB: false,
  exposure: 'LinearFullRange', tile: 'Medium', search: 'Medium', bitDepth: 'Native'
});

const algorithms = ['Fast', 'Higher quality', 'Motion-safe HQ', 'Clean background'];
const options = {
  mode: ['auto', 'single', 'compare', 'algorithms'],
  analysisDepth: ['measured', 'quick'],
  algorithm: algorithms, algorithmA: algorithms, algorithmB: algorithms,
  exposure: ['LinearFullRange', 'Linear1EV', 'Curve0EV', 'Curve1EV', 'Off'],
  tile: ['Small', 'Medium', 'Large'], search: ['Small', 'Medium', 'Large'], bitDepth: ['Native', '16Bit']
};

export const variantSelects = ['exposure', 'tile', 'search', 'bitDepth'];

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

export function supportsStaticDetail(algorithm) {
  return algorithm === 'Higher quality' || algorithm === 'Motion-safe HQ';
}

export function settingsFor(input = {}) {
  const result = { ...defaults };
  for (const [name, values] of Object.entries(options)) {
    if (values.includes(input[name])) result[name] = input[name];
  }
  for (const name of ['staticDetail', 'postMergeGain', 'staticDetailA', 'staticDetailB']) {
    if (typeof input[name] === 'boolean') result[name] = input[name];
  }
  for (const side of ['A', 'B']) {
    // Older profiles stored these controls once for the whole comparison.
    for (const name of variantSelects) {
      const field = name + side;
      result[field] = options[name].includes(input[field]) ? input[field] : result[name];
    }
    if (result['exposure' + side] === 'Off') result['bitDepth' + side] = 'Native';
    const gain = input['postMergeGain' + side];
    result['postMergeGain' + side] = typeof gain === 'boolean' ? gain : result.postMergeGain;
  }
  result.strength = boundedInteger(input.strength, 1, maximumStrength(result.algorithm), defaults.strength);
  result.pairStrength = boundedInteger(input.pairStrength ?? input.strength, 1, 22, defaults.pairStrength);
  result.from = boundedInteger(input.from, 1, 22, defaults.from);
  result.to = Math.max(result.from, boundedInteger(input.to, 1, 22, defaults.to));
  result.step = boundedInteger(input.step, 1, 22, defaults.step);
  return result;
}

export function levelsFor(settings) {
  if (settings.mode === 'single') return [settings.strength];
  if (settings.mode === 'algorithms') return [settings.pairStrength];
  const levels = [];
  for (let level = settings.from; level <= settings.to; level += settings.step) levels.push(level);
  return levels;
}

export function algorithmPairFor(settings) {
  const pair = ['A', 'B'].map(side => {
    const algorithm = settings['algorithm' + side];
    const recipe = {
      algorithm, staticDetail: supportsStaticDetail(algorithm) && settings['staticDetail' + side],
      postMergeGain: algorithm === 'Fast' || settings['postMergeGain' + side]
    };
    for (const name of variantSelects) recipe[name] = settings[name + side];
    return recipe;
  });
  const [a, b] = pair;
  return Object.keys(a).some(name => a[name] !== b[name]) ? pair : null;
}
