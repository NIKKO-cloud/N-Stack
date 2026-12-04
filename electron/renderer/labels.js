export const chinese = navigator.language.toLowerCase().startsWith('zh');

const translations = {
  openDNGs: ['打开 DNG…', 'Open DNGs…'],
  dropTitle: ['拖入一组 RAW 照片', 'Drop a RAW burst'], dropHint: ['可选多张照片，也可拖入一个文件夹。', 'Choose photos or drop a folder.'],
  choose: ['选择…', 'Choose…'], preview: ['预览', 'Preview'], finder: ['在 Finder 中显示', 'Show in Finder'],
  settings: ['处理设置', 'Processing settings'], single: ['单张 DNG', 'Single DNG'],
  compare: ['多档对比', 'Compare levels'], strength: ['降噪强度', 'Noise reduction'],
  compareAlgorithms: ['算法对比', 'Compare algorithms'], sharedStrength: ['共同降噪档位', 'Shared denoising level'],
  algorithmA: ['算法 A', 'Algorithm A'], algorithmB: ['算法 B', 'Algorithm B'],
  differentAlgorithms: ['请更改任意一侧的算法或至少一项处理参数。', 'Change the algorithm or at least one processing setting on either side.'],
  advisor: ['自动建议', 'Auto advice'], analysis: ['诊断方式', 'Analysis'],
  measured: ['推荐算法并试算强度', 'Method and strength trials'], quick: ['快速判断算法', 'Quick method check'],
  current: ['当前连拍', 'Current burst'], reanalyze: ['分析这组', 'Analyze this burst'],
  processCurrent: ['合成这组', 'Process this burst'], compareCurrent: ['比较这组', 'Compare this burst'],
  analyzed: ['诊断完成', 'Analysis complete'], saveRecommended: ['保存推荐 DNG', 'Save recommended DNG'],
  preliminary: ['初步判断', 'Initial recommendation'],
  adjustAdvice: ['手动选档', 'Choose levels manually'], showEvidence: ['查看测量与判断依据', 'Measurements and reasons'],
  saveReport: ['保存诊断报告…', 'Save report…'], probeLevel: ['档位', 'Level'], probeNoise: ['暗部噪声比', 'Noise ratio'],
  probeTexture: ['纹理响应比', 'Texture ratio'], probeTrail: ['运动边缘混入', 'Edge mixing'],
  adviceChanged: ['诊断设置已变更，点“分析这组”更新建议。', 'Analyze this burst again to use the new settings.'],
  frames: ['帧', 'frames'], reference: ['主帧', 'Reference'], high: ['证据较强', 'Strong evidence'],
  moderate: ['证据中等', 'Moderate evidence'], low: ['证据有限', 'Limited evidence'],
  referenceDetail: ['启用静态细调', 'Static detail on'], gainOff: ['HQ 末端锐化已关闭', 'HQ sharpening off'],
  detailOff: ['关闭静态细调', 'Static detail off'],
  recipeOutput: ['推荐导出使用原始位深，曝光调整关闭。', 'Recommended exports use native bit depth and exposure control Off.'],
  noStrength: ['这组没有确定的推荐档位，可手动比较。', 'Choose levels to compare for this burst.'],
  analyzeMotion: ['正在测量相机位移与局部运动…', 'Measuring camera and local motion…'],
  scanFrame: ['正在检查全幅 RAW 的局部运动…', 'Checking the full RAW frame for local motion…'],
  measureHQ: ['正在试算原版 HQ 22 档…', 'Measuring original HQ at level 22…'],
  from: ['起始档', 'From'], to: ['结束档', 'To'], step: ['步长', 'Step'],
  max: ['23 · 平均', '23 · Avg'], maxHint: ['三脚架静态平均，按原始像素位置叠加。', 'Tripod average at the original sensor positions.'],
  strengthHint: ['较高档降噪更强，也更容易出现鬼影。', 'Higher levels reduce more noise and may introduce ghosting.'],
  planned: ['将处理', 'Levels'], algorithm: ['合成算法', 'Merging algorithm'], fast: ['快速', 'Fast'],
  quality: ['高质量', 'Higher quality'], disableHQSharpening: ['关闭 HQ 锐化', 'Disable HQ sharpening'],
  motionHQ: ['运动保护 HQ', 'Motion-safe HQ'], cleanBackground: ['清理短时遮挡', 'Clean background'],
  motionHint: ['保留树叶等运动物体在主帧中的轮廓。需至少 2 张 Bayer RAW。', 'Keep moving edges at their reference-frame positions. Requires 2 or more Bayer frames.'],
  cleanHint: ['去除只出现几帧的飞虫等遮挡。需至少 4 张 Bayer RAW，且多数帧拍到了背景。', 'Remove brief obstructions where most frames show the background. Requires 4 or more Bayer frames.'],
  staticDetail: ['细调静态细节（至少 3 张 Bayer RAW）', 'Refine static detail (3+ Bayer frames)'],
  exposure: ['曝光调整', 'Exposure control'],
  linear: ['线性，完整位深', 'Linear, full range'], linearPlus: ['线性，+1 EV', 'Linear, +1 EV'],
  curve: ['非线性，±0 EV', 'Nonlinear, ±0 EV'], curvePlus: ['非线性，+1 EV', 'Nonlinear, +1 EV'],
  off: ['关闭', 'Off'], tile: ['对齐块大小', 'Tile size'], search: ['搜索距离', 'Search distance'],
  small: ['小', 'Small'], medium: ['中', 'Medium'], large: ['大', 'Large'],
  bitDepth: ['输出位深', 'Output bit depth'], native: ['原始位深', 'Native'], sixteen: ['扩展到 16 位', 'Scale to 16 bit'],
  bitDepthExposure: ['开启曝光调整后可扩展到 16 位。', 'Enable exposure control to scale the output to 16 bit.'],
  gainOn: ['HQ 锐化已开启', 'HQ sharpening on'],
  reading: ['正在读取连拍…', 'Reading burst…'], converting: ['正在转换 RAW 输入…', 'Converting RAW inputs…'],
  finishing: ['正在完成 DNG…', 'Finishing DNGs…'],
  processing: ['正在合成…', 'Processing…'], saved: ['已保存 DNG', 'DNG saved'],
  compareReady: ['对比窗口已打开', 'Comparison opened'],
  algorithmFallback: ['这组照片使用快速合成。', 'This burst used Fast merging.'],
  exposureFallback: ['这组照片关闭了曝光调整。', 'This burst used exposure control Off.'],
  bitDepthFallback: ['这组照片保留了原始位深。', 'This burst kept the native bit depth.'],
  export: ['导出 DNG…', 'Export DNG…'], exporting: ['正在导出…', 'Exporting…'], exported: ['已导出', 'Exported'],
  exportAll: ['导出全部档位…', 'Export all levels…'],
  exportBoth: ['导出两张 DNG…', 'Export both DNGs…'],
  loading: ['正在读取 DNG…', 'Loading DNG…'], loadingDetail: ['正在加载原图细节', 'Loading image detail'],
  sideBySide: ['并排', 'Side by side'], zoom: ['缩放', 'Zoom'], fit: ['适合窗口', 'Fit'],
  view: ['查看方式', 'View'], dimensions: ['两张图的像素尺寸不同。可单独查看 B，或选一对同尺寸的图。', 'The DNGs have different pixel dimensions. View B alone or choose a matching pair.'],
  previous: ['上一张', 'Previous image'], next: ['下一张', 'Next image'],
  canvasHint: ['滚轮或捏合缩放，拖动平移。按左右方向键换图，空格切换 A/B。', 'Scroll or pinch to zoom. Drag to pan. Use arrow keys to browse and Space to switch A/B.']
};

export function t(key) {
  return translations[key]?.[chinese ? 0 : 1] ?? key;
}

export function levelLabel(level) {
  return chinese ? '第 ' + level + ' 档' : 'Level ' + level;
}

export function algorithmLabel(algorithm) {
  const keys = { Fast: 'fast', 'Higher quality': 'quality', 'Motion-safe HQ': 'motionHQ', 'Clean background': 'cleanBackground' };
  return keys[algorithm] ? t(keys[algorithm]) : algorithm;
}

export function sideLabel(side) {
  return chinese ? '图像 ' + side : 'Image ' + side;
}

export function exportLabel(side) {
  return side ? (chinese ? '导出 ' : 'Export ') + side + ' DNG…' : t('export');
}

export function localize() {
  document.documentElement.lang = chinese ? 'zh-CN' : 'en';
  for (const node of document.querySelectorAll('[data-i18n]')) node.textContent = t(node.dataset.i18n);
}
