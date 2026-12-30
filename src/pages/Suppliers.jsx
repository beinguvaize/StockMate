import React, { useMemo, useState } from 'react';
import { NO_FRESHNESS, NO_HOLD } from '../lib/moneyGate';
import { useNavigate } from 'react-router-dom';
import { useAuth } from '../context/AuthContext';
import { useTenant } from '../context/TenantContext';
import { useNotifications } from '../context/NotificationContext';
import { usePeople } from '../hooks/usePeople';
import { usePurchases } from '../hooks/usePurchases';
import { usePayCheck } from '../hooks/usePayCheck';
import { useOpenedLines, useReadBeforePay } from '../hooks/useOpenedLines';
import { supplierKey } from '../lib/billPaymentNotes';
import { useSupplierPayCheck } from '../hooks/useSupplierPayCheck';
import { useWaitingPurchases } from '../hooks/useWaitingPurchases';
import useSupplierBillsAnswer from '../hooks/useSupplierBillsAnswer';
import { RefreshFailedStrip } from '../components/UpdatingState';
import { todayISOInAppTZ } from '../lib/utils';
import { classifyWrite } from '../lib/serverReach';
import { decoratedSupplierBills, supplierRows, supplierKpis, goneSupplierBills } from '../lib/supplierView';
import { unplacedRows } from '../lib/supplierMatch';
import SupplierWorkspace from '../components/suppliers/SupplierWorkspace';
import SupplierPanel from '../components/suppliers/SupplierPanel';
import SupplierForm from '../components/suppliers/SupplierForm';
import { refusedHold } from '../lib/waitingSupplierPayments';
import { WaitingPayments } from '../components/suppliers/WaitingPayments';
import PaySupplierDialog from '../components/suppliers/PaySupplierDialog';
import { payHold, STOPPED } from '../components/suppliers/payOutcome';
import { HoldConfirmDialog, DeleteSupplierWarning, UncheckedNote, rupees } from '../components/suppliers/parts';

const NONE_WAITING = [];

/**
 * Suppliers (web redesign, approved mockups suppliers-01 … 04, 06, 11 … 13).
 *
 * The list, the supplier panel, Add / Edit / Delete supplier and Pay. Money
 * writes are the existing server functions only: Pay calls usePurchases'
 * paySupplier (settle_supplier_payment), the same call the ledger page makes.
 */
