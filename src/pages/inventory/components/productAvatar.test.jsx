import React from 'react';
import { describe, it, expect, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';
import { ProductAvatar } from './parts';

/** A product photo that cannot load (offline, deleted file) shows the initials, not a broken picture. */

globalThis.React = React;
let dom; let root; let act;

beforeEach(async () => {
  dom = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

const show = (product) => act(async () => root.render(<ProductAvatar product={product} />));
const img = () => dom.container.childNodes.find((n) => n.nodeName === 'IMG');
// miniDom fires no events, so call the handler React holds for the node.
const fail = (node) => act(async () => node[Object.keys(node).find((k) => k.startsWith('__reactProps'))].onError?.());

describe('a product photo that does not load', () => {
  it('gives way to the initials', async () => {
    await show({ name: 'Paper Cup', image: '/gone.png' });
    expect(img()).toBeTruthy();
    await fail(img());
    expect(img()).toBeUndefined();
    expect(dom.container.textContent).toBe('PC');
  });

  it('does not stick to the next photo in the same place', async () => {
    await show({ name: 'Paper Cup', image: '/gone.png' });
    await fail(img());
    await show({ name: 'Paper Plate', image: '/there.png' });
    expect(img()).toBeTruthy();
  });
});
