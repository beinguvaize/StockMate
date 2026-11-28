import { describe, it, expect } from 'vitest';
import {
  reorderOf, statusOf, filterProducts, inventoryKpis, stockBarParts, initials, avatarTone,
  productPill, classifyMovement, filterMovements, dayMonth, priceListCounts, bulkEditPatch, applyEach, formSteps,
  hasNoGstRate, gstRateOf, parseGstRate, gstLabel, filterGstRows, countNoGstRate, GST_PRESET_RATES, gstStrip, categoryCounts,
  toggleTick, headerTick, toggleTickShown, tickedProducts, gstSavePlan, runGstPlan, stillTicked, failureHeading,
} from './inventoryView';

const P = (o) => ({ id: o.id || o.name, name: 'Item', stock: 0, costPrice: 0, sellingPrice: 0, ...o });

describe('row state', () => {
  it('reads the reorder level from any of its names', () => {
    expect(reorderOf({ lowStockThreshold: '8' })).toBe(8);
    expect(reorderOf({ low_stock_threshold: 4 })).toBe(4);
    expect(reorderOf({})).toBe(10);           // none set: the default, 10
    expect(reorderOf({ lowStockThreshold: 0 })).toBe(0);
  });
  it('low is at or below the reorder level, out at 0 or below', () => {
    expect(statusOf(0, 10)).toBe('crit');
    expect(statusOf(-2, 10)).toBe('crit');
    expect(statusOf(10, 10)).toBe('low');
    expect(statusOf(8, 10)).toBe('low');
    expect(statusOf(11, 10)).toBe('ok');
    expect(statusOf(8, 0)).toBe('ok');
  });
  it('the panel pill follows the row rule', () => {
    expect(productPill({ lowStockThreshold: 8 }, 4)).toEqual({ tone: 'warn', label: 'Low · 4 left' });
    expect(productPill({ lowStockThreshold: 8 }, 0).tone).toBe('bad');
    expect(productPill({ lowStockThreshold: 2 }, 4)).toEqual({ tone: 'good', label: 'In stock' });
    expect(productPill({}, 0, { service: true }).label).toBe('Service');
  });
});

describe('filterProducts', () => {
  const list = [
    P({ name: 'Rice 1 kg', sku: 'RICE-1', category: 'Staples', stock: 30 }),
    P({ name: 'Salt 1 kg', sku: 'SALT-1', category: 'Staples', stock: 3 }),
    P({ name: 'Oil 1 L', category: 'Oil', stock: 0, barcode: '890123' }),
    P({ name: 'Repair hour', product_type: 'SERVICE', stock: 0 }),
  ];
  it('searches name, SKU, category and barcode', () => {
    expect(filterProducts(list, { query: 'salt' }).map((p) => p.name)).toEqual(['Salt 1 kg']);
    expect(filterProducts(list, { query: '890123' }).map((p) => p.name)).toEqual(['Oil 1 L']);
    expect(filterProducts(list, { query: 'staples' })).toHaveLength(2);
  });
  it('Low is above 0 and at or below the reorder level, Out is exactly 0, and a service is in neither', () => {
    expect(filterProducts(list, { stock: 'LOW' }).map((p) => p.name)).toEqual(['Salt 1 kg']);
    const own = [P({ name: 'A', stock: 8, lowStockThreshold: 10 }), P({ name: 'B', stock: 4, lowStockThreshold: 3 })];
    expect(filterProducts(own, { stock: 'LOW' }).map((p) => p.name)).toEqual(['A']);
    expect(filterProducts(list, { stock: 'OUT' }).map((p) => p.name)).toEqual(['Oil 1 L']);
  });
  it('filters by type and category', () => {
    expect(filterProducts(list, { type: 'SERVICE' })).toHaveLength(1);
    expect(filterProducts(list, { category: 'Oil' })).toHaveLength(1);
  });
});

