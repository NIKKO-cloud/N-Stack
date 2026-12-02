const { app, BrowserWindow, dialog, ipcMain, Menu, protocol, shell } = require('electron');
const { existsSync } = require('node:fs');
const { readFile } = require('node:fs/promises');
const path = require('node:path');
const { NativeEngine } = require('./engine.cjs');
const { productName } = require('./package.json');

const origin = 'burst-photo://workspace';
const hidden = process.env.BURST_PHOTO_HIDDEN === '1';
const staticFiles = new Set(['index.html', 'compare.html', 'style.css', 'main.js', 'compare.js', 'viewport.js',
  'labels.js', 'model.js', 'icon.png', 'drop.svg']);
const contentTypes = { '.html': 'text/html', '.css': 'text/css', '.js': 'text/javascript',
  '.png': 'image/png', '.svg': 'image/svg+xml' };
const bundled = path.resolve(__dirname, '..') === process.resourcesPath;
const rendererDirectory = path.join(__dirname, 'renderer');
const assetDirectory = bundled ? rendererDirectory : path.join(__dirname, '..', 'burstphoto', 'Assets.xcassets');
const sources = {
  'icon.png': bundled ? 'icon.png' : 'AppIcon.appiconset/icon_128x128.png',
  'drop.svg': bundled ? 'drop.svg' : 'drop_icon.imageset/drop_icon.svg'
};
const enginePath = path.join(bundled
  ? path.join(process.resourcesPath, 'native')
  : path.join(__dirname, '.build', 'native-' + (process.arch === 'x64' ? 'x86_64' : process.arch), 'worker'), 'BurstWorker');

app.enableSandbox();
app.setName(productName);
// Local storage holds the saved processing options for existing installations.
const previousProfile = path.join(app.getPath('appData'), 'Burst Photo Compare');
if (!app.commandLine.hasSwitch('user-data-dir') && existsSync(previousProfile)) {
  app.setPath('userData', previousProfile);
}
protocol.registerSchemesAsPrivileged([{ scheme: 'burst-photo', privileges: { standard: true, secure: true, supportFetchAPI: true } }]);

let mainWindow;
let engine;
let processing = false;
let quitting = false;
let quitReady = false;
let lastSinglePath;
let finderTimer;
const finderFiles = [];
const windows = new Map();
const exportsInProgress = new Set();
const zh = (app.getPreferredSystemLanguages()[0] || '').startsWith('zh');
const text = (chinese, english) => zh ? chinese : english;

function getEngine() {
  if (!engine || engine.ended) {
    if (!existsSync(enginePath)) throw new Error(text('找不到 RAW 处理引擎。', 'The RAW engine is missing.'));
    engine = new NativeEngine(enginePath);
  }
  return engine;
}

function managedWindow(page, parent, state, dimensions) {
  const win = new BrowserWindow({
    ...dimensions,
    show: false,
    title: parent ? text('DNG 对比', 'Compare DNGs') : productName,
    backgroundColor: '#181a1d',
    autoHideMenuBar: true,
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'),
      contextIsolation: true,
      sandbox: true,
      nodeIntegration: false,
      backgroundThrottling: !hidden,
      spellcheck: false
    }
  });
  windows.set(win.webContents.id, state);
  const webID = win.webContents.id;
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.webContents.on('will-navigate', event => event.preventDefault());
  win.webContents.session.setPermissionRequestHandler((_contents, _request, callback) => callback(false));
  win.once('closed', () => {
    windows.delete(webID);
    if (state.session && !state.engine.ended) {
      state.engine.run('release', { session: state.session }).catch(() => {});
    }
  });
  win.once('ready-to-show', () => { if (!hidden && !win.isDestroyed()) win.show(); });
  win.loadURL(origin + '/' + page).catch(error => {
    console.error(error);
    if (!win.isDestroyed()) win.destroy();
  });
  return win;
}

