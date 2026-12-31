import { installMiniDom } from '../../../../test/miniDom';
import React from 'react';
import { describe, it, expect, afterEach, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { act } from 'react';
import { createRoot } from 'react-dom/client';
import ItemPane, { PICTURE_ROWS } from './ItemPane';
import { itemSquare } from './itemSquare';
import { categoryPicture } from '../../../../lib/categoryPicture';

// The small square on the POS item list: photo, else category picture, else letters. Made-up data.
globalThis.React = React;
globalThis.IS_REACT_ACT_ENVIRONMENT = true;

vi.mock('../../../../lib/categoryPicture', async (load) => {
  const real = await load();
  return { ...real, categoryPicture: vi.fn(real.categoryPicture) };
});

const item = (over) => ({ id: over.name, name: 'Matta rice', category: 'Grocery', sellingPrice: 10, stock: 5, taxRate: 5, ...over });
const photo = { image: 'https://example.test/a.jpg' };
const pane = (items, over = {}) => renderToStaticMarkup(
  <ItemPane searchRef={{ current: null }} searchTerm="" categories={[]} categoryFilter="ALL" items={items} totalItems={items.length}
    stockOf={(p) => p.stock} lowOf={() => false} cartQtyOf={() => 0} flagsOf={() => ({})} qtyText={(p, n) => String(n)}
    topSellers={items} showTopSellers onAdd={() => {}} cursor={-1} showGst {...over} />,
);
const classesOf = (html, testid) => html.match(new RegExp(`data-testid="${testid}" class="([^"]*)"`))[1].split(' ');
const square = (over, size = 'row') => renderToStaticMarkup(itemSquare(item(over), size));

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
  it.each(['pos-row-fit', 'pos-top-fit'])('%s wraps the square away when the name needs the room', (testid) => {
    const html = pane([item({})]);
    expect(classesOf(html, testid)).toEqual(expect.arrayContaining(['flex', 'flex-wrap', 'flex-row-reverse', 'content-start', 'overflow-hidden']));
    // The name comes first in the markup, so it is the square that wraps.
    const block = html.slice(html.indexOf(`data-testid="${testid}"`));
    expect(block.indexOf('Matta rice')).toBeLessThan(block.indexOf('data-picture'));
  });

  it('gives a wrapped square no height, so the row is as tall as without it', () => {
    expect(square({})).toMatch(/class="h-7 w-7 -mb-7 /);
  });

  // Count, name, code and badges are flex items of one box, as they were before
  // there were pictures: a screen reader puts a space between them, the code keeps
  // the cell's own font and may break at a hyphen, and the count keeps its line height.
  it('leaves the name box as it was: count, name, code and badges side by side', () => {
    const html = pane([item({ name: 'Matta rice', sku: 'SKU-1001' })], {
      showTopSellers: false, cartQtyOf: () => 3, flagsOf: () => ({ isLoss: true }),
    });
    const row = html.slice(html.indexOf('data-testid="pos-row-fit"'));
    expect(row).toMatch(/^[^>]*><div class="flex items-center gap-2 min-w-0 min-h-7 flex-\[1_1_auto\]"><span class="shrink-0 [^"]*">3<\/span><b class="font-tight text-\[13\.5px\] font-semibold truncate text-ink">Matta rice<\/b><small class="text-\[12px\] text-mute shrink-0 hidden xl:inline">SKU-1001<\/small><span[^>]*>Below cost<\/span><\/div><span aria-hidden="true" data-picture="rice"/);
  });

  it('draws squares on the first rows only, so a long list costs no more', () => {
    const items = Array.from({ length: PICTURE_ROWS + 15 }, (_, i) => item({ id: `p${i}`, name: `Matta rice ${i}` }));
    const html = pane(items, { showTopSellers: false });
    expect(html.match(/data-testid="pos-row-fit"/g)).toHaveLength(PICTURE_ROWS);
    expect(html.match(/<div class="flex items-center gap-2 min-w-0"><b /g)).toHaveLength(15);
    expect(html.match(/data-picture="rice"/g)).toHaveLength(PICTURE_ROWS);
  });

  it('works out a product once, not on every redraw', () => {
    const items = [item({ name: 'Toor dal' }), item({ name: 'Sugar loose' })];
    categoryPicture.mockClear();
    pane(items);
    pane(items);
    pane([items[1]]);
    expect(categoryPicture).toHaveBeenCalledTimes(2);
    pane([{ ...items[1], name: 'Fresh milk' }]);
    expect(categoryPicture).toHaveBeenCalledTimes(3);
  });

  it('says nothing to a screen reader', () => {
    for (const html of [square(photo), square({}), square({ name: 'Coir mat' })]) {
      expect(html).toContain('aria-hidden="true"');
      expect(html).not.toMatch(/title=|aria-label=/);
    }
    expect(square(photo).match(/ alt="([^"]*)"/g)).toEqual([' alt=""']);
  });

  it('loads a photo lazily, on top of the category picture', () => {
    const html = square(photo);
    expect(html).toMatch(/<img[^>]*loading="lazy"/);
    expect(html).toContain('data-picture="rice"');
    expect(html).toContain('bl-pic-rice');
  });
});

describe('a photo that does not load', () => {
  let dom;
  afterEach(() => dom?.cleanup());

  const find = (node, name) => (node.nodeName === name ? node
    : node.childNodes.map((c) => find(c, name)).find(Boolean));
  const reactProps = (node) => node[Object.keys(node).find((k) => k.startsWith('__reactProps'))];
  const fail = async (over) => {
    dom = installMiniDom();
    const root = createRoot(dom.container);
    await act(async () => root.render(itemSquare(item(over), 'row')));
    const img = find(dom.container, 'IMG');
    await act(async () => reactProps(img).onError({ currentTarget: img }));
    const src = img.getAttribute('src');
    // A second failure must not start a loop.
    await act(async () => reactProps(img).onError({ currentTarget: img }));
    expect(img.getAttribute('src')).toBe(src);
    await act(async () => root.unmount());
    return decodeURIComponent(src);
  };

  it('is replaced by the category picture', async () => {
    const src = await fail(photo);
    expect(src.startsWith('data:image/svg+xml,<svg')).toBe(true);
  });

  it('is replaced by two letters when no word is known', async () => {
    expect(await fail({ ...photo, name: 'Coir mat' })).toContain('>CM</text>');
  });
});