describe('inventoryKpis', () => {
  it('values retail over sellable stock only and counts in, low and out', () => {
    const k = inventoryKpis([
      P({ stock: 10, costPrice: 10, sellingPrice: 15, category: 'A', lowStockThreshold: 5 }),
      P({ stock: 2, costPrice: 5, sellingPrice: 8, category: 'A' }),
      P({ stock: 0, costPrice: 5, sellingPrice: 8, category: 'B' }),
      P({ stock: 4, costPrice: 20, sellingPrice: 0, product_type: 'RAW' }),
      P({ stock: 0, sellingPrice: 300, product_type: 'SERVICE' }),
    ]);
    expect(k.stockValue).toBe(100 + 10 + 80);
    expect(k.retailValue).toBe(150 + 16);
    expect(k.rawValue).toBe(80);
    expect(k.marginValue).toBe(166 - 110);
    expect([k.inCount, k.lowStock, k.outOfStock]).toEqual([1, 1, 1]);
    expect(k.totalUnits).toBe(12);
    expect(k.uniqueCats).toBe(2);
  });
  it('splits the bar by share', () => {
    expect(stockBarParts({ inCount: 2, lowStock: 1, outOfStock: 1 })).toEqual({ in: 50, low: 25, out: 25 });
    expect(stockBarParts({})).toBeNull();
  });
});

describe('avatars', () => {
  it('takes two initials', () => {
    expect(initials('Aashirvaad Atta 5 kg')).toBe('AA');
    expect(initials('Toor')).toBe('TO');
    expect(initials('')).toBe('?');
  });
  it('gives the same tint to the same key', () => {
    expect(avatarTone('Staples')).toBe(avatarTone('Staples'));
    expect(avatarTone('x')).toBeGreaterThanOrEqual(1);
    expect(avatarTone('x')).toBeLessThanOrEqual(6);
  });
});

describe('stock history', () => {
  it('tells adjustments and transfers apart by the reason', () => {
    expect(classifyMovement({ type: 'OUT', reason: 'Manual adjustment: damaged' })).toBe('ADJUST');
    expect(classifyMovement({ type: 'IN', reason: 'Transfer from godown' })).toBe('TRANSFER');
    expect(classifyMovement({ type: 'OUT', reason: 'Sale SAL-1' })).toBe('OUT');
    expect(classifyMovement({ type: 'IN', reason: 'Purchase PUR-1' })).toBe('IN');
  });
  it('searches product and reason, and filters by type', () => {
    const log = [
      { product_id: 'p1', type: 'OUT', reason: 'Sale SAL-1' },
      { product_id: 'p2', type: 'IN', reason: 'Purchase PUR-1' },
    ];
    const nameOf = (id) => ({ p1: 'Rice', p2: 'Salt' }[id]);
    expect(filterMovements(log, { query: 'rice', nameOf })).toHaveLength(1);
    expect(filterMovements(log, { query: 'pur-1', nameOf })).toHaveLength(1);
    expect(filterMovements(log, { type: 'IN', nameOf })).toHaveLength(1);
  });
  it('shows the day in the shop time zone', () => {
    expect(dayMonth('2026-11-08')).toBe('08 Nov');
    // 20:00 UTC on the 25th is already the 26th in Kolkata.
    expect(dayMonth('2026-11-25T20:00:00Z')).toBe('26 Nov');
    expect(dayMonth(null)).toBe('—');
  });
});

describe('priceListCounts', () => {
  it('counts distinct products per tier', () => {
    const c = priceListCounts([
      { tier: 'WHOLESALE', product_id: 'a', min_qty: 1 },
      { tier: 'WHOLESALE', product_id: 'a', min_qty: 10 },
      { tier: 'WHOLESALE', product_id: 'b', min_qty: 1 },
      { tier: 'DISTRIBUTOR', product_id: 'a', min_qty: 1 },
    ]);
    expect(c).toEqual({ WHOLESALE: 2, DISTRIBUTOR: 1, total: 3 });
  });
});

