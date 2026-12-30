import { installMiniDom } from '../../../../test/miniDom';
import React from 'react';
import { describe, it, expect, afterEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import ItemPane from './ItemPane';
import { ProductAvatar } from '../../../inventory/components/parts';

// The small square on the POS item list: photo, else category picture, else letters. Made-up data.
globalThis.React = React;
globalThis.IS_REACT_ACT_ENVIRONMENT = true;

const item = (over) => ({ id: over.name, name: 'Matta rice', category: 'Grocery', sellingPrice: 10, stock: 5, taxRate: 5, ...over });
const photo = { image: 'https://example.test/a.jpg' };
const pane = (items) => renderToStaticMarkup(
  <ItemPane searchRef={{ current: null }} searchTerm="" categories={[]} categoryFilter="ALL" items={items} totalItems={items.length}
    stockOf={(p) => p.stock} lowOf={() => false} cartQtyOf={() => 0} flagsOf={() => ({})} qtyText={(p, n) => String(n)}
    topSellers={items} showTopSellers onAdd={() => {}} cursor={-1} showGst />,
);
const classesOf = (html, testid) => html.match(new RegExp(`data-testid="${testid}" class="([^"]*)"`))[1].split(' ');

describe('the square on an item', () => {
  it('shows a category picture, in the row and the top seller', () => {
    expect(pane([item({})]).match(/data-picture="rice"/g)).toHaveLength(2);
  });

  it('shows two letters when no word is known', () => {
    const html = pane([item({ name: 'Coir mat' })]);
    expect(html).not.toContain('data-picture');
    expect(html).toContain('>CM</span>');
  });

  // No layout engine here: these pin the rule that lets the square give way.
  it.each(['pos-row-fit', 'pos-top-fit'])('%s wraps the square out of a fixed height when the name needs the room', (testid) => {
    const html = pane([item({})]);
    expect(classesOf(html, testid)).toEqual(expect.arrayContaining(['flex', 'flex-wrap', 'flex-row-reverse', 'content-start', 'overflow-hidden']));
    expect(classesOf(html, testid).some((c) => /^h-/.test(c))).toBe(true);
    // The name comes first in the markup, so it is the square that wraps.
    const block = html.slice(html.indexOf(`data-testid="${testid}"`));
    expect(block.indexOf('Matta rice')).toBeLessThan(block.indexOf('data-picture'));
  });

  it('says nothing to a screen reader', () => {
    const html = renderToStaticMarkup(<ProductAvatar product={item(photo)} pictures />);
    expect(html).toMatch(/^(<link[^>]*>)?<span aria-hidden="true"/);
    expect(html.match(/ alt="([^"]*)"/g)).toEqual([' alt=""']);
    expect(html).not.toMatch(/title=|aria-label=/);
  });

  it('loads a photo lazily over the fallback', () => {
    const html = renderToStaticMarkup(<ProductAvatar product={item(photo)} pictures />);
    expect(html).toContain('data-picture="rice"');
    expect(html).toMatch(/<img[^>]*loading="lazy"[^>]*class="absolute inset-0/);
  });

  it('leaves Inventory, which does not ask for pictures, as it was', () => {
    const letters = renderToStaticMarkup(<ProductAvatar product={item({})} />);
    expect(letters).not.toContain('data-picture');
    expect(letters).toContain('>MR</span>');
    const withPhoto = renderToStaticMarkup(<ProductAvatar product={item(photo)} />);
    expect(withPhoto).toContain('<img');
    expect(withPhoto).not.toContain('<span');
  });
});

describe('a photo that does not load', () => {
  let dom;
  afterEach(() => dom?.cleanup());

  const find = (node, name) => (node.nodeName === name ? node
    : node.childNodes.map((c) => find(c, name)).find(Boolean));
  const reactProps = (node) => node[Object.keys(node).find((k) => k.startsWith('__reactProps'))];

  it('is taken away, leaving the category picture', async () => {
    dom = installMiniDom();
    const root = createRoot(dom.container);
    await act(async () => root.render(<ProductAvatar product={item(photo)} pictures />));
    const img = find(dom.container, 'IMG');
    expect(img).toBeTruthy();
    await act(async () => reactProps(img).onError());
    expect(find(dom.container, 'IMG')).toBeFalsy();
    expect(find(dom.container, 'SPAN').getAttribute('data-picture')).toBe('rice');
    await act(async () => root.unmount());
  });
});
