/**
 * StockMate — Electron main process.
 * Desktop wrapper around the Vite/React app.
 *  - dev:  loads the Vite dev server (http://localhost:5173)
 *  - prod: loads the built dist/index.html (file://)
 */
const { app, BrowserWindow, shell, Menu, ipcMain, net } = require('electron');
const path = require('path');
const { autoUpdater } = require('electron-updater');
const { windowOpenAction, printWindowOptions } = require('./windowOpen.cjs');
const { readRepo, forRepo } = require('./macUpdate.cjs');

const isDev = !app.isPackaged && !process.env.ELECTRON_PREVIEW;

let mainWindow = null;

autoUpdater.autoDownload = true;
autoUpdater.autoInstallOnAppQuit = true;

/* ── Update status → renderer ──────────────────────────────────────────── */
function sendStatus(payload) {
  if (mainWindow && !mainWindow.isDestroyed()) {
    mainWindow.webContents.send('update:status', payload);
  }
}

autoUpdater.on('checking-for-update', () => sendStatus({ state: 'checking' }));
autoUpdater.on('update-available',     (i) => sendStatus({ state: 'available', version: i.version }));
autoUpdater.on('update-not-available', () => sendStatus({ state: 'none' }));
autoUpdater.on('download-progress',    (p) => sendStatus({ state: 'downloading', percent: Math.round(p.percent) }));
autoUpdater.on('update-downloaded',    (i) => sendStatus({ state: 'downloaded', version: i.version }));
autoUpdater.on('error',                (e) => sendStatus({ state: 'error', message: String(e && e.message || e) }));

/* ── Mac: unsigned, so no self-install (see macUpdate.cjs) ─────────────── */
// electron-updater cannot install an unsigned Mac app (and the release has no
// .zip for it), so on a Mac it only ever ended in "Update check failed". The
// Mac reads the latest published release and offers the .dmg for its chip.
// Windows keeps electron-updater, unchanged.
const isMac = process.platform === 'darwin';
const { checkMacRelease, isAllowedDownload } = forRepo(isMac && !isDev ? readRepo(process.resourcesPath) : null);
let macDownloadUrl = null;
let lastStatus = null;   // so a notice found before the page listened is not lost

async function checkMac(manual) {
  if (manual) sendStatus({ state: 'checking' });
  const fetchImpl = (net && typeof net.fetch === 'function') ? net.fetch.bind(net) : globalThis.fetch;
  const r = await checkMacRelease({ fetchImpl, currentVersion: app.getVersion(), arch: process.arch });
  if (r && r.state === 'mac-available') {
    macDownloadUrl = r.url;
    lastStatus = { state: 'mac-available', version: r.version, file: r.file };
    sendStatus(lastStatus);
    return;
  }
  // Offline, GitHub unreachable or already current: quiet on open. Only a
  // check the shop asked for says what happened.
  if (!manual) return;
  sendStatus(r && r.state === 'none'
    ? { state: 'none' }
    : { state: 'error', message: 'Could not reach the update server. Check the internet and try again.' });
}

function checkForUpdates(manual = false) {
  if (isDev) { sendStatus({ state: 'dev' }); return; }
  if (isMac) { checkMac(manual); return; }
  autoUpdater.checkForUpdates().catch((err) => {
    sendStatus({ state: 'error', message: String(err && err.message || err) });
  });
}

