import React, { useState, useMemo, useEffect, useRef, useCallback } from 'react';
import { readPosStore, writePosStore, onPosStoreChange } from '../../../lib/posStore';
import { scaleLabelOf, quantityFrom } from '../../../lib/scaleBarcode';
import { buildCatalogIndex, findByCode, findByPlu } from '../../../lib/pos/catalog';
import { cameraScanSupported } from '../../../lib/pos/cameraScan';
import ScanSheet from '../../../components/pos/ScanSheet';
import { qtyStepButton, clampQty, formatQty, formatQtyWithUnit, exceedsStock } from '../../../lib/units';
import { checkoutMoney } from '../lib/checkoutMoney';
import { saleFailureMessage, saleIdForAttempt, saleSignature } from '../lib/saleSaveOutcome';
import { formatCurrency, generateRef, todayISOInAppTZ } from '../../../lib/utils';
import { tierPrice } from '../../../lib/priceResolver';
import { isInterstateSupply } from '../../../lib/gstEngine';
import { useAccounts } from '../../../hooks/useAccounts';
import { supabase } from '../../../lib/supabase';
import { useNotifications } from '../../../context/NotificationContext';
import { useAuth } from '../../../context/AuthContext';
import { useOffline } from '../../../context/OfflineContext';
import { newReference } from '../../../lib/errorCodes';
import { logCodedError } from '../../../lib/errorLogger';
import CashBillPrint from './CashBillPrint';
import { slipSnapshot } from '../lib/slipSnapshot';
import { stockShortfalls } from '../lib/stockPreflight';
import { useSaveStatus } from '../../../components/motion/SaveButton';
import { reorderLevel } from '../../../lib/stockLevels';
import { markUnsaved } from '../../../lib/unsavedWork';
import { useFillHeight } from '../../../hooks/useFillHeight';
import { computePosTotals, totalsRows, totalsNote } from '../lib/posTotals';
import { shadowBillTotals } from '../../../lib/rustcore/shadow';
import { useCoreDrive } from '../../../lib/rustcore/useCoreDrive';
import { resolvePaid, owedAfterBill, toAccount, amountChips } from '../lib/posPayment';
import { posKeyAction, isPrintableKey } from '../lib/posKeys';
import { posSaveFailure } from '../lib/posSaveFailure';
import { paymentsOnEdit } from '../lib/paymentsOnEdit';
import ModifierSheet from './pos/ModifierSheet';
import OutstandingPromptModal from './pos/OutstandingPromptModal';
import ClientPicker from './pos/ClientPicker';
import ItemPane from './pos/ItemPane';
import { useHoldReportLauncher } from '../../../lib/reportLauncher';
import BillPane from './pos/BillPane';
import PaymentPane from './pos/PaymentPane';
import SavedPane from './pos/SavedPane';

/**
 * The register (desktop POS redesign, approved 8 Dec 2026).
 *
 * One screen, two panes. The right pane is the bill, always. The left pane is
 * the step: items -> payment -> saved. There is no full-page checkout and no
 * receipt screen after a sale: the saved step offers Print / New sale, and the
 * next bill is already open on the right.
 *
 * The money is worked out once (lib/posTotals, lib/posPayment) and the same
 * figures go to the totals panel and to the save. process_sale and its payload
 * are unchanged. The keys are one map (lib/posKeys): F2 search, F3 client,
 * F6 discount, F8 hold, F10 payment, Alt+1..4 method, Enter, Esc, arrows.
 * No plain letter or digit is a shortcut, so a scanner gun keeps typing into
 * the search box, from wherever the focus happens to be.
 */
