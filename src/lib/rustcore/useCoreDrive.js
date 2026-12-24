/**
 * Stage 3a's hook (Rust web plan): what the POS bill pane SHOWS. The logic is
 * in drive.js; this file is all the sales screen carries for every shop.
 *
 * Flag off (every real shop; flag.js driveEnabled): returns the JS rows and
 * total exactly as given, loads nothing (not drive.js, not the core, not the
 * .wasm), counts nothing.
 * Flag on (demo shop + localStorage bl.rustDrive=1): loads drive.js and the
 * core once; until they are ready, or if drive.js cannot load, the JS figures
 * are shown; then drive.js decides, per bill, core figure or JS figure.
 *
 * Display only: it reads `totals` and `rows` and never changes them; the save
 * goes on reading posTotals' own figures.
 */
import { useEffect, useMemo, useState } from 'react';
import { driveEnabled } from './flag';
import { quietImport } from './quietLoad';

const loadDrive = () => quietImport('drive', () => import('./drive'));

export function useCoreDrive(tenantId, cart, opts, totals, rows) {
  const on = driveEnabled(tenantId);
  // null: not loaded yet. { drive, core }: core is the module, or null if it failed.
  const [mods, setMods] = useState(null);

  useEffect(() => {
    if (!on || mods) return undefined;
    let live = true;
    loadDrive()
      .then((drive) => drive.loadDriveCore().then((core) => ({ drive, core }), () => ({ drive, core: null })))
      .then((m) => { if (live) setMods(m); }, () => { /* drive.js did not load: the JS figures stay */ });
    return () => { live = false; };
  }, [on, mods]);

  // Only the numbers: no names, codes or customer details.
  const input = on ? {
    taxMode: opts?.taxMode || 'EXCLUSIVE',
    discount: String(opts?.discount ?? ''),
    deliveryFee: Number(opts?.deliveryFee) || 0,
    serviceChargePct: Number(opts?.serviceChargePct) || 0,
    lines: (Array.isArray(cart) ? cart : []).map((i) => ({ quantity: i?.quantity, price: i?.price, taxRate: i?.taxRate })),
  } : null;
  const key = on ? JSON.stringify([input, rows?.map((r) => [r.key, r.amount]), totals?.total, totals?.gstAfterDiscount]) : '';
  const ready = on && !!mods && Array.isArray(cart) && cart.length > 0;

  const result = useMemo(() => {
    if (!ready) return null;
    try {
      return mods.drive.driveBill(mods.core, cart, opts, totals, rows);
    } catch {
      return null;
    }
    // `key` holds every input driveBill reads.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ready, mods, key]);

  useEffect(() => {
    // Counted once per bill as it stands (key), not per render.
    if (result) { try { mods.drive.noteDrive(result, input); } catch { /* best effort */ } }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [result]);

  if (!result) return { source: on ? 'js' : 'off', rows, total: totals?.total };
  return result;
}
