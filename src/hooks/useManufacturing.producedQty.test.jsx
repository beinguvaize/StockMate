import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

// A tiny production_orders table that applies the filters an update carries.
const rows = [];
vi.mock('../lib/supabase', () => ({
  supabase: {
    from: () => ({
      update: (patch) => {
        const tests = [];
        const q = {
          eq: (k, v) => { tests.push((r) => r[k] === v); return q; },
          neq: (k, v) => { tests.push((r) => r[k] !== v); return q; },
          then: (ok) => {
            rows.filter((r) => tests.every((t) => t(r))).forEach((r) => Object.assign(r, patch));
            return Promise.resolve({ data: null, error: null, status: 204 }).then(ok);
          },
        };
        return q;
      },
    }),
  },
}));
vi.mock('../lib/offline/hookAdapter', () => ({ fetchWithCache: async () => ({ data: [] }) }));

globalThis.React = React;
const { useManufacturing } = await import('./useManufacturing.js');

describe('setProducedQty', () => {
  it('changes a draft, never an order another device has completed', async () => {
    rows.push(
      { id: 'draft', tenant_id: 't1', status: 'DRAFT', qty_produced: 20 },
      { id: 'done', tenant_id: 't1', status: 'COMPLETED', qty_produced: 20 },
    );
    let api;
    const Grab = () => { api = useManufacturing('t1'); return null; };
    renderToStaticMarkup(<Grab />);
    expect((await api.setProducedQty('draft', 19)).error).toBeNull();
    expect((await api.setProducedQty('done', 19)).error).toBeNull();
    expect(rows.map((r) => r.qty_produced)).toEqual([19, 20]);
  });
});
