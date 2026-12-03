const routes = {
  review: ['建议手动比较', 'Compare manually'],
  tripodAverage: ['三脚架静态平均', 'Tripod average'],
  alignedHQ: ['高质量配准融合', 'Aligned HQ'],
  motionProtectedHQ: ['运动保护 HQ', 'Motion-safe HQ']
};

const reasons = {
  duplicateInputs: ['输入中有重复文件', 'The burst contains duplicate files'],
  unsupportedCFA: ['当前诊断支持 Bayer RAW', 'Diagnosis requires a Bayer sensor layout'],
  smallImage: ['画幅太小', 'The image is too small to measure'],
  missingCalibration: ['传感器黑白电平无效', 'Valid sensor black and white levels are missing'],
  limitedSharpnessEvidence: ['缺少可比较单帧清晰度的纹理', 'Too few textured areas to compare frame sharpness'],
  sharperOrSaferReference: ['时间中点附近有更清晰或高光更完整的帧', 'A nearby frame has sharper detail or better highlights'],
  bracketedExposure: ['包围曝光，优先保住高光', 'Bracketed exposures favor a reference that preserves highlights'],
  captureOrderReference: ['按拍摄时间选取了更靠近中点的帧', 'Capture times identify a reference closer to the middle'],
  noUsableSamples: ['采样区没有足够的有效信号', 'The sample regions contain too little usable signal'],
  illuminationChanged: ['帧间亮度变化明显', 'Illumination changes between frames'],
  insufficientDistributedMatches: ['画面中可靠的配准纹理太少', 'Too few distributed matches to establish camera motion'],
  partialCameraCoverage: ['只有部分帧能可靠估计相机位移', 'Camera motion could be estimated for only part of the burst'],
  stationaryAtMeasuredScales: ['采样区域在所测尺度上稳定', 'The sampled regions are stable at the measured scales'],
  localizedTemporalDisagreement: ['扣除相机位移后仍有局部运动', 'Local motion remains after accounting for camera displacement'],
  alignmentPreferred: ['帧间位移或局部差异影响直接平均', 'Frame displacement or local differences would affect an unaligned average'],
  repeatableSubpixelFeatures: ['静止区域有可重复跟踪的亚像素特征', 'Static texture supports subpixel refinement'],
  insufficientComparisonRegions: ['缺少可用于比较档位的裁片', 'Too few usable regions to compare strengths'],
  inspectTradeoff: ['试算未找到同时兼顾噪声、纹理和运动边缘的档位', 'Compare the trade-off between noise, texture and moving edges'],
  incompleteStrengthMeasurements: ['部分档位试算未完成', 'Some strength measurements did not finish'],
  averageLosesMeasuredTexture: ['平均后的实测纹理下降', 'Averaging reduced measured texture'],
  fullFrameCheckIncomplete: ['全幅运动检查未通过，建议人工比较', 'The full-frame motion check could not confirm a static burst']
};

export function routeName(code, chinese) { return (routes[code] || routes.review)[chinese ? 0 : 1]; }
export function reasonText(code, chinese) { return reasons[code]?.[chinese ? 0 : 1] || code; }

export function verifiedAdvice(report) {
  if (report.route !== 'tripodAverage' || report.fullFrameCheck?.changedWindows === 0) return report;
  // Standalone workers from before the full-frame check can still report measurements.
  const { settings, recommendedStrength, comparisonRange, ...observations } = report;
  return { ...observations, route: 'review', confidence: 'low',
    reasons: [...report.reasons.filter(reason => reason !== 'stationaryAtMeasuredScales'), 'fullFrameCheckIncomplete'] };
}

export function recommendedSettings(report, compare) {
  if (!report?.settings || report.route === 'review') return null;
  if (!compare) {
    const level = report.recommendedStrength;
    if (!Number.isInteger(level) || level < 1 || level > 23) return null;
    if (level === 23 && (report.route !== 'tripodAverage' || report.fullFrameCheck?.changedWindows !== 0)) return null;
    return { ...report.settings, mode: 'single', strength: level };
  }
  const [from, to] = report.comparisonRange || [];
  if (!Number.isInteger(from) || !Number.isInteger(to) || from < 1 || from >= to || to > 22) return null;
  return { ...report.settings, mode: 'compare', from, to, step: 1 };
}
