import { describe, it, expect } from 'vitest';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const { windowOpenAction, printWindowOptions } = require('../../electron/windowOpen.cjs');

describe('desktop window.open policy', () => {
  it("allows the app's own blank print window", () => {
    expect(windowOpenAction('')).toBe('print');
    expect(windowOpenAction('about:blank')).toBe('print');
    expect(windowOpenAction(undefined)).toBe('print');
  });

  it('sends http(s) to the system browser', () => {
    expect(windowOpenAction('https://wa.me/91999')).toBe('external');
    expect(windowOpenAction('http://example.com')).toBe('external');
  });

  it('denies every other scheme', () => {
    for (const u of ['file:///etc/passwd', 'javascript:alert(1)', 'data:text/html,hi', 'about:srcdoc', 'blob:file:///x', 'mailto:a@b.c', 'stockmate://x']) {
      expect(windowOpenAction(u)).toBe('deny');
    }
  });

  it('locks the print window down (no preload bridge, no Node, sandboxed)', () => {
    const parent = { id: 1 };
    const o = printWindowOptions(parent);
    expect(o.parent).toBe(parent);
    expect('preload' in o.webPreferences).toBe(true);
    expect(o.webPreferences.preload).toBeUndefined();
    expect(o.webPreferences).toMatchObject({
      nodeIntegration: false, nodeIntegrationInSubFrames: false,
      contextIsolation: true, sandbox: true, webviewTag: false, javascript: true,
    });
  });
});