const InvoiceBuilder = ({ products, inventoryBalances = [], clients, onPlaceSale, currentTenantId, taxMode = 'EXCLUSIVE', businessProfile = null, topSellingIds = [], stores = [],
  // Table POS (restaurant) — bind this builder to a table's running tab.
  initialCart = null, initialClientId = null, onCartChange = null, tableLabel = null, onSendKOT = null, businessType = null,
  // Weighing-scale labels. A capability pack, passed in like businessType so
  // this component keeps taking its vertical context from its caller rather
  // than reaching for the tenant itself.
  scaleOn = false,
  editId = null, editMeta = null, onEditDone = null, onRecordPayment = null, unsurePayment = null, onCheckPayment = null,
  // Layout only: tells the page when the payment step opens and closes.
  onCheckoutChange = null,
  // Saved step: open the bill in History, or make the GST invoice from it.
  onOpenSale = null, onMakeInvoice = null }) => {
  const noGst = taxMode === 'NONE'; // not filing GST — no tax split, price is final
  // Restaurant dishes aren't unit-stocked at the POS (recipe deduction is R5),
  // so don't gate adding a dish on warehouse stock.
  const isRestoPOS = businessType === 'RESTAURANT';
  // Services + restaurant sell from a catalog without unit stock.
  const noStockGate = isRestoPOS || businessType === 'SERVICES';
  const { addNotification } = useNotifications();
  const { isOwner } = useAuth();
  const { online = true } = useOffline() || {};
  const [cart, setCart] = useState(() => (Array.isArray(initialCart) ? initialCart : []));
  // A cart with items is work a reload would throw away: the update watcher
  // waits while it is there (lib/unsavedWork.js, lib/swUpdate.js).
  useEffect(() => { markUnsaved('pos-cart', cart.length > 0); }, [cart.length]);
  useEffect(() => () => markUnsaved('pos-cart', false), []);
  // Bound to a table tab → persist cart changes back to the open tab.
  useEffect(() => {
    if (onCartChange) onCartChange(cart);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [cart]);
  const [searchTerm, setSearchTerm] = useState('');
  // initialClientId: the client an estimate or order handed over with its items.
  const [selectedClientId, setSelectedClientId] = useState(() => initialClientId || 'WALKIN');
  const [outstandingPrompt, setOutstandingPrompt] = useState(null); // opened from the saved step's row
  const [printSale, setPrintSale] = useState(null); // slip being printed (Print receipt / Ctrl+P)

  // ── The step on the left ──────────────────────────────────────────────
  // items: search and add · payment: take the money · saved: the bill went in
  const [stage, setStage] = useState('items');
  // Layout only: the page holds back an update reload while paying.
  useEffect(() => {
    onCheckoutChange?.(stage === 'payment');
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [stage]);
  useEffect(() => () => onCheckoutChange?.(false), []); // eslint-disable-line react-hooks/exhaustive-deps
  const [selectedUid, setSelectedUid] = useState(null); // the bill line whose price and keys are open
  const [cursor, setCursor] = useState(-1);             // keyboard row in the item list
  const [cursorLive, setCursorLive] = useState(false);  // the arrows moved it (Enter adds that row)
  const [discountOpen, setDiscountOpen] = useState(false);
  const [clientOpen, setClientOpen] = useState(false);
  const [failure, setFailure] = useState(null);         // the error card (posSaveFailure)
  const [failureRef, setFailureRef] = useState('');
  const [lastSaved, setLastSaved] = useState(null);     // what the saved step shows

  const [paymentMethod, setPaymentMethod] = useState('CASH');
  const [paymentAccountId, setPaymentAccountId] = useState(null); // specific account from dynamic button

  // Cash & Bank accounts — money received at checkout posts to one of these.
  const { accounts = [] } = useAccounts(currentTenantId);
  // Type-based payment groups — one tile per type, sub-selector for multiple accounts.
  const typeGroups = useMemo(() => {
    const live = accounts.filter(a => !a.deleted_at && a.type !== 'LOAN');
    return ['CASH', 'UPI', 'BANK', 'CARD']
      .map(t => {
        const accs = live.filter(a => a.type === t);
        if (!accs.length) return null;
        const defaultAcc = accs.find(a => a.is_default) || accs[0];
        return { type: t, accs, defaultAcc };
      })
      .filter(Boolean);
  }, [accounts]);

  // Edit mode — prefill client + payment + paid amount from the sale being
  // edited so the saved status reflects reality. Without this, a blank
  // "amount received" + CASH defaults to fully-paid, so a Paid sale could
  // never be edited down to Pending. Prefilling lets the cashier lower it.
  useEffect(() => {
    if (!editId || !editMeta) return;
    setSelectedClientId(editMeta.clientId || 'WALKIN');
    setPaymentMethod(editMeta.paymentMethod || 'CASH');
    const paid = Number(editMeta.paidAmount ?? 0);
    const tot  = Number(editMeta.totalAmount ?? 0);
    // Blank == full for non-credit sales; show the real paid figure otherwise
    // (0 when fully on credit) so the status round-trips correctly.
    if ((editMeta.paymentMethod || 'CASH') !== 'CREDIT' && paid >= tot && tot > 0) {
      setAmountReceived('');
    } else {
      setAmountReceived(String(paid));
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [editId]);
  const [categoryFilter, setCategoryFilter] = useState('ALL');
  // Store the sale is rung at (multi-store). Persisted per device; the side
  // menu's shop card can change it too (lib/posStore), so listen for that.
  const [storeId, setStoreId] = useState(() => readPosStore());
  useEffect(() => {
    if (stores.length && !stores.some(s => s.id === storeId)) setStoreId(stores[0].id);
  }, [stores]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => {
    if (storeId && storeId !== readPosStore()) writePosStore(storeId);
  }, [storeId]);
  useEffect(() => onPosStoreChange((id) => { if (id) setStoreId(id); }), []);
  // Cashier-entered "Amount Received". Empty = method default (full pay
  // for CASH/UPI/BANK, 0 for CREDIT). > total → Change due. < total
  // with registered client → Balance to outstanding ledger.
  const [amountReceived, setAmountReceived] = useState('');
  // Order-level discount (flat amount). Subtracted from the gross total.
  const [discount, setDiscount] = useState('');
  // Edit mode: the bill's own order discount is loaded with it. Without this
  // an edit saved the bill with no discount (the field started blank) and
  // the client then wrote 0 over sales.discount. The total and GST are then
  // worked out again by today's rule and saved with its flag, so the stored
  // total, discount and gst_after_discount always match each other.
  useEffect(() => {
    if (!editId || !editMeta) return;
    const d = Number(editMeta.discount ?? 0);
    setDiscount(d > 0 ? String(d) : '');
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [editId]);
  const [serviceChargePct, setServiceChargePct] = useState(0); // restaurant service charge %
  const [splitN, setSplitN] = useState(1); // split bill N ways (display aid)
  // Parked/held sales — persisted per device so a half-rung sale survives.
  const [parked, setParked] = useState(() => {
    try { return JSON.parse(localStorage.getItem('pos_parked') || '[]'); } catch { return []; }
  });
  const persistParked = (list) => {
    setParked(list);
    try { localStorage.setItem('pos_parked', JSON.stringify(list)); } catch { /* ignore */ }
  };
  const [fulfillmentType, setFulfillmentType] = useState('PICKUP'); // PICKUP | DELIVERY
  const [deliveryDetails, setDeliveryDetails] = useState({
    address: '', zone: '', date: '', notes: '', fee: '',
  });
  const [isSubmitting, setIsSubmitting] = useState(false);
  // Sale id of the last attempt whose outcome could not be confirmed, with the
  // bill it was for: pressing Save again on the SAME bill resends the SAME
  // id so the server's replay guard stops a double sale. lib/saleSaveOutcome.
  const unconfirmedSaleRef = useRef(null);
  const saveState = useSaveStatus();

  // Clients added at the till are appended locally so they're immediately
  // selectable; the parent's next fetch reconciles them (ClientPicker).
  const [addedClients, setAddedClients] = useState([]);
  const allClients = useMemo(() => ([...(clients || []), ...addedClients]), [clients, addedClients]);

  // IMEI / serial capture. Products flagged track_serial (phones, electronics)
  // require the unit serial(s) at point of sale. Captured per cart line, one
  // per unit, stored on the sale item + written to serial_numbers as SOLD.
  const productById = useMemo(
    () => Object.fromEntries((products || []).map(p => [p.id, p])),
    [products]
  );
  const serialLines = useMemo(
    () => cart.filter(l => productById[l.productId]?.track_serial),
    [cart, productById]
  );
  const [lineImeis, setLineImeis] = useState({}); // uid -> string[]
  const setImei = (uid, idx, val) =>
    setLineImeis(m => {
      const arr = [...(m[uid] || [])];
      arr[idx] = val;
      return { ...m, [uid]: arr };
    });
  const searchInputRef = useRef(null);
  const amountRef = useRef(null);
  const discountRef = useRef(null);
  const clientInputRef = useRef(null);
  const searchTermRef = useRef('');
  searchTermRef.current = searchTerm;

  // FEFO next-batch cost + nearest expiry per product (pharmacy).
  const [fifoCosts, setFifoCosts] = useState({});
  const [batchExpiry, setBatchExpiry] = useState({}); // product_id -> 'YYYY-MM-DD' (earliest)

  useEffect(() => {
    if (!currentTenantId || !products.length) return;
    supabase
      .from('product_batches')
      .select('product_id, unit_cost, qty_remaining, received_date, created_at, expiry_date')
      .in('product_id', products.map(p => p.id))
      .gt('qty_remaining', 0)
      .order('expiry_date', { ascending: true, nullsFirst: false })
      .order('received_date', { ascending: true })
      .then(({ data }) => {
        if (!data) return;
        const costs = {}, exp = {};
        data.forEach(b => {
          // First row per product = FEFO (earliest expiry) batch → its cost + expiry.
          if (!costs[b.product_id]) costs[b.product_id] = Number(b.unit_cost);
          if (!exp[b.product_id] && b.expiry_date) exp[b.product_id] = b.expiry_date;
        });
        setFifoCosts(costs);
        setBatchExpiry(exp);
      });
  }, [currentTenantId, products]);

  const todayStr = todayISOInAppTZ();
  const isExpired = (pid) => batchExpiry[pid] && batchExpiry[pid] < todayStr;
  const isNearExpiry = (pid) => {
    const d = batchExpiry[pid];
    if (!d) return false;
    const days = (new Date(d) - new Date(todayStr)) / 86400000;
    return days >= 0 && days <= 30;
  };

  // Stock from inventory_balances (same source as Inventory page) — sum across all locations
  const warehouseStock = useMemo(() => {
    const out = {};
    inventoryBalances.forEach(b => {
      out[b.product_id] = (out[b.product_id] || 0) + Number(b.quantity || 0);
    });
    return out;
  }, [inventoryBalances]);

  // Compute floor-guard status per product
  const marginStatus = useMemo(() => {
    const out = {};
    products.forEach(p => {
      const cost = fifoCosts[p.id] ?? p.costPrice ?? 0;
      const sell = p.sellingPrice ?? 0;
      const floor = p.min_margin ?? 0;
      const margin = sell > 0 ? ((sell - cost) / sell) * 100 : 100;
      out[p.id] = {
        cost,
        margin,
        belowFloor: floor > 0 && margin < floor,
        isLoss: sell > 0 && cost > sell,
        floor,
      };
    });
    return out;
  }, [products, fifoCosts]);

  // Search focus: on mount so a scanner gun fires straight in, and again
  // whenever the items step comes back (after a sale, after closing a panel).
  const focusSearch = useCallback(() => {
    setTimeout(() => { const el = searchInputRef.current; if (el) { el.focus(); } }, 0);
  }, []);
  useEffect(() => { if (stage === 'items') focusSearch(); }, [stage, focusSearch]);

  // Category quick-filter for the product list.
  const productCategories = useMemo(() => {
    const set = new Set();
    products.forEach(p => { if (p.product_type !== 'RAW' && p.category) set.add(p.category); });
    return Array.from(set).sort();
  }, [products]);

  /**
   * The scan lookup, built once per catalogue change.
   *
   * It replaces two linear passes over every product per scan, each of which
   * lowercased both sides on every candidate. It also resolves a 12-digit UPC
   * label against a product entered in 13-digit EAN form, which the exact
   * string compare could not -- that was reported at the counter as "not in
   * the catalog" for something on the shelf.
   */
  const catalogIndex = useMemo(() => buildCatalogIndex(products), [products]);

  // The camera scanner. Offered only where it can actually work: on a desktop
  // till with a scanner gun the button would be a dead end, and the gun
  // already types into the box beside it.
  const [scanOpen, setScanOpen] = useState(false);
  const canCameraScan = useMemo(() => cameraScanSupported(), []);

  // A code that several products carry: { code, ids, weighed }. While that code
  // stands in the search box the list shows those products, and the cashier
  // chooses. `weighed` is the scale label's weight or price.
  const [choice, setChoice] = useState(null);
  const choosing = choice && choice.code === searchTerm.trim() ? choice : null;

  const filteredProducts = useMemo(() => {
    if (choosing) return products.filter(p => choosing.ids.has(p.id));
    // RAW materials are consume-only (manufacturing) — never sold at POS.
    let sellable = products.filter(p => p.product_type !== 'RAW');
    if (categoryFilter !== 'ALL') sellable = sellable.filter(p => p.category === categoryFilter);
    const q = searchTerm.toLowerCase().trim();
    if (!q) return sellable;
    return sellable.filter(p =>
      (p.name    || '').toLowerCase().includes(q) ||
      (p.sku     || '').toLowerCase().includes(q) ||
      (p.barcode || '').toLowerCase().includes(q)
    );
  }, [products, searchTerm, categoryFilter, choosing]);
  const sellableCount = useMemo(() => products.filter(p => p.product_type !== 'RAW').length, [products]);

  // A new search or category puts the keyboard row back on the first item,
  // not yet "live": Enter goes to the scan path until an arrow is pressed.
  useEffect(() => { setCursor(filteredProducts.length ? 0 : -1); setCursorLive(false); }, [searchTerm, categoryFilter]); // eslint-disable-line react-hooks/exhaustive-deps

  // Quick-add tiles = fast-moving products. Rank by recent sales volume
  // (topSellingIds from the parent); fall back to catalogue order for any
  // remaining slots so there are always tiles even before sales history.
  const quickAddProducts = useMemo(() => {
    const inStock = (p) => p.product_type !== 'RAW' && (p.product_type === 'SERVICE' || (warehouseStock[p.id] ?? p.stock ?? 0) > 0);
    const byId = new Map(products.map(p => [p.id, p]));
    const ranked = topSellingIds
      .map(id => byId.get(id))
      .filter(p => p && inStock(p));
    const seen = new Set(ranked.map(p => p.id));
    const filler = products.filter(p => inStock(p) && !seen.has(p.id));
    return [...ranked, ...filler].slice(0, 4);
  }, [products, warehouseStock, topSellingIds]);

  // Of several on a code, those that can be sold here: raw materials are not listed.
  const sellableOf = (hits) => (hits.length > 1 ? hits.filter(p => p.product_type !== 'RAW') : hits);

  const askWhich = (code, items, weighed = null) => {
    setChoice({ code, ids: new Set(items.map(p => p.id)), weighed });
    setSearchTerm(code);
    setScanOpen(false); // the camera sheet covers the list
    addNotification(`${items.length} products have this code. Choose one.`, 'error');
    // Selected, so the next scan replaces the code instead of adding to it.
    setTimeout(() => { searchInputRef.current?.focus(); searchInputRef.current?.select?.(); }, 0);
  };

  const addWeighed = (item, weighed) => {
    const qty = quantityFrom(weighed, tierPrice(item, allClients.find(c => c.id === selectedClientId)?.price_tier));
    if (qty == null || !(qty > 0)) {
      // A price-embedded label with no unit price cannot yield a
      // quantity. Say so rather than adding zero of something.
      addNotification(`${item.name}: set a selling price before scanning a priced label`, 'error');
      return;
    }
    addToCart(item, undefined, qty);
  };

  // A row of the list, clicked or taken with Enter.
  const addFromList = (p) => {
    if (choosing?.weighed) addWeighed(p, choosing.weighed);
    else addToCart(p);
    if (choosing) setSearchTerm('');
  };

  /**
   * One code in, one cart line out.
   *
   * Extracted from the Enter handler so the CAMERA scanner commits through
   * exactly this path. Two code paths for "a barcode arrived" is how a scan
   * and a keystroke come to resolve to different products -- the scale-label
   * branch in particular is easy to leave out of a second copy.
   */
  const commitCode = (raw, fromCamera = false) => {
    const q = String(raw ?? '').trim();
    if (!q) return;

    // A weighing-scale label, before anything else: it looks like a barcode
    // but the last digits are a weight or a price, so matching it against
    // products.barcode would never hit and the cashier would be left keying
    // the quantity in by hand -- the step the scale exists to remove.
    if (scaleOn) {
      const weighed = scaleLabelOf(q, catalogIndex.byBarcode);
      if (weighed) {
        // The PLU is matched against barcode OR sku, because shops put it in
        // whichever field they already use.
        const items = sellableOf(findByPlu(catalogIndex, weighed.itemCode));
        if (items.length > 1) { askWhich(q, items, weighed); return; }
        const item = items[0];
        if (!item) {
          addNotification(`Scale item ${weighed.itemCode} is not in the catalog`, 'error');
          setSearchTerm('');
          return;
        }
        addWeighed(item, weighed);
        setSearchTerm('');
        return;
      }
    }

    // Barcode, then SKU — one Map hit each, not a pass over the catalogue.
    const scanned = sellableOf(findByCode(catalogIndex, q));
    if (scanned.length > 1) { askWhich(q, scanned); return; }
    if (scanned.length === 1) {
      addToCart(scanned[0]);
      setSearchTerm('');
      return;
    }

    // Single fuzzy result — add it. Only for text in the search box: the list is
    // not filtered by a camera's code, so its one row says nothing about it.
    if (!fromCamera && filteredProducts.length === 1) {
      addToCart(filteredProducts[0]);
      setSearchTerm('');
      return;
    }

    // Nothing matched. A typed search can simply stand (the list is already
    // filtered), but a SCAN that resolves to nothing has to say so -- the
    // camera gives no other feedback, and silence reads as "it did not see it"
    // when the truth is "this code is not in the catalogue".
    if (fromCamera) addNotification(`No product with code ${q}`, 'error');
  };

  // Enter in the search box. The row the ARROWS moved to is added; otherwise
  // the text goes down the scan path (barcode, SKU, single match), so a bad
  // scan never adds whatever happens to be first in the list.
  const handleSearchKeyDown = (e) => {
    if (e.key !== 'Enter') return;
    e.preventDefault();
    const row = cursorLive ? filteredProducts[cursor] : null;
    if (row && !isOut(row)) {
      addFromList(row);
      setSearchTerm('');
      return;
    }
    commitCode(searchTerm);
  };

  // Editing a sale: its original quantities are still deducted from current
  // stock. edit_sale reverses them before re-applying, so the effective
  // availability is current stock + what this sale already took. Credit it
  // back here, else editing fails even with no quantity change.
  const editStockCredit = useMemo(() => {
    if (!editId || !Array.isArray(initialCart)) return {};
    const m = {};
    initialCart.forEach(it => {
      const pid = it.productId || it.id;
      if (pid) m[pid] = (m[pid] || 0) + (Number(it.quantity) || 0);
    });
    return m;
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [editId]);

  const getAvailableStock = (productId) => {
    if (noStockGate) return Infinity;
    // Services (labor/repair) carry no inventory — always sellable.
    if (productById[productId]?.product_type === 'SERVICE') return Infinity;
    const base = warehouseStock[productId] !== undefined
      ? warehouseStock[productId]
      : (products.find(p => p.id === productId)?.stock ?? 0);
    return base + (editStockCredit[productId] || 0);
  };
  const stockOf = (p) => (warehouseStock[p.id] !== undefined ? warehouseStock[p.id] : p.stock);
  const isOut = (p) => p.product_type !== 'SERVICE' && !noStockGate && (stockOf(p) ?? 0) <= 0;

  // Modifier picker (restaurant) — set when a dish with modifier groups is tapped.
  const [modPicker, setModPicker] = useState(null); // { product }

  // Cart lines are keyed by uid so the same dish with different modifier
  // combos lives on separate lines (and identical combos stack).
  const lineUid = (productId, modLabel) => modLabel ? `${productId}#${modLabel}` : productId;

  // `exactQty` is for a weighed line: a scale label carries the weight of
  // that particular piece, so the quantity is not 1 and is not a step from 1.
  const addToCart = (product, mods, exactQty) => {
    const groups = Array.isArray(product.modifier_groups) ? product.modifier_groups : [];
    // Open the picker for dishes with modifiers (unless options already chosen).
    if (mods === undefined && groups.length > 0) { setModPicker({ product }); return; }
    // Expired stock: warn, don't block. A hard refusal was wrong for soft-dated
    // goods (packaging, covers) where a day past the printed date is still
    // saleable — it stranded perfectly good stock. The cashier confirms an
    // expired sale deliberately; the EXPIRED badge already flags it on the row.
    if (isExpired(product.id)) {
      if (!window.confirm(`${product.name}: stock expired on ${batchExpiry[product.id]}.\nSell anyway?`)) return;
    }
    const chosen = mods || [];
    const addPrice = chosen.reduce((s, o) => s + (Number(o.price) || 0), 0);
    const modLabel = chosen.map(o => o.name).join(', ') || null;
    // Price by the selected client's tier (walk-in → retail).
    const tier = allClients.find(c => c.id === selectedClientId)?.price_tier;
    const base = tierPrice(product, tier);
    const uid = lineUid(product.id, modLabel);
    const available = getAvailableStock(product.id);
    // The next bill starts with the first item: the saved step closes.
    if (stage === 'saved') { setStage('items'); setLastSaved(null); }
    setSelectedUid(uid);
    setCart(prev => {
      const existing = prev.find(item => item.uid === uid);
      if (existing) {
        if (existing.quantity >= available) {
          addNotification(`Only ${available} units in stock`, 'error');
          return prev;
        }
        const bump = (existing.sellUnit === 'ALT' && Number(product.conversion_factor) > 0)
          ? Number(product.conversion_factor)   // one more packet, not one more kilo
          : 1;
        return prev.map(item => item.uid === uid
          ? { ...item, quantity: item.quantity + bump }
          : item
        );
      }
      if (available <= 0) {
        addNotification(`${product.name} is out of stock`, 'error');
        return prev;
      }
      // A product that is bought by weight and SOLD in packets should open the
      // line in packets — otherwise every packet sale started as "1 KG" and
      // needed a manual toggle, and one tap on + added a whole kilo (four
      // packets) instead of one. The line is still stored in the base unit;
      // only the entry unit and the opening quantity change.
      const conv = Number(product.conversion_factor);
      const packs = !!(product.secondary_unit && conv > 0);
      return [...prev, {
        uid,
        productId: product.id,
        name: product.name,
        basePrice: base,
        price: (Number(base) || 0) + addPrice,
        // A weighed line is always in the BASE unit -- the scale weighed
        // kilograms, not packets.
        sellUnit: exactQty != null ? 'BASE' : (packs ? 'ALT' : 'BASE'),
        quantity: exactQty != null ? exactQty : (packs ? conv : 1),
        taxRate: product.taxRate || 0,
        cess: Number(product.cess_rate ?? product.cess ?? 0),
        hsn_code: product.hsn_code || product.hsn || '',
        modifiers: chosen,
        modLabel,
      }];
    });
  };

  // Cart-mutation handlers key by uid (falling back to productId for any
  // legacy/parked line that predates uids).
  const keyOf = (i) => i.uid || i.productId;
  /** Unit of the product on a cart line — decides whether fractions are allowed. */
  const unitOf = (productId) => productById[productId]?.unit;

  // ── Sell-by-alternate-unit (e.g. sell a KG product by 250 g packet) ──────────
  // A line is ALWAYS stored in the base unit — quantity and price are base, so
  // stock, COGS, the below-cost guard and the sale payload never see packets and
  // the money math is identical to a base sale. `sellUnit === 'ALT'` only changes
  // how the line is DISPLAYED and how typed entry is interpreted, via conv
  // (base per one alt unit, e.g. 0.25 KG per packet).
  const convOf = (productId) => {
    const p = productById[productId];
    const c = Number(p?.conversion_factor);
    return (p?.secondary_unit && c > 0) ? c : 0;
  };
  const isAlt = (item) => item.sellUnit === 'ALT' && convOf(item.productId) > 0;
  // Unit label + fraction rules for how the line reads right now.
  const dispUnit = (item) => isAlt(item) ? productById[item.productId].secondary_unit : unitOf(item.productId);
  // Base <-> display conversions. Round display qty to 3dp to kill float noise.
  const toDispQty   = (item) => isAlt(item) ? Number((item.quantity / convOf(item.productId)).toFixed(3)) : item.quantity;
  const toDispPrice = (item) => isAlt(item) ? Number((item.price   * convOf(item.productId)).toFixed(2)) : item.price;

  const toggleLineUnit = (uid) => {
    setCart(prev => prev.map(i => {
      if (keyOf(i) !== uid) return i;
      if (!(convOf(i.productId) > 0)) return i;         // no alt unit → no toggle
      return { ...i, sellUnit: i.sellUnit === 'ALT' ? 'BASE' : 'ALT' };
    }));
  };

  const updateQuantity = (uid, delta) => {
    setCart(prev => prev.map(item => {
      if (keyOf(item) === uid) {
        const unit = unitOf(item.productId);
        const available = getAvailableStock(item.productId);
        // Step by unit: whole pieces, or half-kilos on weight goods — or one
        // whole alt unit (a packet = conv base) when the line sells by packet.
        // Rounded through clampQty so 0.1 + 0.2 never lands as 0.30000000000000004.
        const step = delta * (isAlt(item) ? convOf(item.productId) : qtyStepButton(unit));
        const next = clampQty(Math.max(0, item.quantity + step), unit);
        if (exceedsStock(next, available)) {
          addNotification(`Only ${formatQtyWithUnit(available, unit)} in stock`, 'error');
          return item;
        }
        return { ...item, quantity: next };
      }
      return item;
    }).filter(item => item.quantity > 0));
  };

  const setQuantityDirect = (uid, val) => {
    // parseFloat, not parseInt: typing 0.25 used to yield 0 and silently
    // delete the cart line, which is why part-kilo sales were entered as
    // quantity 1 with the real money typed into the rate.
    const raw = parseFloat(val);
    if (isNaN(raw) || raw < 0) return;
    setCart(prev => {
      const line = prev.find(i => keyOf(i) === uid);
      if (!line) return prev;
      const unit = unitOf(line.productId);
      // Typed value is in the display unit. For a packet line, one typed packet
      // is conv base units, so convert before storing (stock stays in base).
      const baseRaw = isAlt(line) ? raw * convOf(line.productId) : raw;
      const qty = clampQty(baseRaw, unit);
      if (qty === 0) return prev.filter(i => keyOf(i) !== uid);
      const available = getAvailableStock(line.productId);
      if (exceedsStock(qty, available)) {
        addNotification(`Only ${formatQtyWithUnit(available, unit)} in stock`, 'error');
        return prev.map(i => (keyOf(i) === uid ? { ...i, quantity: clampQty(available, unit) } : i));
      }
      return prev.map(i => (keyOf(i) === uid ? { ...i, quantity: qty } : i));
    });
  };

  const setItemPrice = (uid, val) => {
    const price = parseFloat(val);
    setCart(prev => prev.map(i =>
      // Typed price is per display unit. A per-packet price divided by conv is
      // the per-base price we store (so quantity*price stays the true total).
      keyOf(i) === uid ? { ...i, price: isNaN(price) ? i.price : (isAlt(i) ? price / convOf(i.productId) : price) } : i
    ));
  };

  const removeLine = (uid) => {
    setCart(prev => {
      const idx = prev.findIndex(i => keyOf(i) === uid);
      const next = prev.filter(i => keyOf(i) !== uid);
      // The selection moves to the neighbour, so Del can clear several lines.
      const nb = next[Math.min(idx, next.length - 1)];
      setSelectedUid(nb ? keyOf(nb) : null);
      return next;
    });
  };

  // ── The money: worked out ONCE, shown and saved from the same figures ──
  const totals = computePosTotals(cart, {
    taxMode,
    deliveryFee: fulfillmentType === 'DELIVERY' ? deliveryDetails.fee : 0,
    serviceChargePct: isRestoPOS ? serviceChargePct : 0,
    discount,
  });
  const { tax, taxableAmount, serviceChargeAmt, discountAmt, total } = totals;

  const selectedClient = selectedClientId !== 'WALKIN' ? allClients.find(c => c.id === selectedClientId) : null;
  const clientOwes = Number(selectedClient?.outstanding_balance || 0);
  // Place of supply: IGST only when both states are known and differ
  // (lib/gstEngine isInterstateSupply, the rule the GST invoice already uses).
  const interstate = !noGst && isInterstateSupply(businessProfile?.state, selectedClient?.state);
  const rows = totalsRows(totals, { taxMode, interstate });
  // Rust core second opinion (lib/rustcore/shadow): after the figures above are
  // worked out, fire and forget. Off unless the demo shop AND the browser flag;
  // reads a copy of the figures, never changes them, shows nothing.
  useEffect(() => {
    try {
      shadowBillTotals(currentTenantId, cart, {
        taxMode,
        deliveryFee: fulfillmentType === 'DELIVERY' ? deliveryDetails.fee : 0,
        serviceChargePct: isRestoPOS ? serviceChargePct : 0,
        discount,
      }, totals);
    } catch { /* the shadow must never reach the till */ }
  });
  // Stage 3a (lib/rustcore/drive): what the BILL PANE shows. Off unless the
  // demo shop AND localStorage bl.rustDrive=1; then the core's rows and total
  // are shown when they match these to the paisa, else these. Display only:
  // `totals`, `total` and everything the save reads stay posTotals' own.
  const shownBill = useCoreDrive(currentTenantId, cart, {
    taxMode,
    deliveryFee: fulfillmentType === 'DELIVERY' ? deliveryDetails.fee : 0,
    serviceChargePct: isRestoPOS ? serviceChargePct : 0,
    discount,
  }, totals, rows);

  // The one figure the cashier acts on, and what it is called right now.
  // Logic and its tests live in ../lib/checkoutMoney.
  // Pass what the client already owes: a surplus from someone with dues is
  // very likely a debt payment, and the block must not assert "change" while
  // that choice is still open. Walk-ins owe nothing, so they read as before.
  const money = checkoutMoney(total, amountReceived, paymentMethod, formatCurrency, clientOwes);
  // What is paid now (the rule the save uses) and what the client owes after.
  const paidNow = resolvePaid(amountReceived, total, paymentMethod === 'CREDIT').paid;
  const owedAfter = owedAfterBill(clientOwes, total, paidNow);
  const onAccountNow = toAccount(total, paidNow);
  // Editing a saved bill: what it was, for the balance figures only (the
  // client's balance already holds what it left unpaid). Display only.
  const editBill = editId && editMeta
    ? { clientId: editMeta.clientId ?? null, total: editMeta.totalAmount, paid: editMeta.paidAmount }
    : null;

  // Park the current cart (hold sale) and start fresh.
  const holdSale = () => {
    if (!cart.length) { addNotification('Cart is empty', 'error'); return; }
    const entry = {
      id: generateRef('HOLD'),
      label: (cart[0]?.name || 'Sale') + (cart.length > 1 ? ` +${cart.length - 1}` : ''),
      cart, selectedClientId, discount, ts: Date.now(),
    };
    persistParked([entry, ...parked].slice(0, 20));
    setCart([]); setDiscount(''); setSelectedClientId('WALKIN'); setAmountReceived('');
    setSelectedUid(null); setDiscountOpen(false);
    addNotification('Sale held', 'success');
    focusSearch();
  };
  const resumeSale = (entry) => {
    if (cart.length) { holdSale(); } // park current before swapping
    setCart(entry.cart || []);
    setSelectedClientId(entry.selectedClientId || 'WALKIN');
    setDiscount(entry.discount || '');
    persistParked(parked.filter(p => p.id !== entry.id));
    if (stage === 'saved') { setStage('items'); setLastSaved(null); }
    focusSearch();
  };

  // KOT (restaurant table mode): items not yet fired to the kitchen.
  const unsentKOT = useMemo(() => cart.map(line => {
    const pending = (Number(line.quantity) || 0) - (Number(line.kotSent) || 0);
    if (pending <= 0) return null;
    const prod = products.find(p => p.id === line.productId) || {};
    return { name: line.name, quantity: pending, station: prod.station || null, food_type: prod.food_type || null, notes: line.modLabel || line.notes || null };
  }).filter(Boolean), [cart, products]);
  const unsentKOTCount = unsentKOT.reduce((s, i) => s + i.quantity, 0);

  const handleSendKOT = async () => {
    if (!onSendKOT || unsentKOT.length === 0) return;
    const ok = await onSendKOT(unsentKOT);
    if (ok !== false) {
      // Mark each line fully fired so the next KOT only carries new additions.
      setCart(prev => prev.map(l => ({ ...l, kotSent: Number(l.quantity) || 0 })));
    }
  };

  // Credit sales require a real client (so outstanding_balance has a target).
  // Block the CREDIT tile when the cart is attached to WALKIN — auto-revert
  // to CASH if the user swaps back to walk-in after picking credit.
  useEffect(() => {
    if (paymentMethod === 'CREDIT' && selectedClientId === 'WALKIN') {
      setPaymentMethod('CASH');
    }
  }, [selectedClientId, paymentMethod]);

  // Auto-fill delivery address from client record when delivery selected
  useEffect(() => {
    if (fulfillmentType !== 'DELIVERY') return;
    if (selectedClientId === 'WALKIN') return;
    const client = allClients.find(c => c.id === selectedClientId);
    if (client?.address && !deliveryDetails.address) {
      setDeliveryDetails(p => ({ ...p, address: client.address }));
    }
  }, [fulfillmentType, selectedClientId, clients]); // eslint-disable-line

  // Below-cost lines (at OR below the FEFO cost) and the margin-floor warning.
  const belowCostItems = cart.filter(item => {
    const cost = fifoCosts[item.productId] ?? 0;
    return cost > 0 && item.price <= cost;
  });
  const hasFloorWarn = cart.some(item => {
    const ms = marginStatus[item.productId];
    return ms?.belowFloor && !ms?.isLoss;
  });
  const canPay = cart.length > 0 && !(belowCostItems.length > 0 && !isOwner);

  // A failed save: the error card in the payment step, never a toast. Logged
  // with a reference the cashier can read out to support.
  const showFailure = (card, raw, sent) => {
    const reference = newReference();
    setFailure(card);
    setFailureRef(reference);
    logCodedError({ error: raw, reference, screen: 'sales', action: 'place_sale', tenantId: currentTenantId, sent })
      .catch((e) => console.error('[SALE] error log failed:', e));
    console.error('[SALE] save did not go through:', card.code, raw);
  };

  const handleCompleteSale = async () => {
    if (isSubmitting) return;
    if (cart.length === 0) {
      addNotification('Cart is empty', 'error');
      return;
    }
    if (paymentMethod === 'CREDIT' && selectedClientId === 'WALKIN') {
      addNotification('Credit sale requires a client. Pick one or switch to Cash.', 'error');
      return;
    }
    // Stock pre-flight — catches cases where stock changed since cart was built
    const stockErrors = stockShortfalls(cart, getAvailableStock);
    if (stockErrors.length > 0) {
      addNotification(`Stock issue: ${stockErrors.join('; ')}`, 'error');
      return;
    }
    // Serial pre-flight — every serialized unit needs an IMEI/serial.
    const missingSerial = serialLines.filter(l => {
      const filled = (lineImeis[l.uid] || []).filter(s => s && s.trim()).length;
      // Serialised items are discrete; ceil so a fractional line still
      // demands at least one serial rather than passing the check vacuously.
      return filled < Math.max(1, Math.ceil(l.quantity));
    });
    if (missingSerial.length > 0) {
      addNotification(`Enter IMEI/serial for: ${missingSerial.map(l => l.name).join(', ')}`, 'error');
      return;
    }
    setIsSubmitting(true);
    setFailure(null);
    saveState.start();
    let saleId = null;
    let saleSig = null;
    try {
      const isCreditSale = paymentMethod === 'CREDIT';
      // Resolve effective paid amount + payment status from cashier input
      // (lib/posPayment resolvePaid: the same rule as always, in one place).
      const { paid: resolvedPaid, status: resolvedStatus, tendered } = resolvePaid(amountReceived, total, isCreditSale);
      // Attach captured serials to their line so they print on the bill and
      // persist in sale.items (no app release needed for the receipt to show them).
      const itemsWithSerials = cart.map(l => {
        let out = l;
        if (productById[l.productId]?.track_serial) {
          out = { ...out, imeis: (lineImeis[l.uid] || []).map(s => s.trim()).filter(Boolean) };
        }
        // Snapshot the packet view so the receipt can print "4 Packet @ ₹40"
        // without needing the product's conversion at render time. quantity and
        // price stay base — the money and stock are unaffected.
        if (isAlt(l)) {
          out = { ...out, sellUnitName: productById[l.productId].secondary_unit,
                          sellQty: toDispQty(l), sellUnitPrice: toDispPrice(l) };
        }
        return out;
      });
      // The actual cash handed over (may exceed the bill -> change, or be
      // applied to previous dues). paidAmount is capped at the bill, so without
      // this the real tender is lost on reprint. It rides on the payload: a
      // sale queued offline has no second chance to send it.
      const saleData = {
        id: null,   // set just below, once the bill's signature is known
        clientId: selectedClientId,
        amountReceived: tendered,
        items: itemsWithSerials,
        totalAmount: total,
        subtotal: taxableAmount,
        tax: Math.round(tax * 100) / 100,
        tax_mode: taxMode,
        paidAmount: resolvedPaid,
        paymentMethod,
        status: resolvedStatus,
        fulfillmentType,
        deliveryAddress: deliveryDetails.address || null,
        deliveryZone:    deliveryDetails.zone    || null,
        deliveryDate:    deliveryDetails.date    || null,
        deliveryNotes:   deliveryDetails.notes   || null,
        deliveryFee:     parseFloat(deliveryDetails.fee) || 0,
        locationId:      storeId || null,
        discount:        discountAmt,
        // The rule this total was worked out by: GST after the order
        // discount (EXCLUSIVE and INCLUSIVE). process_sale / edit_sale store
        // it; the books read it.
        gstAfterDiscount: totals.gstAfterDiscount === true,
        serviceCharge:   serviceChargeAmt,
        // Preserve original sale date on edit; omit for new sales (RPC defaults to today).
        date: editId ? (editMeta?.date || null) : null,
      };
      saleSig = saleSignature(saleData);
      saleId = editId || saleIdForAttempt(unconfirmedSaleRef.current, saleSig, () => generateRef('SAL'));
      saleData.id = saleId;
      const result = await onPlaceSale(saleData);
      // Not saved (local write failed, offline) or could not be confirmed
      // (server unreachable mid-send), or refused by the server's own rule
      // (CREDIT_LIMIT_EXCEEDED, NEGATIVE_STOCK_BLOCKED): the error card, in
      // plain words, with everything typed kept and no receipt. An unconfirmed
      // attempt remembers its id so Try again cannot save the bill twice.
      const plain = saleFailureMessage(result);
      const card = posSaveFailure(result);
      if (plain || card) {
        unconfirmedSaleRef.current = result?.unconfirmed && !editId ? { id: saleId, sig: saleSig } : null;
        showFailure(card || posSaveFailure({ error: { message: plain } }), result?.error, !result?.notSaved);
        saveState.fail();
        return; // keep cart, client and payment so the cashier decides
      }
      // Persist the tender computed above.
      //
      // This used to run only when the cashier typed into "Amount received",
      // which is the slow path — on a normal cash sale the field is left blank
      // and the column was never written at all (populated on 1 of 437 sales
      // for one live tenant). The tender is known in that case: a non-credit
      // sale is paid in full, a credit sale tenders nothing at the till.
      //
      // SKIPPED when the sale was queued rather than sent. There is no row on
      // the server to update yet, so this awaited a call that could not
      // succeed: the cashier waited for it to fail and the tender was lost
      // anyway. A queued sale carries amountReceived on its payload instead,
      // and placeSale queues the update alongside the sale (see useSales.js).
      if (!result?.queued) {
        // Non-fatal (the sale itself is already recorded) but never silent:
        // a swallowed failure here is exactly how the column went empty. The
        // notice stays until it is closed; the reason goes to the error log.
        const notSaved = (e) => {
          const reference = newReference();
          console.error('[SALE] amount_received save failed:', reference, e?.message, e);
          logCodedError({ error: e, reference, screen: 'sales', action: 'save_amount_received', tenantId: currentTenantId })
            .catch((le) => console.error('[SALE] error log failed:', le));
          addNotification(
            'Sale saved, but the amount received may be missing from the bill. To add it, '
            + `edit the bill in History, enter the amount received and save. Reference ${reference}.`,
            'error', 0);
        };
        try {
          const { supabase } = await import('../../../lib/supabase');
          const { error: arErr } = await supabase
            .from('sales').update({ amount_received: tendered }).eq('id', saleId);
          if (arErr) notSaved(arErr);
        } catch (e) {
          notSaved(e);
        }
      }
      // Money received → the DB trigger trg_sales_post_ledger posts the
      // account_transactions IN entry server-side (idempotent on sale id), so
      // web, desktop AND mobile sales all hit Cash & Bank identically. Serials
      // are written by write_sale_lines from each item's `imeis`, in the same
      // transaction as the sale; nothing is written for them from here.

      // What the saved step shows, captured before the bill resets. The slip
      // is built from saleData, the payload that was saved, so its GST,
      // discount, paid and client are the bill's own (slipSnapshot.js).
      const postClient      = selectedClient;
      const postOutstanding = Number(postClient?.outstanding_balance || 0);
      // Excess = amount tendered beyond this bill, capped at what client owes.
      const excessApplicable = postClient && tendered > total && postOutstanding > 0
        ? Math.min(tendered - total, postOutstanding) : 0;
      const saved = editId ? null : {
        id: saleId,
        at: new Date().toISOString(),
        total,
        paid: resolvedPaid,
        change: excessApplicable > 0 ? 0 : Math.max(0, tendered - total),
        method: paymentMethod,
        clientName: postClient?.name || null,
        offline: !!result?.queued && !online,
        delivery: fulfillmentType === 'DELIVERY',
        slip: slipSnapshot({ saleData, clientName: postClient?.name || null, taxMode }),
        // The old after-sale pop-up, now a row on the saved step.
        prompt: onRecordPayment && postClient && postOutstanding > 0 ? {
          clientId: postClient.id,
          clientName: postClient.name || 'Client',
          outstanding: postOutstanding,
          excess: excessApplicable,
          paymentMethod,
          owesNow: owedAfterBill(postOutstanding, total, resolvedPaid),
        } : null,
      };

      unconfirmedSaleRef.current = null;
      saveState.ok();
      setLineImeis({});
      setCart([]);
      setDiscount('');
      setServiceChargePct(0);
      setSplitN(1);
      setAmountReceived('');
      setFulfillmentType('PICKUP');
      setDeliveryDetails({ address: '', zone: '', date: '', notes: '', fee: '' });
      setSelectedClientId('WALKIN');
      setPaymentMethod('CASH');
      setPaymentAccountId(null);
      setSelectedUid(null);
      setDiscountOpen(false);
      setSearchTerm('');
      if (editId) {
        addNotification(`Sale updated: ${formatCurrency(total)}`, 'success');
        setStage('items');
        onEditDone?.();
      } else {
        setLastSaved(saved);
        setStage('saved');
        // Keys go to the register, so a scan or Enter starts the next bill.
        if (typeof document !== 'undefined') document.activeElement?.blur?.();
      }
    } catch (err) {
      // Thrown mid-save: it may have reached the server. Keep the id so Try
      // again resends the same bill, and say "May have saved".
      if (!editId && saleId) unconfirmedSaleRef.current = { id: saleId, sig: saleSig };
      showFailure(posSaveFailure(null, { thrown: err }), err, true);
      saveState.fail();
    } finally {
      setIsSubmitting(false);
    }
  };

  // ── Steps and panels ──────────────────────────────────────────────────
  const goItems = () => { setStage('items'); setFailure(null); focusSearch(); };
  const newSale = () => { setLastSaved(null); goItems(); };
  const takePayment = () => {
    if (!canPay || stage !== 'items') return;
    setDiscountOpen(false); setClientOpen(false); setSelectedUid(null);
    setStage('payment');
    setTimeout(() => amountRef.current?.focus(), 0);
  };
  const openClient = () => {
    if (stage !== 'items') { setStage('items'); setFailure(null); }
    if (stage === 'saved') setLastSaved(null);
    setClientOpen(true);
    setTimeout(() => clientInputRef.current?.focus(), 0);
  };
  const openDiscount = () => {
    if (stage !== 'items' || !cart.length) return;
    setDiscountOpen(true);
    setTimeout(() => { discountRef.current?.focus(); discountRef.current?.select?.(); }, 0);
  };
  const closeDiscount = (refocus) => { setDiscountOpen(false); if (refocus) focusSearch(); };
  const printSlip = () => { if (lastSaved?.slip) setPrintSale(lastSaved.slip); };

  // Method tiles: the shop's account types (Cash, UPI, Bank, Card), then
  // Client credit. Alt+1..3 the first three, Alt+4 always Client credit.
  const methodGroups = typeGroups.length > 0
    ? typeGroups
    : [{ type: 'CASH', accs: [], defaultAcc: null }, { type: 'UPI', accs: [], defaultAcc: null }, { type: 'BANK', accs: [], defaultAcc: null }];
  const tiles = [
    ...methodGroups.map((g, i) => ({ type: g.type, key: i < 3 ? i + 1 : null, group: g })),
    {
      type: 'CREDIT', key: 4, disabled: !selectedClient,
      hint: selectedClient ? 'Rest on account' : 'Select a client first',
    },
  ];
  const chooseTile = (t) => {
    if (!t || t.disabled) return;
    setPaymentMethod(t.type);
    if (t.type !== 'CREDIT') setPaymentAccountId(t.group?.defaultAcc ? t.group.defaultAcc.id : null);
  };

  const saveLabel = editId
    ? `Save changes · ${formatCurrency(total)}`
    : selectedClient && onAccountNow > 0
      ? `Save bill · ${formatCurrency(onAccountNow)} to account`
      : money.tone === 'change'
        ? `Save bill · return ${formatCurrency(money.value)}`
        /* Not "return": the saved step offers to put this against the
           client's dues instead, and promising a refund here gets the cash
           counted out first. */
        : money.tone === 'change-or-credit'
          ? `Save bill · ${formatCurrency(money.value)} over`
          : `Save bill · ${formatCurrency(total)}`;

  // ── Keys ──────────────────────────────────────────────────────────────
  // One window listener; the latest closure is read through a ref so every
  // handler sees this render's state. Fields' own handlers run first (React
  // stops a key it has dealt with, e.g. Esc in the client search).
  const keyRef = useRef(null);
  keyRef.current = (e) => {
    if (e.defaultPrevented) return;
    const el = typeof document !== 'undefined' ? document.activeElement : null;
    const tag = el?.tagName;
    const inEditable = !!el && (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || el.isContentEditable);
    const inSearch = !!el && el === searchInputRef.current;
    const modalOpen = !!(modPicker || scanOpen || printSale || outstandingPrompt
      || (typeof document !== 'undefined' && document.querySelector('[role="dialog"][aria-modal="true"]')));
    if (modalOpen) return;

    // A scanner gun (or typing) with the focus outside any field: the
    // characters belong in the search box, whatever step is showing.
    if (!inEditable && isPrintableKey(e) && !/^[ +=\-_]$/.test(e.key)) {
      e.preventDefault();
      if (stage !== 'items') { if (stage === 'saved') setLastSaved(null); setStage('items'); setFailure(null); }
      setSearchTerm(t => t + e.key);
      focusSearch();
      return;
    }
    // Enter before the focus has landed in the box: commit what the gun typed.
    if (!inEditable && e.key === 'Enter' && stage === 'items' && searchTermRef.current.trim()) {
      e.preventDefault();
      commitCode(searchTermRef.current);
      focusSearch();
      return;
    }

    // Enter on a focused button is that button's own (a method tile, Print).
    if (e.key === 'Enter' && tag === 'BUTTON') return;

    const action = posKeyAction(e, {
      stage, inEditable, inSearch,
      searchEmpty: !searchTermRef.current,
      lineSelected: !!selectedUid && cart.some(i => keyOf(i) === selectedUid),
      inAmount: !!el && el === amountRef.current,
      modalOpen,
    });
    if (!action) return;
    e.preventDefault();
    switch (action) {
      case 'search':
        if (stage === 'saved') setLastSaved(null);
        setStage('items'); setFailure(null); setClientOpen(false); setDiscountOpen(false);
        setTimeout(() => { searchInputRef.current?.focus(); searchInputRef.current?.select(); }, 0);
        break;
      case 'client': openClient(); break;
      case 'discount': openDiscount(); break;
      case 'hold': if (stage === 'items' && cart.length) holdSale(); break;
      case 'pay': takePayment(); break;
      case 'print': printSlip(); break;
      case 'newSale': newSale(); break;
      case 'save': if (!failure && !isSubmitting) handleCompleteSale(); break;
      case 'back':
        if (stage === 'payment') goItems();
        else if (stage === 'saved') newSale();
        else if (discountOpen) closeDiscount(true);
        else if (clientOpen) { setClientOpen(false); focusSearch(); }
        else if (searchTermRef.current) { setSearchTerm(''); focusSearch(); }
        else if (selectedUid) { setSelectedUid(null); focusSearch(); }
        else focusSearch();
        break;
      case 'down':
      case 'up': {
        const n = filteredProducts.length;
        if (!n) break;
        setCursorLive(true);
        setCursor(c => {
          const base = cursorLive ? c : (action === 'down' ? -1 : n);
          return Math.max(0, Math.min(n - 1, base + (action === 'down' ? 1 : -1)));
        });
        if (!inSearch) focusSearch();
        break;
      }
      case 'qtyUp': updateQuantity(selectedUid, 1); break;
      case 'qtyDown': updateQuantity(selectedUid, -1); break;
      case 'remove': removeLine(selectedUid); break;
      default:
        if (action.startsWith('method:')) chooseTile(tiles.find(t => t.key === Number(action.slice(7))));
    }
  };
  useEffect(() => {
    const h = (e) => keyRef.current?.(e);
    window.addEventListener('keydown', h);
    return () => window.removeEventListener('keydown', h);
  }, []);

  // ── Layout: fill the window, no band under it, nothing at the edge ─────
  const [fillRef, fillHeight] = useFillHeight();
  // "Take payment" owns the bottom-right corner: keep the floating Report
  // button off it. The item pane carries its own "Report a problem" link.
  useHoldReportLauncher();
  const lineInfo = (item) => {
    const cost = fifoCosts[item.productId] ?? 0;
    const conv = convOf(item.productId);
    return {
      key: keyOf(item),
      dispQty: toDispQty(item),
      dispUnit: dispUnit(item),
      dispPrice: toDispPrice(item),
      altUnit: isAlt(item) ? productById[item.productId].secondary_unit : null,
      secondaryUnit: productById[item.productId]?.secondary_unit || null,
      canToggleUnit: conv > 0,
      belowCost: cost > 0 && item.price <= cost,
      cost,
    };
  };
  const cartQtyOf = (pid) => cart.filter(i => i.productId === pid).reduce((s, i) => s + (Number(i.quantity) || 0), 0);
  const qtyText = (p, n) => formatQty(n, p?.unit);
  const flagsOf = (p) => ({
    expired: isExpired(p.id) ? batchExpiry[p.id] : null,
    nearExpiry: !isExpired(p.id) && isNearExpiry(p.id) ? batchExpiry[p.id] : null,
    isLoss: !!marginStatus[p.id]?.isLoss,
  });
  const currency = businessProfile?.currencySymbol || '₹';
  const subGroup = typeGroups.find(g => g.type === paymentMethod) || null;

  const clientPicker = (
    <ClientPicker
      clients={allClients}
      selectedId={selectedClientId}
      onSelect={(id) => setSelectedClientId(id)}
      open={clientOpen && stage === 'items'}
      onOpenChange={(o) => (o ? openClient() : setClientOpen(false))}
      inputRef={clientInputRef}
      currentTenantId={currentTenantId}
      onAdded={(row) => setAddedClients(prev => [...prev, row])}
      onClosed={focusSearch}
      locked={stage === 'payment'}
      billTotal={total}
      editBill={editBill}
      cur={currency}
    />
  );

  return (
    <>
    {outstandingPrompt && (
      <OutstandingPromptModal
        {...outstandingPrompt}
        currency={currency}
        onRecordPayment={onRecordPayment}
        unsurePayment={unsurePayment}
        onCheck={onCheckPayment}
        onClose={() => { setOutstandingPrompt(null); setLastSaved(s => (s ? { ...s, prompt: null } : s)); }}
      />
    )}
    {/* Print receipt (button or Ctrl+P): straight to the print dialog. */}
    {printSale && (
      <CashBillPrint
        sale={printSale}
        business={businessProfile || {}}
        currencySymbol={currency}
        autoPrint
        onClose={() => setPrintSale(null)}
      />
    )}
    {/* Modifier picker (restaurant) */}
    {modPicker && (
      <ModifierSheet
        product={modPicker.product}
        currencySymbol={currency}
        onCancel={() => { setModPicker(null); focusSearch(); }}
        onConfirm={(chosen) => { addToCart(modPicker.product, chosen); setModPicker(null); focusSearch(); }}
      />
    )}

    <div ref={fillRef} data-testid="pos-register" data-stage={stage}
      style={fillHeight ? { height: fillHeight } : undefined}
      className="grid grid-cols-1 lg:grid-cols-[minmax(0,1fr)_360px] xl:grid-cols-[minmax(0,1fr)_392px] gap-2.5 lg:min-h-[520px]">
      <div className="min-w-0 min-h-0 rounded-2xl bg-surface shadow-[0_0_0_1px_var(--color-line)] p-[18px] max-lg:min-h-[60vh]">
        {stage === 'items' && (
          <ItemPane
            searchRef={searchInputRef}
            searchTerm={searchTerm}
            onSearchChange={setSearchTerm}
            onSearchKeyDown={handleSearchKeyDown}
            canCameraScan={canCameraScan}
            onCameraScan={() => setScanOpen(true)}
            categories={productCategories}
            categoryFilter={categoryFilter}
            onCategory={setCategoryFilter}
            items={filteredProducts}
            totalItems={sellableCount}
            stockOf={stockOf}
            lowOf={(p, stock) => stock <= reorderLevel(p)}
            cartQtyOf={cartQtyOf}
            flagsOf={flagsOf}
            qtyText={qtyText}
            topSellers={quickAddProducts}
            showTopSellers={!searchTerm.trim() && cart.length === 0 && categoryFilter === 'ALL'}
            onAdd={(p) => { if (!isOut(p)) { addFromList(p); focusSearch(); } }}
            cursor={cursor}
            cursorLive={cursorLive}
            showGst={!noGst}
          />
        )}
        {stage === 'payment' && (
          <PaymentPane
            clientName={selectedClient?.name || 'Walk-in'}
            itemCount={cart.length}
            money={money}
            owes={clientOwes}
            owedAfter={owedAfter}
            showOwes={!!selectedClient}
            paidNow={paidNow}
            editBill={editBill}
            tiles={tiles}
            method={paymentMethod}
            methodNote={editId ? paymentsOnEdit(editMeta, selectedClientId, paymentMethod) : ''}
            onMethod={chooseTile}
            subAccounts={subGroup}
            paymentAccountId={paymentAccountId}
            onSubAccount={setPaymentAccountId}
            amount={amountReceived}
            onAmount={setAmountReceived}
            amountRef={amountRef}
            chips={amountChips(total, { credit: paymentMethod === 'CREDIT', hasClient: !!selectedClient })}
            onBack={goItems}
            fulfillmentType={fulfillmentType}
            onFulfillment={setFulfillmentType}
            deliveryDetails={deliveryDetails}
            setDeliveryDetails={setDeliveryDetails}
            client={selectedClient}
            serialLines={serialLines}
            lineImeis={lineImeis}
            setImei={setImei}
            unitOf={unitOf}
            accounts={accounts}
            businessProfile={businessProfile}
            total={total}
            saveLabel={saveLabel}
            onSave={handleCompleteSale}
            saveStatus={saveState.status}
            saving={isSubmitting}
            failure={failure}
            failureRef={failureRef}
            onCheckHistory={onOpenSale && unconfirmedSaleRef.current ? () => onOpenSale(unconfirmedSaleRef.current.id) : (onOpenSale ? () => onOpenSale(null) : undefined)}
          />
        )}
        {stage === 'saved' && (
          <SavedPane
            saved={lastSaved}
            onPrint={printSlip}
            onNewSale={newSale}
            onMakeInvoice={onMakeInvoice && lastSaved && !lastSaved.offline ? () => onMakeInvoice(lastSaved.id) : null}
            onOpenHistory={onOpenSale && lastSaved ? () => onOpenSale(lastSaved.id) : null}
            canCollect={!!onRecordPayment}
            onCollect={() => lastSaved?.prompt && setOutstandingPrompt({
              clientId: lastSaved.prompt.clientId,
              clientName: lastSaved.prompt.clientName,
              outstanding: lastSaved.prompt.outstanding,
              excess: lastSaved.prompt.excess,
              paymentMethod: lastSaved.prompt.paymentMethod,
            })}
          />
        )}
      </div>

      <div className="min-w-0 min-h-0 rounded-2xl bg-surface shadow-[0_0_0_1px_var(--color-line)] overflow-hidden">
        <BillPane
          stage={stage}
          cart={cart}
          lineInfo={lineInfo}
          selectedUid={selectedUid}
          onSelect={setSelectedUid}
          onStep={updateQuantity}
          onQtyCommit={setQuantityDirect}
          onPrice={setItemPrice}
          onRemove={removeLine}
          onToggleUnit={toggleLineUnit}
          clientPicker={clientPicker}
          parked={parked}
          onResume={resumeSale}
          onRemoveHeld={(p) => persistParked(parked.filter(x => x.id !== p.id))}
          onHold={holdSale}
          stores={stores}
          storeId={storeId}
          onStore={setStoreId}
          tableLabel={tableLabel}
          onSendKOT={handleSendKOT}
          unsentKOTCount={unsentKOTCount}
          resto={isRestoPOS}
          serviceChargePct={serviceChargePct}
          onServiceCharge={setServiceChargePct}
          splitN={splitN}
          onSplit={setSplitN}
          rows={shownBill.rows}
          total={total}
          shownTotal={shownBill.total}
          note={totalsNote(taxMode)}
          discount={discount}
          onDiscount={setDiscount}
          discountOpen={discountOpen}
          onDiscountOpen={(open, refocus) => (open ? openDiscount() : closeDiscount(refocus))}
          discountRef={discountRef}
          showGst={!noGst}
          belowCostNames={belowCostItems.map(i => i.name)}
          floorWarn={hasFloorWarn}
          isOwner={isOwner}
          onTakePayment={takePayment}
          canPay={canPay}
        />
      </div>
    </div>

    {/* The camera scanner. Commits through commitCode, exactly as a typed
        code does, and stays open so a basket can be scanned in one go. */}
    <ScanSheet open={scanOpen} onClose={() => { setScanOpen(false); focusSearch(); }} onCode={(code) => commitCode(code, true)} />
    </>
  );
};

export default InvoiceBuilder;
