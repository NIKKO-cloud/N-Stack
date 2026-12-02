export const chinese = navigator.language.toLowerCase().startsWith('zh');

const translations = {
  openDNGs: ['打开 DNG…', 'Open DNGs…'],
  dropTitle: ['拖入一组 RAW 照片', 'Drop a RAW burst'], dropHint: ['可选多张照片，也可拖入一个文件夹。', 'Choose photos or drop a folder.'],
  choose: ['选择…', 'Choose…'], preview: ['预览', 'Preview'], finder: ['在 Finder 中显示', 'Show in Finder'],
  settings: ['处理设置', 'Processing settings'], single: ['单张 DNG', 'Single DNG'],
  compare: ['多档对比', 'Compare levels'], strength: ['降噪强度', 'Noise reduction'],
  from: ['起始档', 'From'], to: ['结束档', 'To'], step: ['步长', 'Step'],
  max: ['最大', 'Max'], maxHint: ['直接平均所有帧。', 'Average the frames directly.'],
  strengthHint: ['较高档降噪更强，也更容易出现鬼影。', 'Higher levels reduce more noise and may introduce ghosting.'],
  planned: ['将处理', 'Levels'], algorithm: ['合成算法', 'Merging algorithm'], fast: ['快速', 'Fast'],
  quality: ['高质量', 'Higher quality'], disableHQSharpening: ['关闭 HQ 锐化', 'Disable HQ sharpening'],
  exposure: ['曝光调整', 'Exposure control'],
  linear: ['线性，完整位深', 'Linear, full range'], linearPlus: ['线性，+1 EV', 'Linear, +1 EV'],
  curve: ['非线性，±0 EV', 'Nonlinear, ±0 EV'], curvePlus: ['非线性，+1 EV', 'Nonlinear, +1 EV'],
  off: ['关闭', 'Off'], tile: ['对齐块大小', 'Tile size'], search: ['搜索距离', 'Search distance'],
  small: ['小', 'Small'], medium: ['中', 'Medium'], large: ['大', 'Large'],
  bitDepth: ['输出位深', 'Output bit depth'], native: ['原始位深', 'Native'], sixteen: ['扩展到 16 位', 'Scale to 16 bit'],
  reading: ['正在读取连拍…', 'Reading burst…'], converting: ['正在转换 RAW 输入…', 'Converting RAW inputs…'],
  finishing: ['正在完成 DNG…', 'Finishing DNGs…'],
  processing: ['正在合成…', 'Processing…'], saved: ['已保存 DNG', 'DNG saved'],
  compareReady: ['对比窗口已打开', 'Comparison opened'],
  algorithmFallback: ['这组照片使用快速合成。', 'This burst used Fast merging.'],
  exposureFallback: ['这组照片关闭了曝光调整。', 'This burst used exposure control Off.'],
  bitDepthFallback: ['这组照片保留了原始位深。', 'This burst kept the native bit depth.'],
  export: ['导出 DNG…', 'Export DNG…'], exporting: ['正在导出…', 'Exporting…'], exported: ['已导出', 'Exported'],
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