function createWindow() {
  mainWindow = new BrowserWindow({
    width: 1440,
    height: 900,
    minWidth: 1024,
    minHeight: 680,
    backgroundColor: '#f4f4f0',
    show: false,
    title: 'StockMate',
    icon: path.join(__dirname, '..', 'build', 'icon.png'),
    webPreferences: {
      preload: path.join(__dirname, 'preload.cjs'),
      contextIsolation: true,
      nodeIntegration: false,
      spellcheck: false,
    },
  });

  mainWindow.once('ready-to-show', () => mainWindow.show());

  if (isDev) {
    mainWindow.loadURL('http://localhost:5173');
    mainWindow.webContents.openDevTools({ mode: 'detach' });
  } else {
    mainWindow.loadFile(path.join(__dirname, '..', 'dist', 'index.html'));
  }

  // window.open from the page (see windowOpen.cjs):
  //  - '' / about:blank: the app's own print window (KOT, reports, labels,
  //    purchase registers write their printable page into it). Allowed,
  //    locked down: no preload, no Node, sandboxed, cannot navigate or open
  //    further windows.
  //  - http(s): the default browser.
  //  - anything else: denied.
  mainWindow.webContents.setWindowOpenHandler(({ url }) => {
    const action = windowOpenAction(url);
    if (action === 'print') {
      return { action: 'allow', overrideBrowserWindowOptions: printWindowOptions(mainWindow) };
    }
    if (action === 'external') shell.openExternal(url);
    return { action: 'deny' };
  });
  mainWindow.webContents.on('did-create-window', (child) => {
    child.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
    child.webContents.on('will-navigate', (e) => e.preventDefault());
    child.webContents.on('will-redirect', (e) => e.preventDefault());
  });

  // Block in-app navigation away from the bundled app.
  mainWindow.webContents.on('will-navigate', (e, url) => {
    const devOrigin = 'http://localhost:5173';
    if (isDev && url.startsWith(devOrigin)) return;
    if (!isDev && url.startsWith('file://')) return;
    e.preventDefault();
    if (url.startsWith('http')) shell.openExternal(url);
  });

  mainWindow.on('closed', () => { mainWindow = null; });

  // Sync kiosk bar in renderer when OS-level full-screen state changes
  // (e.g. user presses Esc on macOS to exit full-screen).
  mainWindow.on('enter-full-screen', () => sendKioskChange(true));
  mainWindow.on('leave-full-screen',  () => sendKioskChange(false));
}

app.whenReady().then(() => {
  Menu.setApplicationMenu(
    Menu.buildFromTemplate([
      ...(process.platform === 'darwin' ? [{ role: 'appMenu' }] : []),
      { role: 'fileMenu' },
      { role: 'editMenu' },
      { role: 'viewMenu' },
      { role: 'windowMenu' },
      {
        label: 'Troubleshoot',
        submenu: [
          { label: 'Sync Now',              click: () => sendTroubleshoot('sync-now') },
          { label: 'Sync Diagnostics…',     click: () => sendTroubleshoot('diagnostics') },
          { type: 'separator' },
          { label: 'Clear Local Data & Re-download…', click: () => sendTroubleshoot('reset-cache') },
          { type: 'separator' },
          { label: 'Reload App', accelerator: 'CmdOrCtrl+Shift+R', click: () => mainWindow?.webContents.reloadIgnoringCache() },
          { label: 'Open Developer Console', click: () => mainWindow?.webContents.openDevTools({ mode: 'detach' }) },
        ],
      },
      {
        label: 'Help',
        submenu: [
          { label: 'Check for Updates…', click: () => checkForUpdates(true) },
        ],
      },
    ])
  );

  createWindow();

  // Check GitHub Releases for updates on launch (packaged builds only).
  if (!isDev) checkForUpdates();

  app.on('activate', () => {
    if (BrowserWindow.getAllWindows().length === 0) createWindow();
  });
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit();
});

/* ── IPC: renderer-triggered update actions ────────────────────────────── */
ipcMain.handle('update:check', () => { checkForUpdates(true); return true; });
ipcMain.handle('update:install', () => { if (!isMac) autoUpdater.quitAndInstall(); });
// Mac: the notice found on open, for a page that started listening after it.
ipcMain.handle('update:last', () => lastStatus);
// Mac: open the installer (or the release page) in the browser. Only the URL
// the check found, and only a GitHub release URL of this repo.
ipcMain.handle('update:download', () => {
  if (isMac && macDownloadUrl && isAllowedDownload(macDownloadUrl)) {
    shell.openExternal(macDownloadUrl);
    return true;
  }
  return false;
});

/* ── Troubleshoot menu → renderer ──────────────────────────────────────── */
function sendTroubleshoot(action) {
  if (mainWindow && !mainWindow.isDestroyed()) {
    mainWindow.webContents.send('troubleshoot:action', { action });
  }
}

/* ── IPC: kiosk / full-screen window control ───────────────────────────── */
function sendKioskChange(inKiosk) {
  if (mainWindow && !mainWindow.isDestroyed()) {
    mainWindow.webContents.send('window:kioskChange', { inKiosk });
  }
}

ipcMain.handle('window:setKiosk', (_e, enabled) => {
  if (!mainWindow || mainWindow.isDestroyed()) return;
  mainWindow.setFullScreen(!!enabled);
});