describe('bulkEditPatch (moved unchanged)', () => {
  const blank = { category: '', pricePct: '', sellPrice: '', reorder: '', gstRate: '' };
  it('leaves blank fields alone', () => {
    expect(bulkEditPatch({ sellingPrice: 100 }, blank)).toEqual({});
  });
  it('applies a percentage rounded to paise', () => {
    expect(bulkEditPatch({ sellingPrice: 99.99 }, { ...blank, pricePct: '5' })).toEqual({ sellingPrice: 104.99 });
    expect(bulkEditPatch({ sellingPrice: 100 }, { ...blank, pricePct: '-10' })).toEqual({ sellingPrice: 90 });
  });
  it('sets category, reorder level, a fixed price and GST, never stock or cost', () => {
    const u = bulkEditPatch({ sellingPrice: 50, stock: 3, costPrice: 40 }, { category: 'Oil', pricePct: '', sellPrice: '60', reorder: '0', gstRate: '18' });
    expect(u).toEqual({ category: 'Oil', sellingPrice: 60, lowStockThreshold: 0, taxRate: 18 });
  });
});

describe('applyEach', () => {
  it('keeps each failure with its reason and carries on', async () => {
    const r = await applyEach([1, 2, 3], async (n) => {
      if (n === 2) return { error: new Error('permission denied') };
      if (n === 3) throw new Error('Failed to fetch');
      return { error: null };
    });
    expect(r.done).toEqual([1]);
    expect(r.failed.map((f) => [f.item, f.error.message])).toEqual([[2, 'permission denied'], [3, 'Failed to fetch']]);
  });
});

describe('formSteps', () => {
  it('marks details, pricing and photo', () => {
    const s = formSteps({ name: 'Rice', sku: 'R-1' }, { pricingError: null, hasPhoto: false });
    expect(s.map((x) => x.state)).toEqual(['done', 'done', 'done', 'optional']);
    const t = formSteps({ name: '', sku: '' }, { pricingError: 'Cost price is required', hasPhoto: true });
    expect(t.map((x) => x.state)).toEqual(['todo', 'todo', 'done', 'done']);
  });
});

