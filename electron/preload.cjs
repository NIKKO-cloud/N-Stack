const { contextBridge, ipcRenderer, webUtils } = require('electron');

async function invoke(name, payload) {
  const reply = await ipcRenderer.invoke('burst:' + name, payload);
  if (!reply.ok) throw new Error(reply.error);
  return reply.value;
}

function subscribe(channel, receive) {
  const listener = (_event, value) => receive(value);
  ipcRenderer.on('burst:' + channel, listener);
  return () => ipcRenderer.removeListener('burst:' + channel, listener);
}

contextBridge.exposeInMainWorld('burstPhoto', {
  chooseInputs: settings => invoke('choose-inputs', settings),
  dropInputFiles: (files, settings) => invoke('drop-inputs', {
    files: Array.from(files, file => webUtils.getPathForFile(file)).filter(Boolean), settings
  }),
  openDropped: files => invoke('open-dropped', Array.from(files, file => webUtils.getPathForFile(file)).filter(Boolean)),
  openDNGs: () => invoke('open-dngs'),
  openSingle: () => invoke('open-single'),
  revealSingle: () => invoke('reveal-single'),
  comparison: () => invoke('comparison'),
  frame: (index, reference, viewport) => invoke('frame', { index, reference, viewport }),
  export: index => invoke('export', index),
  revealExport: () => invoke('reveal-export'),
  onProgress: callback => subscribe('progress', callback),
  onNotice: callback => subscribe('notice', callback)
});
