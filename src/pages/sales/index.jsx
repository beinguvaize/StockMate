import React, { useState, useEffect, useRef } from 'react';
import { useLocation, useNavigate } from 'react-router-dom';
import { PageSkeleton } from '../../components/ui/States';
import { useAuth } from '../../context/AuthContext';
import { useTenant } from '../../context/TenantContext';
import { useSales } from '../../hooks/useSales';
import { useInventory } from '../../hooks/useInventory';
import { usePeople } from '../../hooks/usePeople';
import { useNotifications } from '../../context/NotificationContext';
import { ChevronLeft } from 'lucide-react';
import { generateRef, formatCurrency } from '../../lib/utils';
import { daySales } from '../../lib/daySales';
import { useBusinessToday } from '../../hooks/useDashboardReads';
import { Button } from '../../components/ui/button';
import { Tabs } from '../../components/ui/Tabs';
import Dialog from '../../components/ui/Dialog';
import TopBarSlot from '../../components/TopBarSlot';
import TillRefusedBanner from '../../components/sales/TillRefusedBanner';
import HeldDeliveryBanner from '../../components/sales/HeldDeliveryBanner';
import InvoiceBuilder from './components/InvoiceBuilder';
import InvoiceList from './components/InvoiceList';
import SalePrintDispatcher from './components/SalePrintDispatcher';
import SalesReturnForm from './components/SalesReturnForm';
import SalesReturnsList from './components/SalesReturnsList';
import ConvertToInvoiceSheet from './components/ConvertToInvoiceSheet';
import TablesFloor from './components/TablesFloor';
import { useTables } from '../../hooks/useTables';
import { useKOT } from '../../hooks/useKOT';
import { printKOT, kotNotice } from '../../lib/kotPrint';
import { deductRecipeIngredients } from '../../lib/recipeDeduct';
import { counterInvoiceGst } from '../../lib/counterInvoice';
import { shadowCounterInvoice } from '../../lib/rustcore/savedShadow';
import { serverWroteInvoice } from '../../lib/serverInvoice';
import { deliveryFieldsOf, heldDeliveryStore, sendDeliveryDetails } from '../../lib/deliveryDetails';
import { editMetaOf } from './lib/editMeta';
import { supabase } from '../../lib/supabase';
import { readHandoff, saleIsConversion, markFailedWords } from '../../lib/convertHandoff';
import { classifyWrite, withStatus } from '../../lib/serverReach';
import { useEstimates } from '../../hooks/useEstimates';
import { useOrders } from '../../hooks/useOrders';
import { markUnsaved } from '../../lib/unsavedWork';
import DeleteBillDialog from '../../components/sales/DeleteBillDialog';
import { billBlocks, billRef } from '../../lib/billDelete';
import { knownBalance } from '../../components/clients/paymentActions';
import { isElectron } from '../../lib/offline/hookAdapter';
import { NO_HOLD } from '../../lib/moneyGate';
import { editToastMessage } from './lib/saleSaveOutcome';
import { receiptMoveLine, ownReducedLine, paidKeptLine } from './lib/receiptMoveLine';
import { posSaveFailure } from './lib/posSaveFailure';
import useReturnRefunds from './lib/useReturnRefunds';
import { runDispatch } from './lib/billDispatch';
import ReverseCollectionProvider from '../../components/sales/ReverseCollectionProvider';
import { convertWithCustomer } from './lib/convertCustomer';
import { useHandedClient } from './lib/useHandedClient';
import HandedClientWait from './components/HandedClientWait';

