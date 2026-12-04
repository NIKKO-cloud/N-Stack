const { contextBridge, ipcRenderer, webUtils } = require('electron');

const chineseErrors = {
  burstChanged: '照片或曝光信息已变更，请重新选择或分析这组 RAW。',
  invalidStaticDetail: '静态细调需要至少 3 张不同的 Bayer RAW，且色彩布局相同、黑白电平有效。',
  invalidClean: '清理短时遮挡需要至少 4 张不同的 Bayer RAW，且色彩布局相同、黑白电平有效。',
  invalidMotion: '运动保护需要至少 2 张不同的 Bayer RAW，且色彩布局相同、黑白电平有效。',
  invalidAlgorithmPair: '算法对比需要使用 Bayer 色彩布局相同的 RAW。',
  tooFewFrames: '请选择同一次连拍的至少两张 RAW。',
  mixedFormats: '同一组连拍的文件格式须一致。',
  mixedDimensions: '同一组连拍的像素尺寸须一致。',
  mixedSensorLayout: '同一组连拍的 RAW 须使用相同的传感器色彩排列。',
  missingConverter: '处理这类相机 RAW 需要先安装 Adobe DNG Converter。'
};

async function invoke(name, payload) {
  const reply = await ipcRenderer.invoke('burst:' + name, payload);
  if (!reply.ok) throw new Error((navigator.language.startsWith('zh') && chineseErrors[reply.code]) || reply.error);
  return reply.value;
}

function subscribe(channel, receive) {
  const listener = (_event, value) => receive(value);
  ipcRenderer.on('burst:' + channel, listener);
  return () => ipcRenderer.removeListener('burst:' + channel, listener);
}

contextBridge.exposeInMainWorld('burstPhoto', {
  chooseInputs: () => invoke('choose-inputs'),
  dropInputFiles: files => invoke('drop-inputs', Array.from(files, file => webUtils.getPathForFile(file)).filter(Boolean)),
  runBurst: request => invoke('run-burst', request),
  saveReport: (id, adviceId) => invoke('save-report', { id, adviceId }),
  openDropped: files => invoke('open-dropped', Array.from(files, file => webUtils.getPathForFile(file)).filter(Boolean)),
  openDNGs: () => invoke('open-dngs'),
  openSingle: () => invoke('open-single'),
  revealSingle: () => invoke('reveal-single'),
  comparison: () => invoke('comparison'),
  frame: (index, reference, viewport) => invoke('frame', { index, reference, viewport }),
  export: index => invoke('export', index),
  revealExport: () => invoke('reveal-export'),
  onProgress: callback => subscribe('progress', callback),
  onAdviceInvalidated: callback => subscribe('advice-invalidated', callback),
  onNotice: callback => subscribe('notice', callback)
});
