import SaveButton, { useSaveStatus } from '../../../components/motion/SaveButton';
import RollingNumber from '../../../components/motion/RollingNumber';
import React, { useState, useMemo, useRef, useLayoutEffect, useEffect } from 'react';
import { createPortal } from 'react-dom';
import { Plus, Trash2, Search, X, TrendingUp, TrendingDown, ArrowLeft, Banknote, Landmark, Clock } from 'lucide-react';
import Dialog from '../../../components/ui/Dialog';
import { useLater } from '../../../hooks/useLater';
import { Button } from '../../../components/ui/button';
import { Eyebrow } from '../../../components/ui/FigureStrip';
import { lbl, hint, field, fieldSm } from '../lib/ui';
import { todayISOInAppTZ } from '../../../lib/utils';
import { dateBounds, dateProblem } from '../../../lib/billDate';
import { buildCatalogIndex, findByCode } from '../../../lib/pos/catalog';
import QuickCreateProductModal from './QuickCreateProductModal';
import { lineUnitCost, priceChanges, priceKeepingMargin } from '../lib/priceChange';
import { priceCheck } from '../lib/priceCheck';
import PriceCheckDialog from './PriceCheckDialog';
import { useFocusAfterDialog } from '../lib/useFocusAfterDialog';
import { computePurchaseLineTax, purchaseTaxParams, productRate } from '../../../lib/purchaseLineTax';
import { shadowPurchase } from '../../../lib/rustcore/purchaseShadow';
import { useLeaveGuard } from '../../../lib/useLeaveGuard';
import { isCreditType } from '../../../lib/bills';
import { isElectron } from '../../../lib/offline/hookAdapter';
import { addPaid, billMoney, billPayloads, restOfPaidNow } from '../lib/saveBill';
import {
  gstFieldsShown, defaultPricesIncludeGst, buildPurchaseBill, roundOffError, lineCaption,
  previewStockLine, billTotalLabel,
} from '../../../lib/purchaseGstBill';
import { SupplierGstinLine, PricesBasisToggle, GstRateSelect, GstCheckBlock, NoGstShopBanner, SavedGstSettingsNote, NewBadge } from './PurchaseGstParts';