const SalesPage = () => {
  // Maximize window to full-screen in Electron (POS kiosk mode).
  // Cleanup restores on navigate-away. OS leave-full-screen event (e.g. Esc
  // on macOS) is handled in main.cjs → sends kioskChange to AppLayout.
  useEffect(() => {
    if (!window.electron?.window) return;
    window.electron.window.setKiosk(true);
    return () => window.electron.window.setKiosk(false);
  }, []);

  // Sale picked for GST-invoice conversion. When set, the ConvertToInvoiceSheet
  // modal opens and collects customer / GSTIN info before firing the RPC.
  const [convertSale, setConvertSale] = useState(null);
  const [convertSubmitting, setConvertSubmitting] = useState(false);
  const convertKept = useRef(null); // lib/convertCustomer
  const { addNotification } = useNotifications();
  const { hasPermission, currentUser, isOwner } = useAuth();
  const location = useLocation();
  const navigate = useNavigate();
  const { currentTenantId, businessProfile, currentTenant, businessType, isModuleOn } = useTenant();
  const isResto = businessType === 'RESTAURANT';
  // Non-restaurant tenants have no floor tables — skip that fetch entirely.
  const tablesApi = useTables(currentTenantId, isResto);

  // Estimate / order → POS handoff: read items stashed by the Estimates or
  // Orders page, map them to InvoiceBuilder cart lines, consume the stash
  // once (lib/convertHandoff). The estimate is marked Billed, or the order
  // moved to Invoiced, only after the sale is saved (convertAddSale below).
  const [handoff] = useState(() => {
    try {
      const raw = sessionStorage.getItem('estimate_cart');
      if (!raw) return null;
      sessionStorage.removeItem('estimate_cart');
      return readHandoff(raw);
    } catch { return null; }
  });
  const estimateCart = handoff?.cart || null;
  const [convertSource, setConvertSource] = useState(() => handoff?.source || null);
  // Only load estimates / orders when there is one to mark.
  const { setStatus: setEstimateStatus } = useEstimates(convertSource?.kind === 'estimate' ? currentTenantId : null);
  const { advanceStatus: advanceOrderStatus } = useOrders(convertSource?.kind === 'order' ? currentTenantId : null);
  const { createTicket } = useKOT(currentTenantId);
  // The table whose tab is currently open in the builder (restaurant only).
  const [activeTable, setActiveTable] = useState(null); // { table, tab }

  // Fire a kitchen order ticket for the active table, then print it.
  const sendTableKOT = async (items) => {
    const { data, error } = await createTicket({
      tableId: activeTable?.table?.id || null,
      tableLabel: activeTable?.table?.label || null,
      items,
    });
    if (error) { addNotification('KOT failed: ' + error.message, 'error'); return false; }
    let printed = false;
    try {
      printed = printKOT(data) !== false;
    } catch (err) {
      console.error('[KOT] print failed:', err);
    }
    const notice = kotNotice(data.ticket_no, printed);
    addNotification(notice.text, notice.type, printed ? undefined : 15000);
    // The ticket exists either way: mark the lines fired so a retry does not
    // create a second ticket for the same dishes.
    return true;
  };
  const { sales, clients, invoices, salesReturns, placeSale, editSale, dispatchSale, createInvoice, updateInvoiceDelivery, deleteSale: removeSale, settleSale, processSalesReturn, reverseSalesReturn, convertSaleToInvoice, loading: salesLoading, stale: salesStale, refetch: refetchSales, moneyHold: salesHold = NO_HOLD } = useSales(currentTenantId, { plan: currentTenant?.plan || 'STARTER' });

  // Delivery details that could not reach their bill's invoice yet (the bill
  // still uploading, offline, no invoice row): kept on this device, shown
  // with Try again (lib/deliveryDetails). Never dropped on their own.
  const heldStore = React.useMemo(
    () => heldDeliveryStore(typeof localStorage !== 'undefined' ? localStorage : null, currentTenantId),
    [currentTenantId],
  );
  const [heldDelivery, setHeldDelivery] = useState(() => heldStore.list());
  const [heldBusy, setHeldBusy] = useState(null);
  useEffect(() => { setHeldDelivery(heldStore.list()); }, [heldStore]);
  const sendDelivery = async (entry) => {
    setHeldBusy(entry.invoiceId);
    try {
      return await sendDeliveryDetails({
        update: updateInvoiceDelivery,
        held: heldStore,
        notify: (words) => addNotification(words, 'error', 12000),
      }, entry);
    } finally {
      setHeldBusy(null);
      setHeldDelivery(heldStore.list());
    }
  };

  // Wrap placeSale: auto-create invoice for credit sales (settlement) and
  // delivery sales (van dispatch queue), or both when combined.
  const addSale = async (saleData) => {
    const result = await placeSale(saleData);
    if (result?.error) return result;

    // R5: restaurant dish sale → deduct BOM ingredients from stock.
    if (isResto && isModuleOn('recipe_deduct')) {
      try {
        const { deducted } = await deductRecipeIngredients(currentTenantId, saleData.items || []);
        if (deducted > 0) refetchInventory?.();
      } catch (e) { console.error('[recipeDeduct] failed:', e); }
    }

    const isCredit   = saleData.paymentMethod === 'CREDIT';
    const isDelivery = saleData.fulfillmentType === 'DELIVERY';
    const hasClient  = saleData.clientId && saleData.clientId !== 'WALKIN';

    // process_sale ALREADY writes the invoice when there is a named client and
    // money outstanding -- id 'INV-' || sale id. Creating another one here gave
    // every credit sale two invoices: the server's, correct, and this one with
    // its own id, so the ON CONFLICT (id) guard in process_sale never fired.
    // Six sales carried duplicates before this was caught, and a client
    // statement billed both.
    //
    // So only create when the server did not. Since 20270176 the server also
    // writes it, PAID, for a named client's bill paid in full; before that a
    // paid delivery had no server invoice. A paid bill of a named client asks
    // the server (lib/serverInvoice), so the page is right before and after
    // the migration. When the server did create one, add the delivery details
    // to THAT row instead of writing a second document.
    const totalAmount   = Number(saleData.totalAmount ?? result?.totalAmount ?? 0);
    const paidAmount    = Number(saleData.paidAmount ?? (isCredit ? 0 : totalAmount));
    const mayCreate     = (isCredit && hasClient) || isDelivery;
    const serverInvoiced = mayCreate && await serverWroteInvoice({
      hasClient: Boolean(hasClient),
      owes: (totalAmount - paidAmount) > 0.005,
      queued: Boolean(result?.queued),
      probe: async () => {
        const { data, error } = await supabase.from('invoices').select('id')
          .eq('tenant_id', currentTenantId).eq('id', `INV-${result.id}`).maybeSingle();
        if (error) throw error;
        return !!data;
      },
    });

    const needsInvoice = mayCreate && !serverInvoiced;

    if (serverInvoiced && isDelivery) {
      // Not awaited: a bill still uploading makes this wait (bounded) for the
      // sync, and the sale itself is already saved. A failure is said and the
      // details are kept with Try again (HeldDeliveryBanner).
      sendDelivery({ invoiceId: `INV-${result.id}`, saleId: result.id, fields: deliveryFieldsOf(saleData) })
        .catch((err) => console.error('[delivery] sending delivery details failed:', err));
    }

    if (needsInvoice) {
      const client = handed.clients.find(c => c.id === saleData.clientId);
      // The same taxable value and GST the sale was saved with (a bill is a
      // sales row AND an invoices row; GSTR-3B reads this invoice first).
      const gst = counterInvoiceGst(saleData, {
        businessState: businessProfile?.state || '',
        clientState: client?.state || '',
        taxMode: businessProfile?.tax_mode || 'EXCLUSIVE',
      });
      shadowCounterInvoice(currentTenantId, saleData, businessProfile?.tax_mode, gst);

      await createInvoice({
        sale_id:         result.id,
        client_id:       saleData.clientId,
        client_name:     client?.name || 'Walk-in',
        items:           gst.items,
        subtotal:        gst.subtotal,
        taxable_amount:  gst.taxable,
        tax_total:       gst.totalTax,
        cgst_amount:     gst.cgst,
        sgst_amount:     gst.sgst,
        igst_amount:     gst.igst,
        is_interstate:   gst.isInterstate,
        round_off:       gst.roundOff,
        grand_total:     gst.grandTotal,
        paid_amount:     isCredit ? 0 : gst.grandTotal,
        payment_status:  isCredit ? 'UNPAID' : 'PAID',
        // Delivery tracking
        delivery_required: isDelivery,
        delivery_status:   isDelivery ? 'PENDING' : null,
        delivery_address:  isDelivery ? (saleData.deliveryAddress || null) : null,
        delivery_zone:     isDelivery ? (saleData.deliveryZone    || null) : null,
        delivery_date:     isDelivery ? (saleData.deliveryDate    || null) : null,
        delivery_notes:    isDelivery ? (saleData.deliveryNotes   || null) : null,
        delivery_fee:      isDelivery ? (saleData.deliveryFee     || 0)    : 0,
      });
    }

    // Only the sold products' stock, from the server -- not the catalogue.
    // A sale queued offline is not on the server yet: re-read the local copy
    // exactly as before. A failed targeted read falls back to the full one.
    if (result?.queued) refetchInventory();
    else {
      refreshStock((saleData.items || []).map((i) => i.productId || i.id))
        .then((r) => { if (!r.ok) refetchInventory(); });
    }
    return result;
  };

  // A sale rung from an estimate or order: save the sale first; only when it
  // saved, mark the estimate Billed / move the order to Invoiced. A failed
  // mark never fails the sale: it is said plainly, with the server's reason.
  const convertAddSale = async (saleData) => {
    const result = await addSale(saleData);
    if (result?.error || !saleIsConversion(convertSource, saleData)) return result;
    const src = convertSource;
    setConvertSource(null); // one sale per handoff
    const saleId = result?.id || saleData.id || null;
    let res;
    try {
      res = src.kind === 'estimate'
        ? await setEstimateStatus(src.id, 'CONVERTED', saleId ? { converted_sale_id: saleId } : {})
        : await advanceOrderStatus(src.id, 'INVOICED', { saleId });
    } catch (e) { res = { error: e }; }
    if (res?.error) {
      const f = classifyWrite(res.error, { noun: 'status' });
      const why = f.maySaved ? `${f.title}. It may have been saved; check before trying again. ${f.detail}` : f.detail;
      console.error('[convert] marking billed failed', res.error);
      addNotification(markFailedWords(src, why), 'error', 10000);
    }
    return result;
  };
  const { products, inventoryBalances, inventoryLocations, loading: productsLoading, refetch: refetchInventory, refreshStock } = useInventory(currentTenantId);
  // Stores where POS sales are rung (warehouses/branches, not vehicles).
  const posStores = (inventoryLocations || []).filter(l => (l.type || 'WAREHOUSE') !== 'VEHICLE' && !l.deleted_at);
  const { users: staff = [], recordClientPayment, unsurePayment, checkClientPayment, refetch: refetchPeople } = usePeople(currentTenantId);

  const [activeTab, setActiveTab] = useState('pos'); // 'tables' | 'pos' | 'history' | 'returns'
  // The register's payment step is open. The tabs and banners stay (the
  // redesigned register keeps the bill in view, no full-page checkout); this
  // only holds back an update reload while a payment is being taken.
  const [checkoutOpen, setCheckoutOpen] = useState(false);
  // The payment step is open: no update reload under it (lib/swUpdate.js).
  useEffect(() => { markUnsaved('pos-checkout', checkoutOpen); }, [checkoutOpen]);
  useEffect(() => () => markUnsaved('pos-checkout', false), []);
  const [printingSale, setPrintingSale] = useState(null);

  // Sale being edited → opens the POS builder prefilled. editCart maps the
  // stored sale.items shape onto InvoiceBuilder cart lines.
  const [editingSale, setEditingSale] = useState(null);
  const editCart = React.useMemo(() => {
    if (!editingSale) return null;
    return (editingSale.items || []).map(it => {
      const pid = it.productId || it.id;
      return {
        uid: pid, productId: pid, name: it.name || it.productName || 'Item',
        basePrice: Number(it.rate ?? it.price ?? 0), price: Number(it.rate ?? it.price ?? 0),
        quantity: Number(it.quantity) || 1, taxRate: Number(it.taxRate ?? it.tax_rate ?? 0),
        modifiers: [], modLabel: null,
      };
    });
  }, [editingSale]);
  const editMeta = React.useMemo(() => editMetaOf(editingSale), [editingSale]);

  const returnedSaleIds = React.useMemo(
    () => new Set((salesReturns || []).map(r => r.sale_id).filter(Boolean)),
    [salesReturns]
  );

  const startEdit = (sale) => { setEditingSale(sale); setActiveTab('pos'); };

  // From the Client Account (W1, W4): "Open bill" opens its panel on History;
  // "Edit bill" opens it in the editor, and the bar's button takes the person
  // back to the account, where the bill's row comes into view. Read once,
  // then cleared so a reload or Back does not reopen it.
  const [handBack, setHandBack] = useState(() => location.state?.back || null);
  const [openSaleId, setOpenSaleId] = useState(() => location.state?.openSaleId || null);
  const [pendingEditId, setPendingEditId] = useState(() => location.state?.editSaleId || null);
  useEffect(() => {
    if (location.state?.openSaleId || location.state?.editSaleId) {
      navigate(location.pathname, { replace: true, state: null });
    }
    if (location.state?.openSaleId) setActiveTab('history');
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once, on arrival
  }, []);
  useEffect(() => {
    if (!pendingEditId) return;
    const s = (sales || []).find(x => x.id === pendingEditId);
    if (s) { setPendingEditId(null); startEdit(s); }
  }, [pendingEditId, sales]);
  const goBack = () => {
    const b = handBack;
    setHandBack(null);
    setEditingSale(null);
    navigate(b.to, { state: { focusRow: b.focusRow } });
  };

  // Delete bill (Client Account W3): the explaining dialog, then delete_sale.
  // Needs the Sales edit right (the server checks it too) and the server
  // itself: held offline on the desktop, and while the list is a saved copy.
  const canEditSales = hasPermission('sales', 'edit') !== false;
  const [deletingSale, setDeletingSale] = useState(null);
  const blocksFor = (sale) => billBlocks(sale, {
    invoices, returnedSaleIds, canEdit: canEditSales, hold: salesHold,
    offline: isElectron() && typeof navigator !== 'undefined' && navigator.onLine === false,
  });
  const firstStore = React.useMemo(() => {
    const ws = (inventoryLocations || []).filter(l => (l.type || 'WAREHOUSE') === 'WAREHOUSE' && !l.deleted_at);
    return [...ws].sort((a, b) => String(a.created_at || '').localeCompare(String(b.created_at || '')))[0]?.name || '';
  }, [inventoryLocations]);
  const handleEditSale = async (saleData) => {
    const result = await editSale(editingSale.id, saleData);
    // The payment step shows the error card (InvoiceBuilder); a toast only
    // when there is no card for it, so a refusal is said once.
    const toast = editToastMessage(result, posSaveFailure);
    if (toast) addNotification(toast, 'error');
    // Client receipt money the lower total no longer holds (20270233): say
    // where it went. Needs edit_sale's answer on the result (`respread`);
    // useSales.editSale does not pass it on yet, so this stays quiet until it does.
    const moved = !result?.error && receiptMoveLine(result?.respread, {
      clientName: clients.find(c => c.id === result?.respread?.client_id)?.name,
      cur: businessProfile?.currencySymbol || '₹',
    });
    if (moved) addNotification(moved, 'info');
    const back = !result?.error && ownReducedLine(result?.respread, { cur: businessProfile?.currencySymbol || '₹' });
    if (back) addNotification(back, 'info');
    // A credit bill's paid comes from the client's payments (20270236).
    const kept = !result?.error && paidKeptLine(result?.respread, {
      clientName: clients.find(c => c.id === result?.respread?.client_id)?.name,
      cur: businessProfile?.currencySymbol || '₹',
    });
    if (kept) addNotification(kept, 'info');
    return result;
  };

  // Restaurant: land on the floor (tables) view by default, once.
  const restoDefaulted = React.useRef(false);
  React.useEffect(() => {
    if (isResto && !restoDefaulted.current) {
      restoDefaulted.current = true;
      setActiveTab('tables');
    }
  }, [isResto]);

  // Open (or resume) a table's tab → bind it to the builder.
  const openTable = async (table, existingTab) => {
    let tab = existingTab;
    if (!tab) {
      const { data, error } = await tablesApi.openTab(table.id);
      if (error) { addNotification('Could not open table: ' + error.message, 'error'); return; }
      tab = data;
    }
    setActiveTable({ table, tab });
    setActiveTab('pos');
  };

  // Persist the builder's cart back onto the open tab.
  const persistTabCart = React.useCallback((cart) => {
    if (activeTable?.tab?.id) tablesApi.saveTab(activeTable.tab.id, cart);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [activeTable]);

  // After a table sale is placed, close the tab and return to the floor.
  const placeTableSale = async (saleData) => {
    const result = await addSale(saleData);
    if (!result?.error && activeTable?.tab?.id) {
      await tablesApi.settleTab(activeTable.tab.id, result.id || null);
      setActiveTable(null);
      setActiveTab('tables');
    }
    return result;
  };

  // Cash return and refund: the Return items form, Undo return's refusal,
  // the refund slip (lib/useReturnRefunds). One return id per opened form.
  const refundFlow = useReturnRefunds({
    tenantId: currentTenantId, userId: currentUser?.id, isOwner: !!isOwner,
    sales, clients, invoices, salesReturns, processSalesReturn, reverseSalesReturn,
    refetchSales, addNotification, navigate, business: businessProfile || {},
    cur: businessProfile?.currencySymbol || '₹',
  });
  const returnSale = refundFlow.returnSale;

  // Fast-moving products — rank by total quantity sold over the recent
  // sales window so the POS "Quick add" tiles surface what actually moves.
  const topSellingIds = React.useMemo(() => {
    const cutoff = Date.now() - 60 * 86400000; // last 60 days
    const qty = {};
    (sales || []).forEach(s => {
      const t = new Date(s.created_at || s.date).getTime();
      if (!isNaN(t) && t < cutoff) return;
      (Array.isArray(s.items) ? s.items : []).forEach(i => {
        const id = i.id || i.productId;
        if (!id) return;
        qty[id] = (qty[id] || 0) + (Number(i.quantity) || 0);
      });
    });
    return Object.entries(qty).sort((a, b) => b[1] - a[1]).map(([id]) => id);
  }, [sales]);

  const printSale = (sale) => setPrintingSale(sale);
  const printingClient = printingSale
    ? clients.find(c => c.id === (printingSale.shopId ?? printingSale.shop_id ?? printingSale.clientId)) || null
    : null;

  const isLoading = salesLoading || productsLoading;

  // Today's stats
  const today = useBusinessToday();
  const todayStats = React.useMemo(() => daySales(sales, today), [sales, today]);

  // Timeout guard: if loading for >10s, break out and render with whatever data is available
  const [loadTimeout, setLoadTimeout] = React.useState(false);
  React.useEffect(() => {
    if (!isLoading) { setLoadTimeout(false); return; }
    const t = setTimeout(() => setLoadTimeout(true), 10000);
    return () => clearTimeout(t);
  }, [isLoading]);

  // The client an estimate or order handed over: the bill opens once they are known.
  const handed = useHandedClient(handoff?.clientId || null, {
    clients, tenantId: currentTenantId, opening: !isLoading || loadTimeout,
  });

  if (isLoading && !loadTimeout) return <PageSkeleton cards={3} rows={8} />;

  // Today's figures sit in the shell's top bar (TopBarSlot); between the
  // phone and desktop widths the top bar is hidden, so they show above the
  // tabs there instead, as they did before.
  const todayFigures = (
    <div className="flex items-center gap-3.5 text-[12.5px] text-body whitespace-nowrap [&>span+span]:pl-3.5 [&>span+span]:border-l [&>span+span]:border-sep" title="Today so far">
      <span>Today <b className="font-tight text-[13px] font-semibold text-ink tabular-nums">{formatCurrency(todayStats.revenue)}</b></span>
      <span><b className="font-tight text-[13px] font-semibold text-ink tabular-nums">{todayStats.count}</b> {todayStats.count === 1 ? 'bill' : 'bills'}</span>
      {todayStats.count > 0 && (
        <span>avg <b className="font-tight text-[13px] font-semibold text-ink tabular-nums">{formatCurrency(todayStats.avg)}</b></span>
      )}
    </div>
  );

  const tabItems = [
    ...(isResto ? [{ key: 'tables', label: 'Tables' }] : []),
    { key: 'pos', label: isResto ? 'Order' : 'New sale' },
    { key: 'history', label: 'History', count: (sales || []).length.toLocaleString('en-IN') },
    { key: 'returns', label: 'Returns', count: (salesReturns || []).length.toLocaleString('en-IN') },
  ];

  return (
    <ReverseCollectionProvider tenantId={currentTenantId} userId={currentUser?.id} sales={sales} clients={clients}
      editSaleId={editingSale?.id || null} cur={businessProfile?.currencySymbol || '₹'}
      refetchSales={refetchSales} refetchPeople={refetchPeople} addNotification={addNotification}>
    <div className="flex flex-col">
      <TopBarSlot>{todayFigures}</TopBarSlot>
      <div className="hidden sm:flex md:hidden mb-3">{todayFigures}</div>

      {/* The register keeps its tabs on screen in every step. */}
      <Tabs
        ariaLabel="Sales"
        className="m-rise mb-[18px] -mt-1 overflow-x-auto no-scrollbar"
        items={tabItems}
        value={activeTab}
        onChange={(k) => { if (k === 'tables') setActiveTable(null); setActiveTab(k); }}
      />

      {/* Desktop till bills refused by the server (owner only; none for a shop without a till). */}
      <TillRefusedBanner />

      {/* Delivery details not on their invoice yet: kept here, Try again. */}
      <HeldDeliveryBanner held={heldDelivery} busy={heldBusy}
        onRetry={(h) => { sendDelivery(h).catch((err) => console.error('[delivery] retry failed:', err)); }}
        onDiscard={(h) => setHeldDelivery(heldStore.release(h.invoiceId))} />

      {/* The save went through; reading it back did not. Say so, and offer
          the full re-read, rather than leaving the list quietly behind. */}
      {salesStale && (
        <div role="status" className="mb-3 flex items-center justify-between gap-3 rounded-xl border border-sep px-3.5 py-2.5 text-[12.5px] text-body">
          <span>{salesStale}</span>
          <button type="button" onClick={() => refetchSales()} className="shrink-0 font-semibold text-ink underline underline-offset-2">
            Refresh
          </button>
        </div>
      )}

      <div>
        {isResto && activeTab === 'tables' ? (
          <TablesFloor
            tables={tablesApi.tables}
            openTabs={tablesApi.openTabs}
            tabTotal={tablesApi.tabTotal}
            onOpenTable={openTable}
            addTable={tablesApi.addTable}
            deleteTable={tablesApi.deleteTable}
            transferTab={tablesApi.transferTab}
            mergeTabs={tablesApi.mergeTabs}
            updateTable={tablesApi.updateTable}
            currencySymbol={businessProfile?.currencySymbol || '₹'}
          />
        ) : activeTab === 'pos' ? (
          <>
            {isResto && activeTable && (
              <div className="m-rise flex items-center justify-between gap-3 mb-3 px-4 py-2.5 rounded-xl bg-amber-soft">
                <span className="font-tight text-[13.5px] font-semibold text-ink">Table {activeTable.table.label}</span>
                <Button variant="link" size="xs" className="px-0"
                  onClick={() => { setActiveTable(null); setActiveTab('tables'); }}>
                  <ChevronLeft /> Back to floor
                </Button>
              </div>
            )}
            {editingSale && (
              <div className="m-rise flex items-center justify-between gap-3 mb-3 px-4 py-2.5 rounded-xl bg-amber-soft">
                <span className="text-[13px] text-ink-2">
                  <b className="font-tight font-semibold text-ink">Editing sale #{String(editingSale.id).split('-').pop()}</b>
                  {handBack ? <span className="text-body"> from {handBack.name}&apos;s account, stock and balance re-sync on save</span>
                    : <span className="text-body">, stock and balance re-sync on save</span>}
                </span>
                {handBack ? (
                  <Button variant="secondary" size="xs" className="bg-surface" onClick={goBack}>
                    <ChevronLeft /> Back to {handBack.name}
                  </Button>
                ) : (
                  <Button variant="secondary" size="xs" className="bg-surface"
                    onClick={() => { setEditingSale(null); setActiveTab('history'); }}>
                    Cancel edit
                  </Button>
                )}
              </div>
            )}
            {handed.waiting && !editingSale && !activeTable ? (
              <HandedClientWait kind={handoff?.source?.kind} why={handed.why} onRetry={handed.retry} onWalkIn={handed.openWalkIn} />
            ) : (
            <InvoiceBuilder
              key={editingSale?.id || activeTable?.tab?.id || (estimateCart ? 'estimate' : 'walkin')}
              products={products}
              inventoryBalances={inventoryBalances}
              clients={handed.clients}
              onPlaceSale={editingSale ? handleEditSale : (isResto && activeTable ? placeTableSale : (convertSource ? convertAddSale : addSale))}
              currentTenantId={currentTenantId}
              taxMode={businessProfile?.tax_mode || 'EXCLUSIVE'}
              businessProfile={businessProfile}
              topSellingIds={topSellingIds}
              stores={posStores}
              initialCart={editCart || activeTable?.tab?.cart || estimateCart || null}
              initialClientId={!editingSale && !activeTable ? handed.clientId : null}
              onCartChange={isResto && activeTable ? persistTabCart : null}
              tableLabel={activeTable?.table?.label || null}
              onSendKOT={isResto && activeTable ? sendTableKOT : null}
              businessType={businessType}
              scaleOn={isModuleOn('supermarket')}
              editId={editingSale?.id || null}
              editMeta={editMeta}
              onEditDone={() => { if (handBack) goBack(); else { setEditingSale(null); setActiveTab('history'); } }}
              onRecordPayment={recordClientPayment}
              unsurePayment={unsurePayment}
              onCheckPayment={async (clientId) => {
                const result = await checkClientPayment(clientId);
                refetchSales();   // the register's own client list, behind the answer
                return result;
              }}
              onCheckoutChange={setCheckoutOpen}
              onOpenSale={(id) => { setOpenSaleId(id); setActiveTab('history'); }}
              onMakeInvoice={(id) => {
                // The sale row is in the list once it is read back; until then
                // (just queued, offline) open it in History instead.
                const sale = (sales || []).find(x => x.id === id);
                if (sale) setConvertSale(sale);
                else { setOpenSaleId(id); setActiveTab('history'); }
              }}
            />
            )}
          </>
        ) : activeTab === 'history' ? (
          <InvoiceList
            tenantId={currentTenantId}
            sales={sales}
            clients={clients}
            staff={staff}
            products={products}
            invoices={invoices}
            returnedSaleIds={returnedSaleIds}
            onDelete={canEditSales ? setDeletingSale : null}
            blocksFor={blocksFor}
            initialDetailId={openSaleId}
            onSettle={settleSale}
            onPrint={printSale}
            onReturn={refundFlow.openReturn}
            onEdit={startEdit}
            onDispatch={(saleId) => runDispatch(saleId, { dispatchSale, notify: addNotification, reread: refetchSales })}
            onConvertToInvoice={(sale) => setConvertSale(sale)}
          />
        ) : (
          <SalesReturnsList returns={salesReturns} onReverse={refundFlow.undo} paidBack={refundFlow.paidBack} />
        )}
      </div>

      {/* Convert to GST Invoice Modal — collects customer/GSTIN before RPC */}
      <Dialog
        open={!!convertSale}
        onClose={() => !convertSubmitting && setConvertSale(null)}
        width={540}
        title="Issue GST tax invoice"
        subtitle={convertSale
          ? `From sale ${convertSale.id?.slice(0, 12) || ''} · ${formatCurrency(convertSale.totalAmount ?? convertSale.total_amount ?? 0)}`
          : ''}
      >
        {convertSale && (
          <ConvertToInvoiceSheet
            sale={convertSale}
            clients={clients}
            submitting={convertSubmitting}
            onCancel={() => setConvertSale(null)}
            onSubmit={async (form) => {
              setConvertSubmitting(true);
              try {
                const result = await convertWithCustomer({
                  saleId: convertSale.id,
                  form,
                  kept: convertKept,
                  newId: () => generateRef('CLI'),
                  look: async (id) => {
                    try {
                      const { data, error } = await supabase.from('clients').select('deleted_at').eq('id', id).maybeSingle();
                      if (error) return 'unknown';
                      if (!data) return 'absent';
                      return data.deleted_at ? 'deleted' : 'listed';
                    } catch { return 'unknown'; }
                  },
                  addCustomer: async (id) => {
                    let error;
                    try {
                      ({ error } = withStatus(await supabase
                        .from('clients')
                        .insert({
                          id,
                          tenant_id:           currentTenantId,
                          name:                form.name,
                          phone:               form.phone || null,
                          address:             form.address || null,
                          gst_no:              form.gstin,
                          gstin:               form.gstin,
                          state:               form.place_of_supply || null,
                          outstanding_balance: 0,
                        })));
                    } catch (e) { error = e; }
                    // eslint-disable-next-line no-console
                    if (error) console.warn('[convert] client auto-create failed (non-fatal)', error);
                    return error || null;
                  },
                  onLeftBehind: (sure) => addNotification?.(sure
                    ? `${form.name} was added to your customers, but is not on a GST invoice. Delete them in Clients if you do not need them.`
                    : `It could not be confirmed whether ${form.name} was added to your customers. Look in Clients.`, 'warning'),
                  convert: (clientId) => convertSaleToInvoice(convertSale.id, {
                    client_id:        clientId,
                    client_name:      form.name,
                    gstin:            form.gstin,
                    address:          form.address,
                    phone:            form.phone,
                    place_of_supply:  form.place_of_supply,
                    due_days:         form.due_days,
                    notes:            form.notes,
                  }),
                });
                addNotification?.(
                  result.already_existed
                    ? `Already converted: ${result.invoice_number}`
                    : `Invoice ${result.invoice_number} created`,
                  'SYSTEM UPDATE'
                );
                setConvertSale(null);
              } finally {
                setConvertSubmitting(false);
              }
            }}
          />
        )}
      </Dialog>

      {/* Sales Return Modal */}
      <Dialog
        open={!!returnSale}
        onClose={refundFlow.closeReturn}
        width={600}
        title="Return items"
        subtitle="Credit note. Returned items go back into stock."
      >
        {returnSale && (
          <SalesReturnForm
            sale={returnSale}
            clients={clients}
            products={products}
            onSave={refundFlow.submit}
            loading={refundFlow.loading}
            taxMode={businessProfile?.tax_mode || 'EXCLUSIVE'}
            onCancel={refundFlow.closeReturn}
            {...refundFlow.formProps}
          />
        )}
      </Dialog>
      {refundFlow.overlays}

      <DeleteBillDialog sale={deletingSale}
        clientName={(clients || []).find(c => c.id === (deletingSale?.shopId ?? deletingSale?.clientId))?.name || ''}
        balance={knownBalance((clients || []).find(c => c.id === (deletingSale?.shopId ?? deletingSale?.clientId)))}
        store={firstStore} cur={businessProfile?.currencySymbol || '₹'}
        deleteSale={removeSale}
        onClose={() => setDeletingSale(null)}
        onReread={async () => { await refetchSales(); }}
        onDone={(sale) => {
          setDeletingSale(null);
          const n = new Set((sale.items || []).map(i => i.productId || i.product_id || i.id).filter(Boolean)).size;
          addNotification(`Bill ${billRef(sale.id)} deleted.${n ? ` ${n} ${n === 1 ? 'product is' : 'products are'} back in stock.` : ''}`, 'success');
          refetchInventory?.();
        }} />

      {printingSale && (
        <SalePrintDispatcher
          sale={printingSale}
          client={printingClient}
          business={businessProfile || {}}
          onClose={() => setPrintingSale(null)}
        />
      )}
    </div>
    </ReverseCollectionProvider>
  );
};

export default SalesPage;
