/**
 * What the desktop app does with a window.open() from the page.
 * ==========================================================================
 *
 * The app prints kitchen tickets, reports, labels and purchase registers by
 * opening a blank window and writing the printable page into it
 * (window.open('') then document.write). Electron used to deny every window
 * that was not http(s), so each of those prints silently did nothing on the
 * desktop.
 *
 *   ''  / about:blank  -> allowed, as a locked-down print window
 *   http(s)            -> opened in the system browser, never in the app
 *   anything else      -> denied (file:, javascript:, data:, custom schemes)
 *
 * Kept free of `electron` so it can be tested on its own.
 */

/** 'print' | 'external' | 'deny' for the URL the page asked to open. */
function windowOpenAction(url) {
  const u = String(url == null ? '' : url).trim();
  if (u === '' || u === 'about:blank') return 'print';
  if (/^https?:\/\//i.test(u)) return 'external';
  return 'deny';
}

/**
 * BrowserWindow options for the print window. A child window inherits the
 * parent's webPreferences, preload included, so each one that matters is set
 * here: no preload (no window.electron bridge), no Node, sandboxed, isolated.
 * JavaScript stays on: the printable page calls window.print() on load and
 * closes itself afterwards.
 */
function printWindowOptions(parent) {
  return {
    width: 420,
    height: 640,
    title: 'Print',
    autoHideMenuBar: true,
    ...(parent ? { parent } : {}),
    webPreferences: {
      preload: undefined,
      nodeIntegration: false,
      nodeIntegrationInSubFrames: false,
      contextIsolation: true,
      sandbox: true,
      webviewTag: false,
      javascript: true,
      spellcheck: false,
    },
  };
}

module.exports = { windowOpenAction, printWindowOptions };