const inr = (n) => `₹${Number(n).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;
// A product's GST rate as the text the rate field holds; blank when it has none.
const rateText = (p) => { const r = productRate(p); return r === null ? '' : String(r); };

// In this computer's queue: not on the server yet.
const KEPT_HERE = 'Kept on this computer';

/**
 * The step between "Save" and saving, shown only when the bill changes what
 * an item costs. Each changed item can get a new selling price here; leaving
 * the field as it is keeps the current one.
 */
const PriceChangeReview = ({ changes, prices, setPrice, onBack, onConfirm, loading, saved, total }) => {
  const ups = changes.filter((c) => c.direction === 'UP').length;
  const downs = changes.length - ups;
  return (
    <Dialog open onClose={onBack} width={740} label="New selling prices"
      title={changes.length === 1 ? 'This bill changes an item’s cost' : `This bill changes the cost of ${changes.length} items`}
      subtitle={`${[ups && `${ups} went up`, downs && `${downs} came down`].filter(Boolean).join(', ')}. Check the selling prices before saving. Leave a price as it is to keep it.`}
      footer={(
        <>
          <Button variant="secondary" className="!flex-none px-5" onClick={onBack}><ArrowLeft /> Back to bill</Button>
          <Button onClick={onConfirm} disabled={loading || !!saved} data-testid="price-change-confirm">
            {saved || (loading ? 'Saving…' : `Save purchase${total > 0 ? ` · ${billTotalLabel(total)}` : ''}`)}
          </Button>
        </>
      )}>
      <div className="overflow-x-auto rounded-xl shadow-[inset_0_0_0_1px_var(--color-line)]" data-testid="price-change-review">
        <table className="w-full border-collapse text-[13px] tabular-nums">
          <thead className="bg-tile">
            <tr className="text-left font-tight text-[11.5px] text-mute">
              <th className="px-3 py-[9px] font-semibold">Item</th>
              <th className="px-3 py-[9px] text-right font-semibold">Cost was</th>
              <th className="px-3 py-[9px] text-right font-semibold">Cost now</th>
              <th className="px-3 py-[9px] text-right font-semibold">Margin now</th>
              <th className="px-3 py-[9px] font-semibold">Selling price</th>
            </tr>
          </thead>
          <tbody>
            {changes.map((c) => {
              const typed = parseFloat(prices[c.productId]);
              const sell = typed > 0 ? typed : c.sellingPrice;
              const margin = sell > 0 ? ((sell - c.newCost) / sell) * 100 : null;
              const keep = priceKeepingMargin(c);
              const up = c.direction === 'UP';
              return (
                <tr key={c.productId} data-testid="price-change-row" data-direction={c.direction} className="border-t border-sep">
                  <td className="px-3 py-2.5">
                    <b className="block whitespace-nowrap font-tight text-[13.5px] font-semibold">{c.name}</b>
                    <span className={`mt-0.5 inline-flex items-center gap-1 font-tight text-[12px] font-semibold ${up ? 'text-bad-text' : 'text-good-text'}`}>
                      {up ? <TrendingUp size={12} /> : <TrendingDown size={12} />}
                      {up ? 'Up' : 'Down'} {Math.abs(c.pct).toFixed(1)}%
                    </span>
                  </td>
                  <td className="px-3 py-2.5 text-right font-tight text-mute">{inr(c.oldCost)}</td>
                  <td className="px-3 py-2.5 text-right font-tight">{inr(c.newCost)}{c.unit && <small className="text-mute"> /{c.unit}</small>}</td>
                  <td className={`px-3 py-2.5 text-right font-tight ${margin !== null && margin <= 0 ? 'text-bad-text' : ''}`}>
                    {margin === null ? '—' : `${margin.toFixed(1)}%`}
                    {margin !== null && margin <= 0 && <small className="block whitespace-nowrap font-semibold">Sells at a loss</small>}
                  </td>
                  <td className="px-3 py-2.5">
                    <div className="flex items-center gap-2">
                      <input type="number" min="0" step="0.01"
                        aria-label={`Selling price for ${c.name}`}
                        placeholder={c.sellingPrice > 0 ? c.sellingPrice.toFixed(2) : 'Set price'}
                        value={prices[c.productId] ?? ''}
                        onChange={(e) => setPrice(c.productId, e.target.value)}
                        className={`${fieldSm} !h-8 !w-[104px] text-right`} />
                      {keep !== null && Math.abs(keep - c.sellingPrice) >= 0.005 && (
                        <button type="button" onClick={() => setPrice(c.productId, keep.toFixed(2))}
                          className="whitespace-nowrap font-tight text-[11.5px] font-semibold text-amber-text hover:underline underline-offset-2">
                          {inr(keep)} keeps {c.marginBefore.toFixed(0)}%
                        </button>
                      )}
                    </div>
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
    </Dialog>
  );
};

const sharedCodeText = (n) => `${n} products have this code. Choose one.`;

/** The products on one code, for the person to choose from. */
const SharedCode = ({ hits, onChoose }) => (
  <div className="mt-1.5 rounded-[10px] bg-well p-1.5">
    <p role="status" className="px-1.5 pb-1 text-[12px] font-semibold text-ink-2">{sharedCodeText(hits.length)}</p>
    {hits.map((p) => (
      <button key={p.id} type="button" data-choice={p.id} onClick={() => onChoose(p.id)}
        className="flex w-full items-baseline justify-between gap-2 rounded-pill px-1.5 py-1 text-left text-[12.5px] hover:bg-white">
        <span className="min-w-0 truncate font-medium">{p.name}</span>
        <span className="shrink-0 text-[11.5px] text-mute">₹{p.sellingPrice ?? 0} · Stock {p.stock ?? 0}</span>
      </button>
    ))}
  </div>
);

// Searchable product combobox — plain <select> is unusable once the catalog
// grows past a few dozen items (no way to filter by typing). The results list
// is rendered in a portal (fixed position) so the surrounding form's
// overflow-hidden never clips it.
const ProductPicker = ({ products, value, onSelect, onCreateNew }) => {
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState('');
  const [rect, setRect] = useState(null);
  const inputWrapRef = useRef(null);
  const [later, cancelLater] = useLater();
  const selected = products.find(p => p.id === value);

  const filtered = useMemo(() => {
    const q = query.trim().toLowerCase();
    if (!q) return products.slice(0, 50);
    return products.filter(p =>
      p.name?.toLowerCase().includes(q) ||
      p.sku?.toLowerCase().includes(q) ||
      p.barcode?.toLowerCase?.().includes(q)
    ).slice(0, 50);
  }, [products, query]);

  // Keep the portal dropdown glued to the input on open / scroll / resize.
  useLayoutEffect(() => {
    if (!open) return;
    const measure = () => {
      const el = inputWrapRef.current;
      if (el) setRect(el.getBoundingClientRect());
    };
    measure();
    window.addEventListener('scroll', measure, true);
    window.addEventListener('resize', measure);
    return () => {
      window.removeEventListener('scroll', measure, true);
      window.removeEventListener('resize', measure);
    };
  }, [open]);

  return (
    <div className="relative">
      <div ref={inputWrapRef} className="relative">
        {!selected && <Search size={13} className="absolute left-2.5 top-1/2 -translate-y-1/2 text-mute pointer-events-none" />}
        <input
          type="text"
          className={`${fieldSm} ${selected ? 'pr-7' : 'pl-8 pr-7'} truncate`}
          placeholder="Search product…" aria-label="Product"
          value={open ? query : (selected?.name || '')}
          // Seed the query with the current product and select it, instead of
          // blanking the box. Clearing on focus made tabbing through a row look
          // like the product had been wiped, so it got re-entered every time.
          // Text is selected, so typing still replaces it in one keystroke.
          onFocus={e => { cancelLater(); setQuery(selected?.name || ''); setOpen(true); e.target.select(); }}
          onChange={e => { setQuery(e.target.value); setOpen(true); }}
          onBlur={() => later(() => setOpen(false), 150)}
        />
        {selected && !open && (
          <button
            type="button"
            tabIndex={-1}
            onMouseDown={e => { e.preventDefault(); onSelect(''); setQuery(''); }}
            aria-label="Clear product"
            className="absolute right-2 top-1/2 -translate-y-1/2 text-mute hover:text-ink"
          >
            <X size={13} />
          </button>
        )}
      </div>
      {open && rect && createPortal(
        <div
          // Anchored under the field's left edge, so that is the corner it
          // grows from. It appeared with no transition at all before, which on
          // a list that covers what you were reading reads as a glitch.
          className="menu-pop fixed z-[175] max-h-64 overflow-y-auto rounded-[14px] bg-surface p-1.5 shadow-[0_0_0_1px_rgba(17,20,24,0.06),0_18px_44px_-14px_rgba(17,20,24,0.4)]"
          style={{ left: rect.left, top: rect.bottom + 4, width: Math.max(rect.width, 260), '--menu-origin': 'top left' }}
        >
          {filtered.length === 0 && (
            <div className="px-2.5 py-2.5 text-[12.5px] text-mute">No matches</div>
          )}
          {filtered.map(p => (
            <button
              key={p.id}
              type="button"
              onMouseDown={e => { e.preventDefault(); onSelect(p.id); setQuery(''); setOpen(false); }}
              data-card
              className={`block w-full rounded-lg px-2.5 py-2 text-left text-[13.5px] font-medium transition-colors hover:bg-tile ${p.id === value ? 'bg-amber-soft text-amber-text' : 'text-ink'}`}
            >
              {p.name}
              <span className="mt-0.5 block text-[12px] font-normal text-mute">Stock {p.stock ?? 0}{p.sku ? ` · ${p.sku}` : ''}</span>
            </button>
          ))}
          {/* Add a brand-new product without leaving the purchase form. */}
          {onCreateNew && (
            <button
              type="button"
              onMouseDown={e => { e.preventDefault(); const q = query.trim(); setOpen(false); setQuery(''); onCreateNew(q); }}
              className="sticky bottom-0 mt-1 flex w-full items-center gap-1.5 rounded-pill border-t border-sep bg-surface px-2.5 py-2 text-left font-tight text-[13px] font-semibold text-amber-text hover:bg-tile"
            >
              <Plus size={13} /> Create new product{query.trim() ? ` “${query.trim()}”` : ''}
            </button>
          )}
        </div>,
        document.body
      )}
    </div>
  );
};

/** Bill, paid, owed: only ever what the books say, or will say. */
const MoneyRows = ({ title, testId, total, paid, owed }) => (
  <div data-testid={testId} className="border-line py-1 [&+&]:mt-1.5 [&+&]:border-t [&+&]:pt-2">
    <b className="block font-tight text-[12px] font-semibold text-mute">{title}</b>
    {[['Bill', total, 'text-ink-2'], ['Paid', paid, 'text-good-text'], ['Owed to supplier', owed, owed > 0.005 ? 'text-amber-text' : 'text-ink-2']].map(([name, value, tone]) => (
      <div key={name} className="flex justify-between py-[3px] text-[13px] text-body">
        <span>{name}</span><span className={`font-tight font-medium tabular-nums ${tone}`}>{inr(value)}</span>
      </div>
    ))}
  </div>
);

const emptyLine = () => ({
  _key:              Math.random().toString(36).slice(2),
  linked_product_id: '',
  quantity:          '',
  unit_price:        '',
  total_amount:      '',
  expiry_date:       '',
  tax_rate:          '',    // GST %, prefilled from the product, editable
  taxTouched:        false, // once typed, a product change no longer overwrites it
  barcodeInput:      '',
  barcodeStatus:     null, // null | 'found' | 'not_found' | 'several'
});

// taxEnabled: the database stores purchase tax (usePurchases.taxColumns).
// When false the form is exactly what it was: no rate field, nothing sent.
// billGst: the server keeps bill totals with GST (usePurchases.billGst,
// 20270163). Only then is the bill sent as what is owed, with the price
// choice and the round off; otherwise the old call goes out unchanged.
const MultiPurchaseForm = ({ products, suppliers, warehouses = [], purchases = [], onSave, loading, onCreateProduct, initialProductId = null, onBack, taxEnabled = false, billGst = false, business = null, savedCopy = false, onSaveSupplierGstin = null }) => {
  const gstOn = taxEnabled && gstFieldsShown(business);
  const serverReady = billGst === true;
  const [pricesIncludeGst, setPricesIncludeGst] = useState(() => defaultPricesIncludeGst(business));
  const [roundOff, setRoundOff] = useState('');
  const [header, setHeader] = useState({
    supplier_id:  '',
    location_id:  '',   // target warehouse
    payment_type: 'CASH',
    paid_now: '',   // blank = the payment type decides, as before
    date:         todayISOInAppTZ(),
    bill_no:      '',   // supplier's invoice no — for GSTR-2B invoice-level match
    notes:        '',
  });

  const [lines, setLines] = useState(() => [initialProductId
    ? { ...emptyLine(), linked_product_id: initialProductId, tax_rate: rateText(products.find(p => p.id === initialProductId)) }
    : emptyLine()]);

  // Quick-create state
  const [quickCreate, setQuickCreate] = useState(null); // { lineKey, barcode }
  const [createLoading, setCreateLoading] = useState(false);

  // The products a code means, by the till's rule: none, one or several.
  const catalog = useMemo(() => buildCatalogIndex(products), [products]);

  // What an earlier Save of this bill left: line key -> { state, payload, queued }.
  // 'saved' is done; 'unsure' had no clear answer and goes out again as it was.
  // Both are locked, and so is what the lines of a bill share (supplier, date,
  // payment type): the other lines must join the same bill. "Paid now" stays
  // open for the lines that are not in yet.
  const [kept, setKept] = useState(() => new Map());
  const begun = kept.size > 0;
  const chosenPrices = useRef(new Map()); // product id -> its new selling price, until the whole bill is in
  const [pricesWait, setPricesWait] = useState(false);

  // ── Line helpers ─────────────────────────────────────────────────────────────
  const patchLine = (key, patch) => setLines(prev => prev.map(l => l._key !== key ? l : { ...l, ...patch }));

  // One definition for the column names, so the header and the accessible name
  // of each input cannot drift apart. The inputs are in a grid, not a <table>,
  // and their only visible name is the header above them -- which a screen
  // reader has no way to associate. Each one carries the name itself.
  const LINE_COLUMNS = [
    { key: 'barcode',  label: 'Barcode' },
    { key: 'product',  label: 'Product' },
    { key: 'qty',      label: 'Quantity' },
    { key: 'price',    label: 'Price each' },
    { key: 'gst',      label: 'GST %' },
    { key: 'total',    label: 'Line total' },
    { key: 'expiry',   label: 'Expiry', optional: true },
    { key: 'remove',   label: '' },
  ];

  const updateLine = (key, patch) => {
    setLines(prev => prev.map(l => {
      if (l._key !== key) return l;
      const updated = { ...l, ...patch };
      // A new product brings its own GST rate, unless one was typed already.
      if ('linked_product_id' in patch && !('tax_rate' in patch) && !updated.taxTouched) {
        updated.tax_rate = rateText(products.find(p => p.id === patch.linked_product_id));
      }
      const q = parseFloat(updated.quantity);
      const u = parseFloat(updated.unit_price);
      const t = parseFloat(updated.total_amount);
      if ('quantity' in patch || 'unit_price' in patch) {
        if (!isNaN(q) && !isNaN(u) && q > 0) updated.total_amount = (q * u).toFixed(2);
      } else if ('total_amount' in patch) {
        if (!isNaN(q) && !isNaN(t) && q > 0) updated.unit_price = (t / q).toFixed(4);
      }
      return updated;
    }));
  };

  // Barcode lookup on Enter / blur
  const handleBarcodeSearch = (key, raw) => {
    const val = raw.trim();
    if (!val) { patchLine(key, { barcodeInput: '', barcodeStatus: null }); return; }
    const hits = findByCode(catalog, val);
    // Several products on one code: the person chooses, it never picks. One
    // already chosen on this line stays (leaving the box looks the code up again).
    const chosen = lines.find((l) => l._key === key)?.linked_product_id;
    const found = hits.length > 1 ? hits.find((p) => p.id === chosen) : hits[0];
    if (hits.length > 1 && !found) {
      updateLine(key, { barcodeInput: val, barcodeStatus: 'several', linked_product_id: '' });
    } else if (found) {
      updateLine(key, {
        barcodeInput:      val,
        barcodeStatus:     'found',
        linked_product_id: found.id,
      });
    } else {
      patchLine(key, { barcodeInput: val, barcodeStatus: 'not_found' });
    }
  };

  const removeLine = (key) => setLines(prev => prev.length > 1 ? prev.filter(l => l._key !== key) : prev);
  const addLine    = ()    => setLines(prev => [...prev, emptyLine()]);

  /**
   * Bring a newly added line into view and put the cursor in it.
   *
   * The bill grows downward inside a scrolling modal, so from roughly the
   * fourth line on, "Add line" appends a row below the fold and leaves the view
   * where it was. The row is there; it just cannot be seen, which reads as the
   * button having done nothing.
   */
  const rowsRef = useRef(null);
  const prevLineCount = useRef(lines.length);
  useEffect(() => {
    if (lines.length > prevLineCount.current) {
      const row = rowsRef.current?.lastElementChild;
      if (row) {
        const still = typeof window !== 'undefined'
          && window.matchMedia?.('(prefers-reduced-motion: reduce)').matches;
        row.scrollIntoView({ block: 'nearest', behavior: still ? 'auto' : 'smooth' });
        row.querySelector('input, select')?.focus();
      }
    }
    prevLineCount.current = lines.length;
  }, [lines.length]);

  // GST per line and for the bill, from the one shared rule
  // (purchaseGstBill). The server works the stock cost out again itself.
  const supplierGstin = suppliers.find((x) => x.id === header.supplier_id)?.gstin || '';
  const basis = serverReady ? pricesIncludeGst : undefined;
  const lineTax = (l) => computePurchaseLineTax({
    amount: parseFloat(l.total_amount) || 0, rate: gstOn ? l.tax_rate : null, business: business || {}, supplierGstin, inclusive: basis,
  });
  const billFor = (ls, withRoundOff = true) => buildPurchaseBill({
    lines: ls.map((l) => ({ amount: parseFloat(l.total_amount) || 0, rate: gstOn ? l.tax_rate : null })),
    business: business || {}, supplierGstin, pricesIncludeGst, roundOff: gstOn && withRoundOff ? roundOff : 0,
    serverReady, taxColumns: taxEnabled,
  });
  const shownLines = lines.filter((l) => l.linked_product_id && parseFloat(l.total_amount) > 0);
  const bill = useMemo(() => billFor(shownLines),
    // billFor reads these through closure
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [lines, supplierGstin, business, pricesIncludeGst, roundOff, gstOn, serverReady, taxEnabled]);
  const grandTotal = bill.billTotal;
  const roundOffMsg = gstOn && serverReady ? roundOffError(roundOff) : null;
  // What one unit will cost in stock, for every preview (cost-change dialog,
  // "last", margin warnings, price check, "keeps N%"): the server's ONE rule,
  // before GST only when the GST is claimed back, else the full amount paid.
  const costLine = (l) => previewStockLine(l, { gstOn, serverReady, business, supplierGstin, pricesIncludeGst });

  // ── Quick-create product ─────────────────────────────────────────────────────
  const handleQuickCreate = async (productData) => {
    setCreateLoading(true);
    const newProd = await onCreateProduct(productData);
    setCreateLoading(false);
    if (!newProd) return;
    // Auto-select new product in the triggering line
    updateLine(quickCreate.lineKey, {
      linked_product_id: newProd.id,
      barcodeStatus:     'found',
    });
    setQuickCreate(null);
  };

  // ── Price changes ────────────────────────────────────────────────────────────
  // null = not reviewing; an array = the review step is showing these.
  const [review, setReview] = useState(null);
  const [newPrices, setNewPrices] = useState({});

  // ── Submit ───────────────────────────────────────────────────────────────────
  const validLines = () =>
    lines.filter(l => l.linked_product_id && parseFloat(l.quantity) > 0 && parseFloat(l.total_amount) > 0);

  // ── Price check ──────────────────────────────────────────────────────────────
  // Lines far from what the item last cost: asked about once, before anything
  // else, because a wrong product looks exactly like a price change.
  const [priceFlags, setPriceFlags] = useState(null);

  const handleSubmit = (e) => {
    e.preventDefault();
    const asking = lines.findIndex((l) => l.barcodeStatus === 'several');
    if (asking >= 0) { alert(`Line ${asking + 1}: ${sharedCodeText(findByCode(catalog, lines[asking].barcodeInput).length)}`); return; }
    const badDate = dateProblem(header.date);
    if (badDate) { alert(badDate); return; }
    const valid = validLines();
    if (!valid.length) return;
    if (roundOffMsg || parts?.tooLow) return;
    const flagged = priceCheck(valid.filter(l => !kept.has(l._key)).map(l => ({ ...costLine(l), key: l._key })), purchases, products);
    if (flagged.length) { setPriceFlags(flagged); return; }
    proceed(valid);
  };

  const focusAmount = useFocusAfterDialog((key) => rowsRef.current?.querySelector(`[data-line-total="${key}"]`));
  const backToLine = () => {
    focusAmount(priceFlags?.[0]?.key);
    setPriceFlags(null);
  };

  const confirmPrices = () => {
    setPriceFlags(null);
    proceed(validLines());
  };

  const proceed = (valid) => {
    const changes = priceChanges(valid.filter(l => !kept.has(l._key)).map(costLine), products);
    if (changes.length) { setReview(changes); return; }
    save(valid, []);
  };

  const confirmReview = () => {
    const priceUpdates = (review || [])
      .map(c => ({ productId: c.productId, name: c.name, sellingPrice: parseFloat(newPrices[c.productId]) }))
      .filter(u => u.sellingPrice > 0 && Math.abs(u.sellingPrice - (review.find(c => c.productId === u.productId)?.sellingPrice || 0)) >= 0.005);
    for (const c of review || []) chosenPrices.current.delete(c.productId);
    save(validLines(), priceUpdates);
  };

  // What the next press sends, beside what is already out (kept).
  const plan = (valid, built = billFor(valid)) => {
    const before = valid.map(l => kept.get(l._key)).filter(Boolean).map(k => k.payload);
    const rest = valid.filter(l => !kept.has(l._key));
    // The round off is in one line only: not again if that line has gone out.
    const roundOffSent = before.some(p => Number(p.billGst?.p_round_off));
    return { before, rest, roundOffSent, toSend: begun ? billFor(rest, !roundOffSent) : built };
  };

  const saveState = useSaveStatus();
  const [onlyHere, setOnlyHere] = useState(false);   // some of the bill went into this computer's queue, not to the server
  const [sending, setSending] = useState(false);   // this bill is on its way; `loading` can be another's
  // One press at a time, and none once the bill is saved: the form closes a moment
  // later. Not `loading`: a second click can come before the screen has changed.
  const busy = useRef(false);
  useEffect(() => { if (saveState.status === 'idle') busy.current = false; }, [saveState.status]);
  const save = async (valid, chosen) => {
    if (busy.current) return;
    busy.current = true;
    saveState.start();
    let res;
    for (const u of chosen) chosenPrices.current.set(u.productId, u);
    const priceUpdates = [...chosenPrices.current.values()].filter(u => valid.some(l => l.linked_product_id === u.productId));
    const built = billFor(valid);
    shadowPurchase(business?.tenant_id, { lines: valid, gstOn, pricesIncludeGst, roundOff, serverReady }, built);
    const { before, rest, toSend, roundOffSent } = plan(valid, built);
    if (begun && !rest.length && built.roundOff && !roundOffSent) {
      alert('The round off is not recorded: it was on the item taken off, and the other items are already saved without it. To add it, open the bill and use Edit bill.');
    }
    setSending(true);
    try { res = await onSave({
      priceUpdates,
      header,
      kept: before,
      waiting: [...kept.values()].filter(k => k.queued).map(k => k.payload),
      items: [...valid.filter(l => kept.get(l._key)?.state === 'unsure').map(l => ({
        key: l._key, again: kept.get(l._key).payload, linked_product_id: l.linked_product_id, expiry_date: l.expiry_date || null,
      })), ...rest.map((l, i) => {
        const b = toSend.lines[i];
        // What the supplier is owed for this line: with GST once the server
        // has 20270163 (plus the round off on the one line carrying it), the
        // typed amount otherwise.
        const total = b.params.p_total_amount;
        let qty = parseFloat(l.quantity);
        // Bought by the alternate unit (e.g. packet): convert to the base unit
        // for storage.
        const prod = products.find(p => p.id === l.linked_product_id);
        const conv = Number(prod?.conversion_factor);
        if (l.buyUnit === 'ALT' && prod?.secondary_unit && conv > 0) {
          qty = qty * conv;
        }
        return {
          key:               l._key,
          linked_product_id: l.linked_product_id,
          quantity:          qty,
          // Informational: the server derives the stock cost itself.
          unit_price:        qty > 0 ? b.stockAmount / qty : (parseFloat(l.unit_price) || 0),
          total_amount:      total,
          expiry_date:       l.expiry_date || null,
          // Empty when tax is off or the line has no rate: saved as before.
          taxParams:         gstOn ? purchaseTaxParams(b.tax) : undefined,
          // p_prices_include_gst / p_round_off; usePurchases drops them
          // unless the server has 20270163.
          billGst:           serverReady ? {
            p_prices_include_gst: b.params.p_prices_include_gst,
            p_round_off: b.params.p_round_off,
          } : undefined,
        };
      })],
    }); } catch (e) { busy.current = false; saveState.fail(); throw e; } finally { setSending(false); }
    // One that waited here may have reached the server since.
    const next = new Map([...kept].map(([key, k]) => [key, k.queued && res?.arrived?.includes(k.payload.id) ? { ...k, queued: false } : k]));
    if (res?.lines) {
      for (const { key, state, payload, queued } of res.lines) {
        if (state === 'refused') next.delete(key); else next.set(key, { state, payload, queued });
      }
      // Paid after the lines were saved: theirs now, so no later press counts it as left.
      for (const [key, k] of next) next.set(key, { ...k, payload: addPaid(k.payload, res.paid) });
      setKept(next);
      setPricesWait(chosenPrices.current.size > 0);
      // Saved as paid in full: "Paid now" follows the bill, whose total may
      // still change. Typed again, it counts for the items that are left.
      if (!begun && next.size && !isCreditType(header.payment_type) && ![...next.values()].some(k => k.payload.paid_amount !== undefined)) {
        setHeader(h => ({ ...h, paid_now: '' }));
      }
      if (!res.ok) setReview(null);   // the lines say which are saved
    }
    setOnlyHere([...next.values()].some(k => k.queued));   // every line of the bill, not only this save's
    // Mirrors the real outcome only: handleSaveMultiPurchase reports ok.
    if (res?.ok) saveState.ok(); else { busy.current = false; saveState.fail(); }
  };

  // "+ Expiry" opens a line's date field; a set date shows as a chip.
  const [expiryOpen, setExpiryOpen] = useState(() => new Set());
  const openExpiry = (key) => setExpiryOpen((s0) => new Set(s0).add(key));
  const closeExpiry = (key) => setExpiryOpen((s0) => { const n = new Set(s0); n.delete(key); return n; });
  const fmtDay = (d) => {
    const [y, m, dd] = String(d || '').split('-').map(Number);
    if (!y) return d;
    return new Date(Date.UTC(y, m - 1, dd)).toLocaleDateString('en-IN', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'UTC' });
  };

  const supplierName = suppliers.find((x) => x.id === header.supplier_id)?.name || '';
  const productCount = lines.filter(l => l.linked_product_id).length;
  const left = lines.filter(l => l.linked_product_id && kept.get(l._key)?.state !== 'saved').length;
  const paidTyped = parseFloat(header.paid_now);
  // Once part of the bill is saved, every figure beside the button is the
  // books': what they say now, and what they will say after the next press.
  const parts = (() => {
    if (!begun) return null;
    const { before, rest, toSend } = plan(validLines());
    const fresh = billPayloads({ header, kept: before, newId: () => '', items: rest.map((_, i) => ({ total_amount: toSend.lines[i].params.p_total_amount })) });
    const now = billMoney([...kept.values()].filter(k => k.state === 'saved').map(k => k.payload));
    const after = billMoney([...before, ...fresh]);
    // An item that is sent only now may still end up waiting here: the page says so after the press.
    const { amount, recorded } = restOfPaidNow([...before, ...fresh], header, { waited: [...kept.values()].some(k => k.queued), desktop: isElectron() });
    const record = recorded ? amount : 0;
    const paid = Math.round((after.paid + record) * 100) / 100;
    return {
      now, record, notRecorded: recorded ? 0 : amount, total: after.total, paid, owed: Math.round((after.total - paid) * 100) / 100,
      unsure: before.length - [...kept.values()].filter(k => k.state === 'saved').length,
      // Less paid than the cash items left cost: all of them go as credit, and
      // the server keeps cash and credit items on separate bills.
      apart: !isCreditType(header.payment_type) && fresh.some(p => isCreditType(p.payment_type)) && before.some(p => !isCreditType(p.payment_type))
        ? { items: fresh.length, ...billMoney(fresh), joins: before.some(p => isCreditType(p.payment_type)) } : null,
      tooLow: paidTyped >= 0 && paidTyped < billMoney(before).paid - 0.005 ? billMoney(before).paid : 0,
    };
  })();
  const savedCount = [...kept.values()].length;
  const mayLeave = useLeaveGuard(sending
    ? 'This purchase is still being saved. It goes on if you leave, and you are told how it ended. If an item is refused, what you typed here is gone.\n\nLeave this page?'
    : begun
    ? `${savedCount} item${savedCount === 1 ? '' : 's'} of this bill ${savedCount === 1 ? 'is' : 'are'} saved and will stay on the Purchases list. Anything else on this page is lost if you leave: items not saved yet, and a payment not recorded yet. To add them later, open the bill and use Edit bill.\n\nLeave this page?`
    : null, 'new-purchase');
  const PAY_OPTIONS = [
    { value: 'CASH', title: 'Cash', hint: 'Paid now, from the cash drawer', icon: Banknote },
    { value: 'CREDIT', title: 'Credit', hint: 'Pay the supplier later', icon: Clock },
    { value: 'BANK', title: 'Bank or UPI', hint: 'Transfer, UPI or cheque', icon: Landmark },
  ];
  const card = 'rounded-[14px] border border-line bg-surface px-5 py-[18px]';
  const stepNo = (n, small) => (
    <span className={`mr-2 inline-grid shrink-0 place-items-center rounded-full bg-ink font-tight font-semibold text-white ${small ? 'h-5 w-5 text-[11px]' : 'h-[22px] w-[22px] text-[12px]'}`}>{n}</span>
  );
  const sub = 'mt-1 block pl-0.5 text-[11.5px] leading-[1.35] text-mute';
  const GRID = gstOn
    ? 'grid grid-cols-[118px_minmax(0,1fr)_74px_96px_84px_104px_22px] gap-1.5'
    : 'grid grid-cols-[118px_minmax(0,1fr)_74px_106px_94px_22px] gap-1.5';
  const supplierRow = suppliers.find((x) => x.id === header.supplier_id) || null;

  return (
    <>
      <div className="m-rise mb-[18px] flex flex-wrap items-center gap-3.5" style={{ '--i': 0 }}>
        {onBack && (
          <button type="button" onClick={() => { if (mayLeave()) onBack(); }}
            className="m-press inline-flex items-center gap-1.5 font-tight text-[13px] font-semibold text-body hover:text-ink">
            <ArrowLeft size={15} /> Bills
          </button>
        )}
        <h3 className="font-tight text-[20px] font-semibold tracking-[-0.02em]">New Purchase</h3>
        <span className="text-[12px] text-mute">{begun ? 'Part of this bill is saved' : 'One supplier, many products, one bill'}</span>
      </div>
      {savedCopy && <SavedGstSettingsNote />}
      {!gstFieldsShown(business) && <NoGstShopBanner business={business} />}

      <form onSubmit={handleSubmit} className="grid items-start gap-5 lg:grid-cols-[minmax(0,1fr)_284px]">
        <div className="min-w-0">
          {/* ── 1 Details ───────────────────────────────────────────────── */}
          <div className={`${card} m-rise`} style={{ '--i': 1 }}>
            <h3 className="flex items-center font-tight text-[15px] font-semibold">{stepNo(1)}Details</h3>
            <fieldset disabled={begun} className="mt-3.5 grid min-w-0 grid-cols-1 gap-3 sm:grid-cols-[1.3fr_1fr_1fr]">
              <div>
                <label htmlFor="pf-supplier" className={lbl}>Supplier <span aria-hidden="true">*</span></label>
                <select id="pf-supplier" required aria-required="true" className={field}
                  value={header.supplier_id} onChange={e => setHeader(h => ({ ...h, supplier_id: e.target.value }))}>
                  <option value="">Select supplier...</option>
                  {suppliers.map(s0 => <option key={s0.id} value={s0.id}>{s0.name}</option>)}
                </select>
                {gstOn && supplierRow && (
                  <SupplierGstinLine supplier={supplierRow} business={business} onSave={onSaveSupplierGstin} />
                )}
              </div>
              <div>
                <label htmlFor="pf-billno" className={lbl}>Supplier bill no.</label>
                <input id="pf-billno" type="text" className={field}
                  placeholder="Supplier's invoice no." value={header.bill_no}
                  onChange={e => setHeader(h => ({ ...h, bill_no: e.target.value }))} />
                <span className={hint}>As printed. Used to match GSTR-2B</span>
              </div>
              <div>
                <label htmlFor="pf-date" className={lbl}>Bill date <span aria-hidden="true">*</span></label>
                <input id="pf-date" required type="date" className={field} {...dateBounds()}
                  value={header.date} onChange={e => setHeader(h => ({ ...h, date: e.target.value }))} />
              </div>
              <div>
                <label htmlFor="pf-warehouse" className={lbl}>Receive into</label>
                <select id="pf-warehouse" className={field}
                  value={header.location_id}
                  onChange={e => setHeader(h => ({ ...h, location_id: e.target.value }))}>
                  <option value="">Auto, main warehouse</option>
                  {warehouses.map(w => <option key={w.id} value={w.id}>{w.name}</option>)}
                </select>
              </div>
              {gstOn && serverReady && (
                <div className="sm:col-span-2">
                  <PricesBasisToggle value={pricesIncludeGst} onChange={setPricesIncludeGst} />
                </div>
              )}
              <div className={gstOn && serverReady ? 'sm:col-span-3' : 'sm:col-span-2'}>
                <label htmlFor="pf-notes" className={lbl}>Notes</label>
                <input id="pf-notes" type="text" className={field}
                  placeholder="Remarks" aria-label="Notes" value={header.notes}
                  onChange={e => setHeader(h => ({ ...h, notes: e.target.value }))} />
              </div>
            </fieldset>
            {begun && <p className="mt-2.5 text-[12px] text-mute">Part of this bill is saved, so these details stay as they are.</p>}
          </div>

          {/* ── 2 Items ─────────────────────────────────────────────────── */}
          <div className={`${card} m-rise mt-4`} style={{ '--i': 2 }}>
            <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
              <h3 className="flex items-center font-tight text-[15px] font-semibold">{stepNo(2)}Items</h3>
              {/* Price each and Line total fill each other in. Watching a field
                  you did not touch change its own value is alarming if nobody
                  said it would. */}
              <span className="text-[12px] text-mute">Enter either price each or line total; the other is worked out from the quantity.</span>
            </div>

            <div className="overflow-x-auto">
              <div className="min-w-[620px]">
                <div className={`${GRID} mt-1.5 border-b border-line pb-2 pt-3`}>
                  {LINE_COLUMNS.filter(c => c.key !== 'expiry' && (gstOn || c.key !== 'gst')).map(c => (
                    <span key={c.key} className={`font-tight text-[12px] font-semibold text-mute ${['qty', 'price', 'total'].includes(c.key) ? 'text-right' : ''}`}>
                      {c.label}{c.key === 'gst' && <NewBadge />}
                    </span>
                  ))}
                </div>

                <div ref={rowsRef}>
                  {lines.map((line, idx) => {
                    const product = products.find(p => p.id === line.linked_product_id);
                    // Per base unit, so a packet price is not compared with a piece cost.
                    const unitCost = product ? lineUnitCost(costLine(line), product) : null;
                    const costPct = unitCost !== null && product?.costPrice > 0
                      ? ((unitCost - product.costPrice) / product.costPrice) * 100 : null;
                    const alt = line.buyUnit === 'ALT';
                    const hasAlt = product?.secondary_unit && Number(product.conversion_factor) > 0;
                    const showExpiry = expiryOpen.has(line._key);
                    const last = idx === lines.length - 1;

                    const done = kept.get(line._key)?.state;
                    return (
                      <fieldset key={line._key} disabled={!!done} className={`${GRID} min-w-0 items-start py-2.5 ${last ? '' : 'border-b border-sep'}`}>

                        {/* Barcode */}
                        <div>
                          <input
                            type="text"
                            className={`${fieldSm} !px-2 text-[12px] tracking-[-0.01em] ${
                              line.barcodeStatus === 'found' ? '!bg-[#F3FBF6] !shadow-[inset_0_0_0_1px_#A7DDB9]'
                                : line.barcodeStatus === 'not_found' ? '!bg-[#FEF6F6] !shadow-[inset_0_0_0_1px_#F5C2C2]' : ''}`}
                            placeholder="Scan or type"
                            aria-label="Barcode"
                            value={line.barcodeInput}
                            onChange={e => patchLine(line._key, { barcodeInput: e.target.value, barcodeStatus: null })}
                            onKeyDown={e => { if (e.key === 'Enter') { e.preventDefault(); handleBarcodeSearch(line._key, line.barcodeInput); } }}
                            onBlur={e => handleBarcodeSearch(line._key, e.target.value)}
                          />
                          {line.barcodeStatus === 'found' && <span className={`${sub} font-semibold !text-good-text`}>Matched</span>}
                          {line.barcodeStatus === 'not_found' && (
                            <>
                              <span className={`${sub} font-semibold !text-bad-text`}>Not found</span>
                              <button type="button" onClick={() => setQuickCreate({ lineKey: line._key, barcode: line.barcodeInput })}
                                className="pl-0.5 font-tight text-[11.5px] font-semibold text-amber-text hover:underline underline-offset-2">
                                Create product
                              </button>
                            </>
                          )}
                        </div>

                        {/* Product */}
                        <div className="min-w-0">
                          <ProductPicker
                            products={products}
                            value={line.linked_product_id}
                            onSelect={(id) => {
                              const prod = products.find(p => p.id === id);
                              updateLine(line._key, {
                                linked_product_id: id,
                                barcodeInput:      prod?.barcode || prod?.sku || line.barcodeInput,
                                barcodeStatus:     id ? 'found' : null,
                              });
                            }}
                            onCreateNew={(name) => setQuickCreate({ lineKey: line._key, barcode: '', name })}
                          />
                          {line.barcodeStatus === 'several' && (
                            <SharedCode hits={findByCode(catalog, line.barcodeInput)}
                              onChoose={(id) => updateLine(line._key, { linked_product_id: id, barcodeStatus: 'found' })} />
                          )}
                          {done && (
                            <span data-testid="line-state" className={`${sub} font-semibold ${done === 'saved' && !kept.get(line._key)?.queued ? '!text-good-text' : '!text-amber-text'}`}>
                              {done === 'saved' ? (kept.get(line._key)?.queued ? KEPT_HERE : 'Saved') : 'Not confirmed. Press Save again'}
                            </span>
                          )}
                          {(product || line.expiry_date || showExpiry) && (
                            <span className={sub}>
                              {product && <>Stock {product.stock ?? 0}{product.costPrice > 0 && ` · last ₹${product.costPrice}`}</>}
                              {/* Expiry (optional): stamped on this line's batch after it saves. */}
                              {done ? (line.expiry_date && <>{product && ' · '}Expires {fmtDay(line.expiry_date)}</>) : line.expiry_date && !showExpiry ? (
                                <>{product && ' · '}
                                  <span className="inline-flex items-center gap-1 rounded-pill bg-well py-px pl-[7px] pr-1 font-tight text-[11px] font-semibold text-ink-2">
                                    <button type="button" onClick={() => openExpiry(line._key)} title="Change the expiry date">Expires {fmtDay(line.expiry_date)}</button>
                                    <button type="button" aria-label="Remove the expiry date" onClick={() => updateLine(line._key, { expiry_date: '' })}><X size={10} /></button>
                                  </span>
                                </>
                              ) : !showExpiry && (
                                <>{product && ' · '}<button type="button" onClick={() => openExpiry(line._key)}
                                  className="font-tight text-[11.5px] font-semibold text-amber-text hover:underline underline-offset-2">+ Expiry</button></>
                              )}
                            </span>
                          )}
                          {!done && !product && !line.expiry_date && !showExpiry && (
                            <button type="button" onClick={() => openExpiry(line._key)}
                              className="mt-1 pl-0.5 font-tight text-[11.5px] font-semibold text-amber-text hover:underline underline-offset-2">+ Expiry</button>
                          )}
                          {showExpiry && (
                            <input type="date" aria-label="Expiry date (optional)" title="Leave blank unless this stock expires"
                              className={`${fieldSm} mt-1 !h-8 !w-[150px] text-[12px]`} autoFocus
                              value={line.expiry_date}
                              onChange={e => updateLine(line._key, { expiry_date: e.target.value })}
                              onBlur={() => closeExpiry(line._key)} />
                          )}
                          {unitCost !== null && product?.sellingPrice > 0 && unitCost > product.sellingPrice && (
                            <span className={`${sub} !mt-px font-semibold !text-bad-text`}>Above sell price ₹{product.sellingPrice}</span>
                          )}
                        </div>

                        {/* Qty + optional buy-by-alternate-unit toggle */}
                        <div>
                          <input required type="number" min="0" placeholder="0" className={`${fieldSm} text-right`}
                            aria-label="Quantity"
                            value={line.quantity}
                            onChange={e => updateLine(line._key, { quantity: e.target.value })} />
                          {product && (hasAlt ? (() => {
                            const conv = Number(product.conversion_factor);
                            const q = parseFloat(line.quantity);
                            return (
                              <span className={`${sub} !pr-0.5 text-right whitespace-nowrap`}>
                                <button type="button" title={`Switch to ${alt ? product.unit : product.secondary_unit}`}
                                  onClick={() => updateLine(line._key, { buyUnit: alt ? 'BASE' : 'ALT' })}
                                  className={`rounded-pill px-[7px] py-px font-tight text-[11px] font-semibold ${alt ? 'bg-amber-soft text-amber-text' : 'bg-well text-ink-2'}`}>
                                  {alt ? product.secondary_unit : product.unit}
                                </button>
                                {alt && q > 0 && <> = {(q * conv).toLocaleString()} {product.unit}</>}
                              </span>
                            );
                          })() : (
                            <span className={`${sub} !pr-0.5 text-right`}>{product.unit}</span>
                          ))}
                        </div>

                        {/* Price each */}
                        <div>
                          <input type="number" min="0" step="0.01" placeholder="0.00" className={`${fieldSm} text-right`}
                            aria-label="Price each"
                            title="Type this or the line total — the other is worked out for you"
                            value={line.unit_price}
                            onChange={e => updateLine(line._key, { unit_price: e.target.value })} />
                          {product?.secondary_unit && alt && (
                            <span className={`${sub} !pr-0.5 text-right whitespace-nowrap`}>per {product.secondary_unit}</span>
                          )}
                          {costPct !== null && Math.abs(unitCost - product.costPrice) >= 0.005 && (
                            <span data-testid="line-cost-change"
                              className={`${sub} !pr-0.5 text-right whitespace-nowrap font-semibold ${costPct > 0 ? '!text-bad-text' : '!text-good-text'}`}>
                              {costPct > 0 ? '▲' : '▼'} {Math.abs(costPct).toFixed(1)}% vs ₹{product.costPrice}
                            </span>
                          )}
                        </div>

                        {/* GST %: from the product, changed to match the paper bill */}
                        {gstOn && (
                          <div>
                            <GstRateSelect value={line.tax_rate}
                              fromProduct={!line.taxTouched && line.tax_rate !== '' && line.tax_rate === rateText(product)}
                              onChange={(v) => updateLine(line._key, { tax_rate: v, taxTouched: true })} />
                          </div>
                        )}

                        {/* Line total, and its GST */}
                        <div>
                          <input required type="number" min="0" step="0.01" placeholder="0.00" className={`${fieldSm} text-right`}
                            aria-label="Line total" data-line-total={line._key}
                            title="Type this or the price each — the other is worked out for you"
                            value={line.total_amount}
                            onChange={e => updateLine(line._key, { total_amount: e.target.value })} />
                          {gstOn && parseFloat(line.total_amount) > 0 && (() => {
                            const t = lineTax(line);
                            return (
                              <span data-testid="line-gst" className={`${sub} !mt-px !pr-0.5 text-right whitespace-nowrap tabular-nums ${t.recorded ? '' : '!text-amber-text'}`}
                                title={t.recorded ? (t.interstate ? `IGST ${inr(t.igst)}` : `CGST ${inr(t.cgst)} + SGST ${inr(t.sgst)}`) : undefined}>
                                {lineCaption(t)}
                              </span>
                            );
                          })()}
                        </div>

                        {/* Remove */}
                        <button type="button" onClick={() => removeLine(line._key)} disabled={lines.length === 1}
                          aria-label="Remove this line"
                          className="m-press grid h-[34px] place-items-center rounded-lg text-mute hover:text-bad-text disabled:opacity-30">
                          <Trash2 size={14} />
                        </button>
                      </fieldset>
                    );
                  })}
                </div>
              </div>
            </div>

            <div className="flex items-center justify-between pt-3">
              <button type="button" onClick={addLine}
                className="inline-flex items-center gap-1.5 font-tight text-[13px] font-semibold text-amber-text hover:underline underline-offset-2">
                <Plus size={14} /> Add another product
              </button>
              <span className="text-[12px] text-mute">Empty lines are left out when saving</span>
            </div>
          </div>
        </div>

        {/* ── Total and payment ─────────────────────────────────────────── */}
        <aside className={`${card} m-rise lg:sticky lg:top-3`} style={{ '--i': 2 }}>
          <Eyebrow>{gstOn ? 'Bill total, with GST' : 'Bill total'}</Eyebrow>
          <div className="mb-0.5 mt-1.5 font-tight text-[32px] font-semibold leading-[1.05] tracking-[-0.03em] tabular-nums">
            <RollingNumber text={`₹${(parts ? parts.total : grandTotal).toLocaleString('en-IN', { minimumFractionDigits: 2 })}`} />
          </div>
          <span className="text-[12px] text-mute">
            {productCount} product{productCount === 1 ? '' : 's'}{supplierName ? ` from ${supplierName}` : ''}
          </span>

          {gstOn && (
            <fieldset disabled={begun} className="min-w-0">
              <GstCheckBlock bill={bill} supplierHasGstin={!!bill.supplier.valid}
                roundOff={serverReady ? roundOff : null} onRoundOff={setRoundOff} roundOffMsg={roundOffMsg} />
            </fieldset>
          )}

          <div className="mb-2 mt-[18px] flex items-center font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">{stepNo(3, true)}Payment</div>
          <fieldset disabled={begun} className="min-w-0">
          <div role="radiogroup" aria-label="Payment type" className="flex flex-col gap-1.5">
            {PAY_OPTIONS.map((o) => {
              const on = header.payment_type === o.value;
              return (
                <button key={o.value} type="button" role="radio" aria-checked={on} data-card
                  onClick={() => setHeader(h => ({ ...h, payment_type: o.value }))}
                  className={`m-press flex items-center gap-[11px] rounded-xl px-3 py-2.5 text-left ${on ? 'shadow-[inset_0_0_0_2px_var(--color-ink)]' : 'shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile'}`}>
                  <i className={`grid h-[18px] w-[18px] shrink-0 place-items-center rounded-full ${on ? 'shadow-[inset_0_0_0_5px_var(--color-ink)]' : 'shadow-[inset_0_0_0_1.5px_#CFCFCD]'}`} />
                  <span className="min-w-0">
                    <b className="block font-tight text-[13.5px] font-semibold">{o.title}</b>
                    <small className="block text-[12px] leading-snug text-mute">{o.hint}</small>
                  </span>
                  <o.icon size={18} strokeWidth={1.8} className="ml-auto shrink-0 text-ink-2" />
                </button>
              );
            })}
          </div>
          </fieldset>

          {/* Part payment. A bill is often settled with some cash now and the
              rest on credit, which the payment types alone cannot say. */}
          <label htmlFor="pf-paidnow" className={`${lbl} mt-3.5`}>{begun ? 'Paid now, for the whole bill' : 'Paid now, optional'}</label>
          <input id="pf-paidnow" aria-label="Amount paid now" type="number" step="0.01" min="0"
            className={field}
            placeholder={header.payment_type === 'CREDIT' ? 'Nothing paid yet' : (parts ? parts.total : grandTotal).toFixed(2)}
            value={header.paid_now}
            onChange={e => setHeader(h => ({ ...h, paid_now: e.target.value }))} />

          {parts && (
            <div className="mt-3.5 rounded-xl bg-tile px-3.5 py-3">
              <MoneyRows testId="in-books" title="Saved so far" {...parts.now} />
              {(left > 0 || parts.record > 0) && <MoneyRows testId="after-save" title="After you press the button" {...parts} />}
              {parts.unsure > 0 && <p className={sub}>{parts.unsure} item{parts.unsure === 1 ? ' is' : 's are'} not confirmed, so not in "Saved so far".</p>}
              {parts.tooLow > 0 && <p role="alert" className={`${sub} font-semibold !text-bad-text`}>{inr(parts.tooLow)} of this bill is already paid. Type that or more.</p>}
              {!parts.tooLow && !parts.notRecorded && paidTyped > parts.total + 0.005 && <p className={sub}>The bill is {inr(parts.total)}, so that is all that is recorded as paid.</p>}
              {parts.notRecorded > 0 && <p data-testid="not-recorded" className={`${sub} font-semibold !text-amber-text`}>{inr(parts.notRecorded)} of "Paid now" will not be recorded: an item of this bill was kept on this computer. When the bill is on the server, open it and record the payment there.</p>}
              {parts.apart && !parts.tooLow && <p className={`${sub} font-semibold !text-amber-text`}>{parts.apart.items === 1 ? 'The item left is' : `The ${parts.apart.items} items left are`} saved {parts.apart.joins ? 'on the credit bill' : 'as a separate credit bill'}: {inr(parts.apart.total)}, paid {inr(parts.apart.paid)}{parts.apart.owed > 0 && `, owed ${inr(parts.apart.owed)}`}.</p>}
            </div>
          )}

          {!parts && (!gstOn || paidTyped > 0) && <div className="mt-3.5 rounded-xl bg-tile px-3.5 py-3">
            {!gstOn && (
              <div className="flex justify-between py-[3px] text-[13px] text-body">
                <span>Grand total</span><span className="font-tight font-medium tabular-nums text-ink-2">{inr(grandTotal)}</span>
              </div>
            )}
            {paidTyped > 0 && grandTotal > 0 && (() => {
              const due = Math.max(0, grandTotal - paidTyped);
              return (
                <>
                  <div className="flex justify-between py-[3px] text-[13px] text-body">
                    <span>Paid now</span><span className="font-tight font-medium tabular-nums text-good-text">{inr(paidTyped)}</span>
                  </div>
                  {due > 0.005
                    ? <div className="mt-1.5 flex justify-between border-t border-line pt-[9px] font-tight text-[14px] font-semibold text-amber-text">
                        <span>Pending to supplier</span><span className="tabular-nums">{inr(due)}</span>
                      </div>
                    : <div className="mt-1.5 border-t border-line pt-[9px] font-tight text-[13px] font-semibold text-good-text">Paid in full</div>}
                </>
              );
            })()}
          </div>}

          <SaveButton
            type="submit"
            variant="amber"
            size="lg"
            status={saveState.status}
            savedLabel={onlyHere ? KEPT_HERE : undefined}
            waiting={onlyHere}
            idleLabel={begun
              ? (left ? `Save again · ${left} item${left !== 1 ? 's' : ''} left`
                : parts.record > 0 ? `Record ${inr(parts.record)} paid and close`
                : parts.notRecorded > 0 ? `Close. ${inr(parts.notRecorded)} paid not recorded`
                  : pricesWait ? 'Set the new selling prices and close' : 'Close. Every item is saved')
              : `Save ${productCount} item${productCount !== 1 ? 's' : ''}${grandTotal > 0 ? ` · ${billTotalLabel(grandTotal)}` : ''}`}
            disabled={loading || !!roundOffMsg || !!parts?.tooLow || !header.supplier_id || lines.every(l => !l.linked_product_id)}
            className="mt-4 w-full font-tight !font-semibold !text-[14px]"
          />
          {loading && !sending && <p role="status" className={`${sub} mt-2 text-center`}>The purchase you left is still being saved. You can save this one after that.</p>}
        </aside>
      </form>

      {review && (
        <PriceChangeReview
          changes={review}
          prices={newPrices}
          setPrice={(id, v) => setNewPrices(p => ({ ...p, [id]: v }))}
          onBack={() => setReview(null)}
          onConfirm={confirmReview}
          loading={loading || saveState.status === 'saving'}
          saved={saveState.status === 'saved' && (onlyHere ? KEPT_HERE : 'Saved')}
          total={grandTotal}
        />
      )}

      {priceFlags && (
        <PriceCheckDialog flagged={priceFlags} onChange={backToLine} onConfirm={confirmPrices} saving={loading} />
      )}

      {/* Quick-create product */}
      {quickCreate && (
        <QuickCreateProductModal
          barcode={quickCreate.barcode}
          initialName={quickCreate.name}
          loading={createLoading}
          onSave={handleQuickCreate}
          onCancel={() => setQuickCreate(null)}
        />
      )}
    </>
  );
};

export default MultiPurchaseForm;