function openMain() {
  if (mainWindow && !mainWindow.isDestroyed()) return mainWindow;
  mainWindow = managedWindow('index.html', false, { kind: 'main' }, {
    width: 568, height: 570, minWidth: 500, minHeight: 490
  });
  return mainWindow;
}

function openComparison(result, sourceEngine) {
  if (quitting) {
    sourceEngine.run('release', { session: result.session }).catch(() => {});
    return;
  }
  managedWindow('compare.html', true, { kind: 'compare', engine: sourceEngine, framesPending: 0, ...result }, {
    width: 1020, height: 690, minWidth: 630, minHeight: 420
  });
}

async function previewPaths(paths) {
  if (paths.length === 0) return;
  const sourceEngine = getEngine();
  openComparison(await sourceEngine.run('open', { paths }), sourceEngine);
}

function parentWindow(event) {
  return BrowserWindow.fromWebContents(event.sender);
}

function notifyMain(channel, value) {
  if (mainWindow && !mainWindow.isDestroyed()) mainWindow.webContents.send(channel, value);
}

function reportError(error) {
  notifyMain('burst:notice', { error: error.message });
}

async function chooseDNGs(parent) {
  const result = await dialog.showOpenDialog(parent, {
    title: text('打开 DNG', 'Open DNGs'),
    properties: ['openFile', 'multiSelections', 'dontAddToRecent'],
    filters: [{ name: 'DNG', extensions: ['dng'] }]
  });
  if (!result.canceled) await previewPaths(result.filePaths);
}

function showMain() {
  const win = openMain();
  if (!hidden) {
    if (win.isMinimized()) win.restore();
    win.show();
  }
}

function receive(name, kinds, fn) {
  ipcMain.handle('burst:' + name, async (event, data) => {
    const frame = event.senderFrame;
    const state = windows.get(event.sender.id);
    if (!state || !frame || frame.parent || !frame.url.startsWith(origin + '/') || !kinds.includes(state.kind)) {
      return { ok: false, error: 'The requested operation is unavailable.' };
    }
    try {
      return { ok: true, value: await fn(event, state, data) };
    } catch (error) {
      return { ok: false, error: error.message };
    }
  });
}

function pathsFrom(value) {
  if (!Array.isArray(value) || value.length > 4096 ||
      value.some(file => typeof file !== 'string' || !path.isAbsolute(file) || file.includes('\0'))) {
    throw new Error(text('请选择本地照片。', 'Choose local photo files.'));
  }
  return [...new Set(value)];
}

async function processBurst(paths, settings) {
  if (processing || quitting) throw new Error(text('正在处理另一组照片。', 'Another burst is processing.'));
  processing = true;
  try {
    const sourceEngine = getEngine();
    const result = await sourceEngine.run('process', { paths, settings }, value => notifyMain('burst:progress', value));
    if (result.savedPath) {
      lastSinglePath = result.savedPath;
      await sourceEngine.run('release', { session: result.session }).catch(() => {});
      return { name: path.basename(lastSinglePath), warnings: result.warnings };
    }
    openComparison(result, sourceEngine);
    return { compared: result.files.length, warnings: result.warnings };
  } finally {
    processing = false;
  }
}

receive('choose-inputs', ['main'], async (event, _state, settings) => {
  const result = await dialog.showOpenDialog(parentWindow(event), {
    title: text('选择连拍照片', 'Choose burst photos'),
    properties: ['openFile', 'openDirectory', 'multiSelections', 'dontAddToRecent']
  });
  if (result.canceled) return null;
  return processBurst(pathsFrom(result.filePaths), settings);
});
receive('drop-inputs', ['main'], (_event, _state, { files, settings }) => processBurst(pathsFrom(files), settings));
receive('open-dngs', ['main', 'compare'], event => chooseDNGs(parentWindow(event)));
receive('open-dropped', ['compare'], (_event, _state, files) => previewPaths(pathsFrom(files)));
receive('open-single', ['main'], () => lastSinglePath && previewPaths([lastSinglePath]));
receive('reveal-single', ['main'], () => { if (lastSinglePath) shell.showItemInFolder(lastSinglePath); });
receive('comparison', ['compare'], (_event, state) => ({
  files: state.files, candidates: state.candidates, issue: state.issue
}));

