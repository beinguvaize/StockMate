import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/** The till camera: one item shown is one item added, and the camera is opened once. */
globalThis.React = React;

let dom; let root; let act; let ScanSheet; let inView; let frames; let opened; let stopped; let codes; let t;
const render = (props = {}) => act(async () => root.render(
  <ScanSheet open onClose={() => {}} onCode={(c) => codes.push(c)} {...props} />, // a new function each time, as the sale screen gives
));
const looks = async (n) => { for (let i = 0; i < n; i++) { t += 60; await act(async () => { const f = frames.splice(0); f.forEach((cb) => cb()); }); } };

beforeEach(async () => {
  dom = installMiniDom();
  inView = []; frames = []; opened = 0; stopped = 0; codes = []; t = 1_000_000;
  vi.spyOn(Date, 'now').mockImplementation(() => t);
  const Detector = class { async detect() { return inView.map((rawValue) => ({ rawValue })); } };
  Detector.getSupportedFormats = async () => ['ean_13'];
  vi.stubGlobal('BarcodeDetector', Detector); window.BarcodeDetector = Detector;
  const nav = { userAgent: 'node', platform: 'node', mediaDevices: { getUserMedia: async () => { opened += 1; return { getTracks: () => [{ stop: () => { stopped += 1; } }] }; } } };
  vi.stubGlobal('navigator', nav); window.navigator = nav;
  vi.stubGlobal('requestAnimationFrame', (cb) => frames.push(cb)); vi.stubGlobal('cancelAnimationFrame', () => { frames = []; });
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ default: ScanSheet } = await import('./ScanSheet'));
  root = createRoot(dom.container);
  const make = document.createElement.bind(document);
  document.createElement = (tag, ...a) => { const el = make(tag, ...a); if (tag === 'video') el.play = async () => {}; return el; };
  await render();
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

describe('the till camera', () => {
  it('a code held in front of it for 60 looks is added once', async () => {
    inView = ['8901'];
    await looks(60);
    expect(codes).toEqual(['8901']);
  });

  it('stays open while the sale screen draws again, and still adds the held code once', async () => {
    inView = ['8901'];
    for (let i = 0; i < 20; i++) { await looks(3); await render(); }
    expect([opened, stopped]).toEqual([1, 0]);
    expect(codes).toEqual(['8901']);
  });

  it('taken away and shown again: one more', async () => {
    inView = ['8901']; await looks(10);
    inView = []; await looks(20);
    inView = ['8901']; await looks(10);
    expect(codes).toEqual(['8901', '8901']);
  });

  it('a code goes to the newest onCode', async () => {
    const late = [];
    await render({ onCode: (c) => late.push(c) });
    inView = ['8901']; await looks(5);
    expect([codes, late]).toEqual([[], ['8901']]);
  });

  it('closing lets the camera go', async () => {
    await render({ open: false });
    expect(stopped).toBe(1);
  });
});
