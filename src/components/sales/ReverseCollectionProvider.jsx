import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { readCanRefund } from '../../lib/clientRefundApi';
import { probeReverseAvailable, shouldProbe, rupees } from '../../lib/reverseCollection';
import { ReverseCollectionContext } from './reverseCollectionContext';
import ReverseCollectionDialog from './ReverseCollectionDialog';

/**
 * Wraps the Sales page. Knows who may reverse (can_refund, asked the way the
 * cash refund asks it) and whether the server function exists, opens the
 * dialog, and after a reversal re-reads the bill, the client balance and the
 * bill's cash rows through the page's own refetch functions.
 */
export default function ReverseCollectionProvider({
  tenantId, userId, sales = [], clients = [], editSaleId = null, cur = '₹',
  refetchSales, refetchPeople, addNotification, children,
}) {
  const [canRefund, setCanRefund] = useState(null);
  const [available, setAvailable] = useState(null);
  const [dialog, setDialog] = useState(null);       // { saleId, collectionId, amount, why, n }
  const [version, setVersion] = useState(0);
  const [lastReversed, setLastReversed] = useState(null);

  useEffect(() => {
    let alive = true;
    if (!userId) return undefined;
    readCanRefund(userId).then((v) => { if (alive) setCanRefund(v); });
    return () => { alive = false; };
  }, [userId]);
  // Asked only once the login is known to be allowed: a cashier or driver makes no call at all.
  useEffect(() => {
    let alive = true;
    if (!shouldProbe(canRefund)) return undefined;
    probeReverseAvailable().then((v) => { if (alive) setAvailable(v); });
    return () => { alive = false; };
  }, [canRefund]);

  const open = useCallback((o) => setDialog({ ...o, n: Date.now() }), []);
  const reread = useCallback(async () => {
    await Promise.all([refetchSales?.(), refetchPeople?.()]);
    setVersion((v) => v + 1);
  }, [refetchSales, refetchPeople]);

  const value = useMemo(() => ({
    canReverse: canRefund === true && available === true,
    available: available === true,
    version, lastReversed, editSaleId, cur, open,
  }), [canRefund, available, version, lastReversed, editSaleId, cur, open]);

  const sale = dialog ? (sales || []).find((s) => s.id === dialog.saleId) : null;
  const clientName = sale ? ((clients || []).find((c) => c.id === (sale.customerInfo?.id || sale.shopId || sale.clientId))?.name || sale.customerInfo?.name || sale.client || 'Walk-in') : '';
  const refOf = (id) => String(id || '').split('-').pop();

  return (
    <ReverseCollectionContext.Provider value={value}>
      {children}
      {dialog && (
        <ReverseCollectionDialog key={dialog.n}
          tenantId={tenantId} saleId={dialog.saleId} cur={cur}
          sale={sale ? { ...sale, ref: `Bill ${refOf(sale.id)}` } : { id: dialog.saleId, ref: `Bill ${refOf(dialog.saleId)}` }}
          clientName={clientName} collectionId={dialog.collectionId || null} amount={dialog.amount ?? null} why={dialog.why || null}
          reread={reread}
          onMissing={() => setAvailable(false)}
          onClose={() => setDialog(null)}
          onDone={async (res) => {
            const n = res.reversed;
            setDialog(null);
            await reread();
            setLastReversed({ saleId: dialog.saleId, amount: n, at: Date.now() });
            addNotification?.(`${rupees(n, cur)} reversed on ${`Bill ${refOf(dialog.saleId)}`}.`, 'success');
          }} />
      )}
    </ReverseCollectionContext.Provider>
  );
}
