import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import ItemPane from './ItemPane';
import { ProductAvatar } from '../../../inventory/components/parts';

// The small square on the POS item list: photo, else category picture, else letters. Made-up data.
globalThis.React = React;

const item = (over) => ({ id: over.name, name: 'Matta rice', category: 'Grocery', sellingPrice: 10, stock: 5, taxRate: 5, ...over });
const pane = (items) => renderToStaticMarkup(
  <ItemPane searchRef={{ current: null }} searchTerm="" categories={[]} categoryFilter="ALL" items={items} totalItems={items.length}
    stockOf={(p) => p.stock} lowOf={() => false} cartQtyOf={() => 0} flagsOf={() => ({})} qtyText={(p, n) => String(n)}
    topSellers={items} showTopSellers onAdd={() => {}} cursor={-1} showGst />,
);
const avatar = (product, pictures) => renderToStaticMarkup(<ProductAvatar product={product} pictures={pictures} />);

describe('the square on an item', () => {
  it('shows a category picture, in the row and the top seller', () => {
    expect(pane([item({})]).match(/data-picture="rice"/g)).toHaveLength(2);
  });

  it('shows two letters when no word is known', () => {
    const html = pane([item({ name: 'Coir mat' })]);
    expect(html).not.toContain('data-picture');
    expect(html).toContain('>CM</span>');
  });

  it('lays a lazy photo over the fallback, so the square is never empty or a new size', () => {
    const html = avatar(item({ image: 'https://example.test/a.jpg' }), true);
    expect(html).toContain('data-picture="rice"');
    expect(html).toMatch(/<img[^>]*loading="lazy"[^>]*class="absolute inset-0/);
  });

  it('leaves Inventory as it was: photo alone, or letters', () => {
    expect(avatar(item({ image: 'https://example.test/a.jpg' }), false)).toMatch(/<img[^>]*object-cover[^>]*>$/);
    expect(avatar(item({ image: 'https://example.test/a.jpg' }), false)).not.toContain('<span');
    expect(avatar(item({}), false)).not.toContain('data-picture');
  });
});