export default function Suppliers() {
  const navigate = useNavigate();
  const { hasPermission } = useAuth();
  const { currentTenantId, businessProfile } = useTenant();
  const { addNotification, removeNotification } = useNotifications();
  const people = usePeople(currentTenantId);
  const { suppliers, addSupplier, updateSupplier, deleteSupplier, loading: peopleLoading } = people;
  const buys = usePurchases(currentTenantId);
  const { purchases, purchaseReturns = [], supplierPayments = [], paySupplier, waitingPayments = NONE_WAITING, takeBackPayment, refetch, loading: purLoading, freshness = NO_FRESHNESS, moneyHold = NO_HOLD } = buys;
  const cur = businessProfile?.currencySymbol || '₹';
  const today = todayISOInAppTZ();

  // The ledger checks purchases/edit before it offers a payment; the list and
  // panel now do the same. Edit and delete keep their suppliers permissions.
  const canPay = hasPermission?.('purchases', 'edit') !== false;
  const canEdit = !!hasPermission?.('suppliers', 'edit');
  const canDelete = !!hasPermission?.('suppliers', 'delete');

  const decorated = useMemo(() => decoratedSupplierBills({ suppliers, purchases, payments: supplierPayments, waitingPayments, today }),
    [suppliers, purchases, supplierPayments, waitingPayments, today]);
  const rows = useMemo(() => supplierRows({ suppliers, purchases, supplierPayments, purchaseReturns, decorated, waitingPayments }),
    [suppliers, purchases, supplierPayments, purchaseReturns, decorated, waitingPayments]);
  const kpis = useMemo(() => supplierKpis({ rows, suppliers, purchases, supplierPayments }),
    [rows, suppliers, purchases, supplierPayments]);

  const unplaced = useMemo(() => unplacedRows(purchases, suppliers), [purchases, suppliers]);
  // Only from the server's answer for both lists: beside an empty saved copy
  // every bill would look like one of these.
  const answer = useSupplierBillsAnswer(currentTenantId, people, buys);
  const gone = useMemo(() => (answer === 'answered' ? goneSupplierBills(decorated, suppliers) : []),
    [answer, decorated, suppliers]);
  const waiting = useWaitingPurchases(currentTenantId, { purchases, suppliers, refetch });   // said, never counted or paid
  const readAgain = () => { people.refetch?.(); refetch?.(); };

  const [panelId, setPanelId] = useState(null);
  const [form, setForm] = useState(null);          // { supplier|null }
  const [deleting, setDeleting] = useState(null);  // { id, name }; the row is looked up, so it is the one now on the list
  const [paying, setPaying] = useState(null);      // { id, name }, looked up the same way
  const panelRow = rows.find((r) => r.id === panelId) || null;
  const deletingRow = deleting ? rows.find((r) => r.id === deleting.id) : null;
  const payingRow = paying ? rows.find((r) => r.id === paying.id) : null;

  // An earlier payment without a plain yes, to the supplier or on one of their bills, is looked up first.
  const { askLost } = usePayCheck({
    tenantId: currentTenantId, purchases, bills: decorated, payPurchase: null, refetch, notify: addNotification, unnotify: removeNotification,
    onRead: () => {}, payName: null,
  });
  const { pay, recheck } = useSupplierPayCheck({
    tenantId: currentTenantId, supplierPayments, paySupplier, refetch, notify: addNotification, unnotify: removeNotification,
    nameOf: (sid) => suppliers.find((x) => x.id === sid)?.name || 'this supplier',
    onShown: (ids) => setPaying((p) => (ids.includes(p?.id) ? null : p)),
  });
  useReadBeforePay({ tenantId: currentTenantId, opened: paying?.id, supplier: paying?.id, readAgain: refetch });   // "You owe" there is the list's own figure
  useOpenedLines({ tenantId: currentTenantId, opened: panelId, about: [supplierKey(panelId)], purchases, supplierPayments, readAgain: refetch, supplier: panelId });
  const payThem = (p) => pay(p, { askFirst: async () => STOPPED[await askLost(purchases.filter((x) => x.supplier_id === p.supplierId), { amount: p.amount })] });
  // A Pay behind the open dialog is within reach of Tab: it does not change whose payment this is.
  const openPay = (r) => setPaying((now) => now || r);

  const ledger = (r) => navigate(`/suppliers/ledger/${r.id}`);
  // "New bill" opens the Purchases page, as it did before.
  const newBill = () => navigate('/purchases');

  return (
    <>
      <RefreshFailedStrip f={freshness} what="the latest balances" />
      <WaitingPayments waiting={waitingPayments} suppliers={suppliers} onReadAgain={readAgain} onTakeBack={takeBackPayment} />
      <SupplierWorkspace rows={rows} kpis={kpis} decorated={decorated} unplaced={unplaced} gone={gone} waiting={waiting} cur={cur}
        onReadAgain={answer === 'failed' ? readAgain : null}
        loading={peopleLoading || purLoading}
        canPay={canPay} canEdit={canEdit} canDelete={canDelete}
        onOpen={(r) => setPanelId(r.id)}
        onPay={openPay}
        onLedger={ledger}
        onNewBill={newBill}
        onEdit={(r) => setForm({ supplier: r })}
        onDelete={(r) => setDeleting(r)}
        onAdd={() => setForm({ supplier: null })}
        onBulkImport={() => navigate('/bulk-add?type=suppliers')} />

      <SupplierPanel row={panelRow} cur={cur} onClose={() => setPanelId(null)}
        canPay={canPay} canEdit={canEdit} canDelete={canDelete}
        onPay={() => openPay(panelRow)}
        onLedger={() => ledger(panelRow)}
        onNewBill={newBill}
        onEdit={() => { setPanelId(null); setForm({ supplier: panelRow }); }}
        onDelete={() => { setPanelId(null); setDeleting(panelRow); }} />

      <SupplierForm open={!!form} supplier={form?.supplier || null} billCount={form?.supplier?._f?.billCount}
        onClose={() => setForm(null)} addSupplier={addSupplier} updateSupplier={updateSupplier}
        onSaved={(how, fields, res) => addNotification(
          res?.queued ? `${fields.name} saved on this computer; it will sync when you are online.`
            : how === 'added' ? `${fields.name} added.` : 'Changes saved.', 'success')} />

      <PaySupplierDialog open={!!paying} onClose={() => setPaying(null)}
        supplierId={paying?.id} supplierName={paying?.name}
        owed={payingRow && answer === 'answered' ? { label: 'You owe', amount: payingRow._payable } : null}
        cur={cur} paySupplier={payThem} onRecheck={() => recheck(paying.id)}
        waiting={payingRow?._waiting}
        hold={payHold({ moneyHold, answer, gone: !payingRow && paying?.name, waiting: payingRow?._waiting, left: payingRow?._payable,
          refused: paying && refusedHold(waitingPayments, { supplierId: paying.id }, paying.name) })}
        onPaid={({ amount, queued }) => addNotification(queued
          ? `Payment of ${rupees(amount, cur)} to ${paying?.name} saved on this computer; it will sync when you are online.`
          : `Paid ${rupees(amount, cur)} to ${paying?.name}.`, 'success')} />

      <HoldConfirmDialog open={!!deleting} onClose={() => setDeleting(null)} outline
        title={deleting ? `Delete ${deleting.name}?` : ''}
        text="Purchase history is kept; the supplier record is removed."
        holdLabel="Hold to delete supplier"
        held={answer === 'waiting' ? { held: true, reason: 'Reading their bills first, to say what is unpaid.' }
          : answer === 'failed' ? { held: true, reason: 'Delete waits until their bills can be read.' }
            : deleting && !deletingRow ? { held: true, reason: `${deleting.name} is not on the suppliers list any more.` } : null}
        onConfirm={async () => {
          let res;
          try { res = await deleteSupplier(deleting.id); } catch (e) { res = { success: false, error: e }; }
          if (res?.success) {
            if (panelId === deleting.id) setPanelId(null);
            // Nobody left on the list: only a new answer from the server can say "none".
            if (suppliers.length <= 1) people.refetch?.();
            addNotification(res.queued ? `${deleting.name} removed on this computer; it will sync when you are online.` : `${deleting.name} was removed.`, 'success');
            return null;
          }
          console.error('[suppliers] delete failed:', res?.error);
          const f = classifyWrite(res?.error || 'The server gave no reason.', { noun: 'delete' });
          return f.maySaved
            ? { tone: 'warn', message: `${f.title}. It may have gone through: reload the list to check. (${f.detail})` }
            : { tone: 'bad', message: `Not deleted: ${f.detail}` };
        }}>
        {deleting && answer === 'failed' && <UncheckedNote what={`what is unpaid to ${deleting.name}`} onReadAgain={readAgain} />}
        {answer === 'answered' && deletingRow && <DeleteSupplierWarning row={deletingRow} cur={cur} />}
      </HoldConfirmDialog>
    </>
  );
}