receive('frame', ['compare'], async (_event, state, { index, reference, viewport }) => {
  if (state.framesPending >= 2) throw new Error('Preview is busy.');
  state.framesPending++;
  try {
    return await state.engine.run('preview', { session: state.session, index, reference, viewport });
  } finally {
    state.framesPending--;
  }
});

receive('export', ['compare'], async (event, state, index) => {
  const photo = state.files[index];
  if (quitting || state.exporting || !photo || !Number.isInteger(index)) return null;
  state.exporting = true;
  try {
    const result = await dialog.showSaveDialog(parentWindow(event), {
      title: text('导出 DNG', 'Export DNG'),
      buttonLabel: text('导出', 'Export'),
      defaultPath: path.join(app.getPath('pictures'), photo.name),
      filters: [{ name: 'DNG', extensions: ['dng'] }]
    });
    if (result.canceled || !result.filePath || quitting) return null;
    const destination = /\.dng$/i.test(result.filePath) ? result.filePath : result.filePath + '.dng';
    const write = state.engine.run('export', { session: state.session, index, destination });
    exportsInProgress.add(write);
    try {
      const saved = await write;
      state.lastExport = saved.path;
      return { name: path.basename(saved.path) };
    } finally {
      exportsInProgress.delete(write);
    }
  } finally {
    state.exporting = false;
  }
});
receive('reveal-export', ['compare'], (_event, state) => {
  if (state.lastExport) shell.showItemInFolder(state.lastExport);
});

app.on('open-file', (event, filename) => {
  event.preventDefault();
  if (!/\.dng$/i.test(filename)) return;
  finderFiles.push(filename);
  if (app.isReady()) scheduleFinderOpen();
});
function scheduleFinderOpen() {
  clearTimeout(finderTimer);
  finderTimer = setTimeout(() => previewPaths(finderFiles.splice(0)).catch(reportError), 60);
}

app.whenReady().then(() => {
  protocol.handle('burst-photo', async request => {
    const url = new URL(request.url);
    const name = url.pathname.slice(1);
    if (url.hostname !== 'workspace' || request.method !== 'GET' || !staticFiles.has(name)) {
      return new Response('', { status: 404 });
    }
    const file = sources[name] ? path.join(assetDirectory, sources[name]) : path.join(rendererDirectory, name);
    try {
      return new Response(await readFile(file), { headers: { 'Content-Type': contentTypes[path.extname(file)] } });
    } catch {
      return new Response('', { status: 404 });
    }
  });
  if (hidden) app.dock?.hide();
  Menu.setApplicationMenu(Menu.buildFromTemplate([
    { role: 'appMenu' },
    { label: text('文件', 'File'), submenu: [
      { label: text('主窗口', 'Main Window'), accelerator: 'CmdOrCtrl+N', click: showMain },
      { label: text('打开 DNG…', 'Open DNGs…'), accelerator: 'CmdOrCtrl+O',
        click: () => chooseDNGs(BrowserWindow.getFocusedWindow() || openMain()).catch(reportError) },
      { role: 'close' }
    ] },
    { role: 'editMenu' },
    { role: 'windowMenu' }
  ]));
  openMain();
  try {
    getEngine().run('hello').catch(reportError);
  } catch (error) {
    reportError(error);
  }
  if (finderFiles.length) scheduleFinderOpen();
});
app.on('activate', showMain);
app.on('window-all-closed', () => app.quit());
app.on('before-quit', event => {
  if (quitReady || !engine) return;
  event.preventDefault();
  if (quitting) return;
  quitting = true;
  Promise.allSettled([...exportsInProgress]).then(() => engine.close()).finally(() => {
    quitReady = true;
    app.quit();
  });
});
