import React from 'react';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, vi, beforeAll, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * Stage 3a, the real register: InvoiceBuilder mounted with a bill, then F10
 * (take payment) and Enter (save), with the drive switch OFF and ON. What is
 * handed to the save (onPlaceSale) must be byte-identical, and the bill pane
 * must print the same text, on every bill below, the 1 paisa classes
 * included. ON, the core really is loaded (the checked-in .wasm) and really
 * drives the pane where it agrees.
 */

const core = vi.hoisted(() => ({ mod: null, loads: 0, driveModuleLoads: 0 }));
// Counts how often drive.js itself is loaded (the factory runs on first import).
vi.mock('../../../lib/rustcore/drive', async (orig) => { core.driveModuleLoads += 1; return orig(); });
vi.mock('../../../lib/rustcore/shadow', async (orig) => ({
  ...(await orig()),
  loadCore: () => { core.loads += 1; return Promise.resolve(core.mod); },
}));
vi.mock('../../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }) }));
vi.mock('../../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../../../context/AuthContext', () => ({ useAuth: () => ({ isOwner: true }) }));
vi.mock('../../../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../../../lib/supabase', () => {
  // Any read chain resolves to no rows (batch costs: the margin hint only).
  const chain = () => new Proxy(() => {}, {
    get: (_t, k) => (k === 'then' ? (res) => res({ data: [], error: null }) : chain()),
    apply: () => chain(),
  });
  return { supabase: chain() };
});
vi.mock('../../../lib/errorLogger', () => ({ logCodedError: async () => {} }));
vi.mock('../../../hooks/useFillHeight', () => ({ useFillHeight: () => [{ current: null }, null] }));
vi.mock('../../../lib/pos/cameraScan', () => ({ cameraScanSupported: () => false }));
vi.mock('./CashBillPrint', () => ({ default: () => null }));

globalThis.React = React;

const DEMO = '3d666d92-f5b4-44c3-a811-270557ad2fc6';

beforeAll(async () => {
  const m = await import('../../../lib/rustcore/pkg/bookledger_core_wasm.js');
  const wasm = readFileSync(fileURLToPath(new URL('../../../lib/rustcore/pkg/bookledger_core_wasm_bg.wasm', import.meta.url)));
  m.initSync({ module: wasm });
  core.mod = m;
});

// [name, taxMode, lines [price, qty, gst%], what the pane shows with the drive on]
const BILLS = [
  ['plain packets, GST on top', 'EXCLUSIVE', [[285, 2, 5], [140, 1, 18], [28, 2, 0]], 'core'],
  ['plain packets, GST inside', 'INCLUSIVE', [[285, 2, 5], [155, 3, 5], [58, 1, 12], [25, 4, 18]], 'core'],
  ['no-GST shop', 'NONE', [[45, 3, 0], [12.5, 2, 0]], 'core'],
  ['1 paisa class: half-paisa GST on packets', 'EXCLUSIVE', [[491.9, 3, 5], [490, 2, 5]], 'differs'],
  ['1 paisa class: price 1.005', 'EXCLUSIVE', [[1.005, 1, 0]], 'differs'],
  ['weighed 1.5 kg x 45.75, GST inside', 'INCLUSIVE', [[45.75, 1.5, 5]], 'core'],
  ['weighed, no GST', 'NONE', [[45.75, 1.5, 0], [9.395, 21, 0]], 'core'],
  ['packet price / size (long decimals)', 'EXCLUSIVE', [[100 / 3, 3, 12], [250 / 7, 7, 18]], 'long-decimal-price'],
  ['grams', 'INCLUSIVE', [[572.04, 0.255, 28], [86.5, 0.75, 12]], 'core'],
  ['big bill', 'EXCLUSIVE', [[86274.07, 5, 28], [391.44, 4.393, 12], [0.08, 19, 12]], 'core'],
];

const productsOf = (lines) => lines.map((_, i) => ({ id: `p${i}`, name: `Item ${i}`, stock: 1e6, price: lines[i][0], unit: 'PCS' }));
const cartOf = (lines) => lines.map(([price, quantity, taxRate], i) => ({ uid: `u${i}`, productId: `p${i}`, name: `Item ${i}`, price, quantity, taxRate, unit: 'PCS' }));

const driveStats = () => JSON.parse(localStorage.getItem('bl.rustShadow.stats') || '{}').drive || null;

// Lets React and pending imports run until `ready()` holds. Each turn is its own
// act(): state set inside one act() is only rendered when that act() ends.
async function until(act, ready, what) {
  const end = Date.now() + 10_000;
  while (!ready()) {
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await act(async () => { await new Promise((r) => setTimeout(r, 1)); });
  }
}

async function ringUp(taxMode, lines, driveOn) {
  const dom = installMiniDom();
  if (driveOn) localStorage.setItem('bl.rustDrive', '1');
  const { act } = await import('react');
  const { createRoot } = await import('react-dom/client');
  const { default: InvoiceBuilder } = await import('./InvoiceBuilder.jsx');
  const saved = [];
  const onPlaceSale = vi.fn(async (sale) => { saved.push(JSON.stringify({ ...sale, id: 'X' })); return { success: true }; });
  const root = createRoot(dom.container);
  await act(async () => {
    root.render(<InvoiceBuilder products={productsOf(lines)} clients={[]} onPlaceSale={onPlaceSale}
      currentTenantId={DEMO} taxMode={taxMode} initialCart={cartOf(lines)} />);
  });
  // On: drive.js and the core are imported when first needed, which takes longer
  // on a busy machine. The bill is counted once the pane has been driven.
  if (driveOn) await until(act, driveStats, 'the core to drive the bill pane');
  const pane = dom.container.textContent;
  const key = (k) => window.dispatchEvent({ type: 'keydown', key: k, code: k, preventDefault() {}, defaultPrevented: false });
  await act(async () => { key('F10'); });
  await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  await act(async () => { key('Enter'); });
  await act(async () => { await new Promise((r) => setTimeout(r, 5)); });
  await until(act, () => saved.length > 0, 'the sale to be handed to the save');
  await act(async () => root.unmount());
  const drive = driveStats();
  dom.cleanup();
  return { saved, pane, drive };
}

afterEach(() => vi.restoreAllMocks());

describe('stage 3a in the register: drive on vs off', () => {
  it('drive off (every real shop): drive.js and the core are never loaded', async () => {
    const off = await ringUp('EXCLUSIVE', [[285, 2, 5]], false);
    expect(off.saved).toHaveLength(1);
    expect(core.driveModuleLoads).toBe(0);
    expect(core.loads).toBe(0);
  });

  for (const [name, taxMode, lines, expected] of BILLS) {
    it(`${name}: the same payload and the same bill pane`, async () => {
      vi.spyOn(console, 'warn').mockImplementation(() => {});
      const loadsBefore = core.loads;
      const off = await ringUp(taxMode, lines, false);
      expect(core.loads).toBe(loadsBefore); // off: the core is never asked for
      const on = await ringUp(taxMode, lines, true);
      expect(core.loads).toBeGreaterThan(loadsBefore); // on: it really ran
      expect(off.saved).toHaveLength(1);
      expect(on.saved).toEqual(off.saved);
      expect(on.pane).toBe(off.pane);
      expect(on.pane).toMatch(/Total₹[\d,]+\.\d\d/);
      expect(off.drive).toBe(null); // off: nothing counted
      // On: one bill counted, driven or fallen back as expected.
      expect(on.drive.driven + on.drive.fellBack).toBe(1);
      const got = on.drive.driven ? 'core' : Object.keys(on.drive.reasons)[0];
      process.stderr.write(`[drive register] ${name}: ${got}\n`);
      expect(got).toBe(expected);
    });
  }
});

describe('stage 3a: the driven figures reach the bill pane only', () => {
  it('shownBill is read only by BillPane\'s rows and shownTotal; the save reads posTotals', () => {
    const src = readFileSync(fileURLToPath(new URL('./InvoiceBuilder.jsx', import.meta.url)), 'utf8').replace(/\r\n/g, '\n');
    const uses = src.match(/shownBill\.[a-zA-Z]+/g);
    expect(uses).toEqual(['shownBill.rows', 'shownBill.total']);
    expect(src).toContain('rows={shownBill.rows}');
    expect(src).toContain('shownTotal={shownBill.total}');
    const save = src.slice(src.indexOf('const handleCompleteSale'), src.indexOf('saleSig = saleSignature(saleData)'));
    expect(save).toContain('totalAmount: total,');
    expect(save).not.toContain('shownBill');
    // `total` and the figures saved are posTotals' own, assigned once.
    expect(src).toContain('const { tax, taxableAmount, serviceChargeAmt, discountAmt, total } = totals;');
    expect(src.match(/const totals = computePosTotals\(/g)).toHaveLength(1);
  });
});