describe('GST rates screen', () => {
  const list = [
    P({ id: 'a', name: 'Rice', category: 'Staples', taxRate: 0 }),
    P({ id: 'b', name: 'Soap', category: 'Care', taxRate: 18 }),
    P({ id: 'c', name: 'Salt', category: 'Staples', taxRate: null }),
    P({ id: 'd', name: 'Oil', category: 'Staples', taxRate: 5, sku: 'OIL-1' }),
    P({ id: 'e', name: 'Gold', category: 'Care', taxRate: 3 }),
  ];

  it('0, blank and unreadable are one state, "not set"; any other rate is set', () => {
    expect(hasNoGstRate({ taxRate: 0 })).toBe(true);
    expect(hasNoGstRate({ taxRate: '0' })).toBe(true);
    expect(hasNoGstRate({ taxRate: null })).toBe(true);
    expect(hasNoGstRate({})).toBe(true);
    expect(hasNoGstRate({ taxRate: '' })).toBe(true);
    expect(hasNoGstRate({ taxRate: 'x' })).toBe(true);
    expect(hasNoGstRate({ taxRate: 5 })).toBe(false);
    expect(hasNoGstRate({ taxRate: '0.25' })).toBe(false);
    expect(gstRateOf({ taxRate: '18' })).toBe(18);
    expect(gstRateOf({ taxRate: 0 })).toBeNull();
    expect(countNoGstRate(list)).toBe(2);
  });

  it('offers the five slabs and labels rates', () => {
    expect(GST_PRESET_RATES).toEqual([0, 5, 12, 18, 28]);
    expect(gstLabel(18)).toBe('18%');
    expect(gstLabel(0.25)).toBe('0.25%');
  });

  it('a custom rate is 0 to 100, two decimals', () => {
    expect(parseGstRate('3')).toBe(3);
    expect(parseGstRate('0')).toBe(0);
    expect(parseGstRate('0.255')).toBe(0.26);
    expect(parseGstRate('')).toBeNull();
    expect(parseGstRate(null)).toBeNull();
    expect(parseGstRate('-1')).toBeNull();
    expect(parseGstRate('101')).toBeNull();
    expect(parseGstRate('abc')).toBeNull();
  });

  it('filters by not set, category and search, sorted by category then name', () => {
    expect(filterGstRows(list).map(p => p.id)).toEqual(['a', 'c']);
    expect(filterGstRows(list, { show: 'ALL' }).map(p => p.id)).toEqual(['e', 'b', 'd', 'a', 'c']);
    expect(filterGstRows(list, { show: 'ALL', category: 'Staples' }).map(p => p.id)).toEqual(['d', 'a', 'c']);
    expect(filterGstRows(list, { category: 'Staples', query: 'sal' }).map(p => p.id)).toEqual(['c']);
    expect(filterGstRows(list, { show: 'ALL', query: 'oil-1' }).map(p => p.id)).toEqual(['d']);
  });

  it('a row set just now stays in the "not set" list while it is kept', () => {
    const after = list.map(p => (p.id === 'a' ? { ...p, taxRate: 18 } : p));
    expect(filterGstRows(after).map(p => p.id)).toEqual(['c']);
    expect(filterGstRows(after, { keep: new Set(['a']) }).map(p => p.id)).toEqual(['a', 'c']);
    // Kept rows still obey search and category.
    expect(filterGstRows(after, { keep: new Set(['a']), query: 'salt' }).map(p => p.id)).toEqual(['c']);
  });

  it('the strip: not set, rate set, and the split by slab with other rates apart', () => {
    const s = gstStrip(list);
    expect(s).toMatchObject({ total: 5, unset: 2, set: 3, other: 1 });
    expect(s.mix).toEqual([{ rate: 5, count: 1 }, { rate: 12, count: 0 }, { rate: 18, count: 1 }, { rate: 28, count: 0 }]);
    expect(gstStrip([])).toMatchObject({ total: 0, unset: 0, set: 0 });
  });

  it('category counts: most first, then by name; blank is Uncategorised', () => {
    expect(categoryCounts([...list, P({ id: 'f', name: 'X' })])).toEqual([
      { category: 'Staples', count: 3 }, { category: 'Care', count: 2 }, { category: 'Uncategorised', count: 1 },
    ]);
  });

  describe('selection', () => {
    it('ticks and unticks one row', () => {
      const s1 = toggleTick(new Set(), 'a');
      expect([...s1]).toEqual(['a']);
      expect([...toggleTick(s1, 'a')]).toEqual([]);
    });
    it('the header box reads none, some or all of the rows shown', () => {
      const rows = filterGstRows(list); // a, c
      expect(headerTick(new Set(), rows)).toBe('none');
      expect(headerTick(new Set(['a']), rows)).toBe('some');
      expect(headerTick(new Set(['a', 'c', 'b']), rows)).toBe('all');
      expect(headerTick(new Set(['a']), [])).toBe('none');
    });
    it('the header click ticks the shown rows and leaves hidden ticks alone', () => {
      const rows = filterGstRows(list); // a, c
      const s = toggleTickShown(new Set(['b']), rows);
      expect([...s].sort()).toEqual(['a', 'b', 'c']);
      // All shown ticked: untick only those shown.
      expect([...toggleTickShown(s, rows)]).toEqual(['b']);
    });
    it('a ticked product that no longer exists drops out', () => {
      expect(tickedProducts(list, new Set(['c', 'gone', 'a'])).map(p => p.id)).toEqual(['a', 'c']);
    });
  });

  describe('save plan', () => {
    it('one update per ticked product, and the patch is taxRate alone', () => {
      const plan = gstSavePlan(list.slice(0, 2), '18');
      expect(plan.rate).toBe(18);
      expect(plan.items.map(i => [i.product.id, i.patch])).toEqual([['a', { taxRate: 18 }], ['b', { taxRate: 18 }]]);
      expect(Object.keys(plan.items[0].patch)).toEqual(['taxRate']);
    });
    it('0% is a real choice; nothing ticked or no rate means no plan', () => {
      expect(gstSavePlan(list.slice(0, 1), 0).rate).toBe(0);
      expect(gstSavePlan([], 18)).toBeNull();
      expect(gstSavePlan(list, null)).toBeNull();
      expect(gstSavePlan(list, '150')).toBeNull();
    });
  });

  describe('running the plan and reporting', () => {
    const plan = () => gstSavePlan(list.slice(0, 4), 12);

    it('writes in turn and sorts saved, refused and unconfirmed, each with the real reason', async () => {
      const calls = [];
      const out = await runGstPlan(plan(), async (p, patch) => {
        calls.push([p.id, patch]);
        if (p.id === 'b') return { error: { message: 'new row violates row-level security policy for table "products"' } };
        if (p.id === 'c') return { error: new TypeError('Failed to fetch') };
        if (p.id === 'd') throw new Error('duplicate key value violates unique constraint');
        return { error: null };
      });
      expect(calls).toEqual([['a', { taxRate: 12 }], ['b', { taxRate: 12 }], ['c', { taxRate: 12 }], ['d', { taxRate: 12 }]]);
      expect(out.rate).toBe(12);
      expect(out.saved.map(p => p.id)).toEqual(['a']);
      expect(out.rejected.map(f => [f.item.id, f.reason])).toEqual([
        ['b', 'new row violates row-level security policy for table "products"'],
        ['d', 'duplicate key value violates unique constraint'],
      ]);
      // A dropped connection may have committed: never filed as "not saved".
      expect(out.unconfirmed.map(f => [f.item.id, f.reason])).toEqual([['c', 'Failed to fetch']]);
      expect([...stillTicked(out)].sort()).toEqual(['b', 'c', 'd']);
    });

    it('a refusal with no words still says the server gave no reason', async () => {
      const out = await runGstPlan(gstSavePlan(list.slice(0, 1), 5), async () => ({ error: {} }));
      expect(out.rejected[0].reason).toBe('The server refused it and gave no reason.');
    });

    it('"queued" on the web is unconfirmed (nothing is queued there); on desktop it is held', async () => {
      const write = async () => ({ error: null, queued: true });
      const web = await runGstPlan(gstSavePlan(list.slice(0, 1), 5), write);
      expect(web.saved).toEqual([]);
      expect(web.unconfirmed.map(f => f.item.id)).toEqual(['a']);
      const desk = await runGstPlan(gstSavePlan(list.slice(0, 1), 5), write, { queuedIsReal: true });
      expect(desk.queued.map(p => p.id)).toEqual(['a']);
      expect(desk.unconfirmed).toEqual([]);
      expect(stillTicked(desk).size).toBe(0);
    });

    it('no plan writes nothing', async () => {
      let n = 0;
      const out = await runGstPlan(null, async () => { n += 1; return {}; });
      expect(n).toBe(0);
      expect(out.saved).toEqual([]);
    });

    it('the heading says refused and unconfirmed apart, and "still Not set" only when true', () => {
      const a = list[0]; const b = list[1]; const c = list[2];
      expect(failureHeading({ rejected: [{ item: a }, { item: c }], unconfirmed: [] })).toBe('2 not saved · still ticked, still Not set');
      expect(failureHeading({ rejected: [{ item: a }], unconfirmed: [{ item: b }] }))
        .toBe('1 not saved · 1 not confirmed, may have saved · still ticked');
      expect(failureHeading({ rejected: [], unconfirmed: [] })).toBe('');
    });
  });
});
