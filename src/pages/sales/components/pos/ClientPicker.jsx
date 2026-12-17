import React, { useEffect, useRef, useState } from 'react';
import { Check, Plus, User, X } from 'lucide-react';
import { Button } from '../../../../components/ui/button';
import { Badge } from '../../../../components/ui/badge';
import FieldError, { useShake } from '../../../../components/motion/FieldError';
import { restInsert } from '../../../../lib/supabase';
import { mayHaveCommitted } from '../../../../lib/serverReach';
import { formatCurrency, generateRef, cn } from '../../../../lib/utils';
import { nameBlur } from '../../../../lib/shopTextStyle';
import { useNotifications } from '../../../../context/NotificationContext';
import Kbd from './Kbd';
import BalanceFigure, { BalanceStrip } from '../../../../components/ui/BalanceFigure';
import { editBillAccount } from '../../lib/editBillAccount';
import DuplicateClientDialog from '../../../../components/clients/DuplicateClientDialog';
import { safeFindDuplicateClients } from '../../../../lib/duplicateClient';

const initialsOf = (name) => String(name || '?').trim().split(/\s+/).slice(0, 2).map((w) => w[0]).join('').toUpperCase() || '?';

const fieldCls = 'w-full h-9 rounded-[10px] bg-surface px-3 text-[13.5px] text-ink tabular-nums shadow-[inset_0_0_0_1px_var(--color-line)] outline-none transition-shadow duration-(--dur-press) placeholder:text-mute focus:shadow-[inset_0_0_0_2px_var(--color-ink)]';

const matches = (c, q) => {
  const s = q.toLowerCase();
  return !s
    || (c.name || '').toLowerCase().includes(s)
    || (c.phone || '').toLowerCase().includes(s)
    || (c.address || '').toLowerCase().includes(s);
};

/**
 * The client row at the top of the bill. Walk-in by default; F3 (or the
 * button) opens the same search and quick add as before. Moved out of
 * InvoiceBuilder unchanged in behaviour: the new client is inserted the same
 * way and selected straight away.
 *
 * `locked`: the payment step shows the client but does not change it.
 */
/**
 * The strip's figures. A new bill: the balance and balance + bill (nothing
 * paid). Editing a saved bill of this client: the balance WITHOUT this bill
 * and, after, that plus what this bill leaves unpaid if its saved payment
 * stays (lib/editBillAccount, the payment step's own rule).
 */
function stripFigures(client, billTotal, editBill) {
  const balance = Number(client?.outstanding_balance || 0);
  if (!editBill) return { balance, billTotal };
  const paid = Math.min(Math.max(0, Number(editBill.paid) || 0), Number(billTotal) || 0);
  const a = editBillAccount({ balance, clientId: client?.id, edit: editBill, total: billTotal, paidNow: paid });
  return a.withoutThisBill
    ? { balance: a.owes, billTotal, after: a.after, nowNote: 'without this bill' }
    : { balance, billTotal: Math.max(0, (Number(billTotal) || 0) - paid) };
}

export default function ClientPicker({
  clients, selectedId, onSelect, open, onOpenChange, inputRef, currentTenantId, onAdded, onClosed, locked = false, billTotal = 0, editBill = null, cur = '₹',
}) {
  const { addNotification } = useNotifications();
  const wrapRef = useRef(null);
  const [q, setQ] = useState('');
  const [showAdd, setShowAdd] = useState(false);
  const [saving, setSaving] = useState(false);
  const [newCust, setNewCust] = useState({ type: 'B2C', name: '', phone: '', aadhaar: '', gstin: '' });
  const [err, setErr] = useState('');
  const shake = useShake(err);
  // The duplicate client warning: matches found on Save and select, or null.
  const [dupes, setDupes] = useState(null);
  const dupesOpen = useRef(false);
  useEffect(() => { dupesOpen.current = !!dupes; }, [dupes]);
  useEffect(() => { setErr(''); }, [newCust]);

  const selected = selectedId !== 'WALKIN' ? clients.find((c) => c.id === selectedId) : null;

  const close = () => { onOpenChange(false); setQ(''); setShowAdd(false); onClosed?.(); };
  const pick = (id) => { onSelect(id); close(); };

  // A click outside closes the list (as before).
  useEffect(() => {
    if (!open) return undefined;
    const h = (e) => { if (dupesOpen.current) return; if (wrapRef.current && !wrapRef.current.contains(e.target)) { onOpenChange(false); setQ(''); setShowAdd(false); } };
    document.addEventListener('mousedown', h);
    return () => document.removeEventListener('mousedown', h);
  }, [open, onOpenChange]);

  const save = async () => {
    const name = newCust.name.trim();
    const phone = newCust.phone.trim();
    if (!name) { setErr('Customer name is required.'); return; }
    if (!phone) { setErr('Phone number is required.'); return; }
    if (newCust.type === 'B2B' && newCust.gstin.trim() && newCust.gstin.trim().length !== 15) {
      setErr(`GSTIN must be 15 characters (you entered ${newCust.gstin.trim().length}).`); return;
    }
    if (newCust.type === 'B2C' && newCust.aadhaar.trim() && newCust.aadhaar.replace(/\s/g, '').length !== 12) {
      setErr('Aadhaar must be 12 digits.'); return;
    }
    // A live client of this shop that looks like the same person shows the
    // warning first; the main action puts them on this bill. A failed check
    // never blocks the add.
    const found = safeFindDuplicateClients({ name, phone }, clients, { tenantId: currentTenantId });
    if (found.length) { setDupes(found); return; }
    await insert(name, phone);
  };

  const addAnyway = () => { setDupes(null); insert(newCust.name.trim(), newCust.phone.trim()); };
  const useExisting = (c) => {
    setDupes(null);
    setNewCust({ type: 'B2C', name: '', phone: '', aadhaar: '', gstin: '' });
    pick(c.id);
  };

  const insert = async (name, phone) => {
    setSaving(true);
    const id = generateRef('CLI');
    const row = {
      id, tenant_id: currentTenantId, name, phone,
      client_type: newCust.type,
      gstin: newCust.type === 'B2B' ? (newCust.gstin.trim() || null) : null,
      gst_no: newCust.type === 'B2B' ? (newCust.gstin.trim() || null) : null,
      aadhaar: newCust.type === 'B2C' ? (newCust.aadhaar.replace(/\s/g, '').trim() || null) : null,
      outstanding_balance: 0,
    };
    const { error } = await restInsert('clients', row);
    setSaving(false);
    if (error) {
      // A new id is made on every Add, so adding again after one that may
      // have gone through could make the customer twice: say to look first.
      setErr(mayHaveCommitted(error)
        ? `Couldn't confirm the customer was added (${error.message || 'no answer'}). They may have been saved: search for them before adding again.`
        : `Could not add customer: ${error.message}`);
      return;
    }
    onAdded(row);
    setNewCust({ type: 'B2C', name: '', phone: '', aadhaar: '', gstin: '' });
    pick(id);
    addNotification('Customer added', 'success');
  };

  const list = clients.filter((c) => matches(c, q));

  return (
    <div ref={wrapRef} className="relative mx-3.5 mb-1.5" data-testid="pos-client">
      {!open ? (
        <div className="flex items-center gap-2.5 rounded-xl bg-tile px-3 py-2.5">
          <span className={cn('grid place-items-center w-8 h-8 shrink-0 rounded-full font-tight text-[12px] font-semibold',
            selected ? 'bg-amber-soft text-amber-text' : 'bg-well text-body')}>
            {selected ? initialsOf(selected.name) : <User size={14} />}
          </span>
          <span className="min-w-0 flex-1">
            <b className="block font-tight text-[13.5px] font-semibold text-ink truncate">{selected ? (selected.name || 'Unknown') : 'Walk-in customer'}</b>
            <small className="block text-[12px] text-mute truncate tabular-nums">
              {selected
                ? selected.phone || 'No phone'
                : 'No client on this bill'}
            </small>
          </span>
          {locked && selected && (
            /* Payment step: the balance on the chip, red / green / grey. */
            <BalanceFigure amount={selected.outstanding_balance} cur={cur} size="row" settledAs="pill"
              fmt={(n) => formatCurrency(n, cur)} className="shrink-0 [&>b]:text-[14px]" />
          )}
          {!locked && (
            <>
              <Button variant={selected ? 'link' : 'secondary'} size="xs" className={selected ? 'px-0 h-auto' : 'bg-surface'}
                onClick={() => onOpenChange(true)}>
                {selected ? 'Change' : 'Pick client'} <Kbd>F3</Kbd>
              </Button>
              {selected && (
                <button type="button" onClick={() => onSelect('WALKIN')} aria-label="Back to walk-in" title="Back to walk-in"
                  className="m-press grid place-items-center w-6 h-6 rounded-xl bg-well text-mute hover:text-ink shrink-0">
                  <X size={12} />
                </button>
              )}
            </>
          )}
        </div>
      ) : (
        <div className="relative">
          <User size={14} className="absolute left-3 top-1/2 -translate-y-1/2 text-mute pointer-events-none" />
          <input
            ref={inputRef}
            type="text"
            aria-label="Client"
            placeholder="Search a client by name or phone"
            className={cn(fieldCls, 'h-10 rounded-xl bg-tile pl-9 pr-8 shadow-none')}
            value={q}
            onChange={(e) => setQ(e.target.value)}
            onKeyDown={(e) => {
              if (e.key === 'Escape') { e.preventDefault(); e.stopPropagation(); close(); }
              if (e.key === 'Enter' && !showAdd) {
                e.preventDefault();
                if (q.trim() && list.length > 0) pick(list[0].id);
                else if (!q.trim()) pick('WALKIN');
              }
            }}
          />
          <button type="button" onClick={close} aria-label="Close client search"
            className="absolute right-3 top-1/2 -translate-y-1/2 text-mute hover:text-ink"><X size={12} /></button>
        </div>
      )}

      {selected && !open && !locked && (
        <BalanceStrip {...stripFigures(selected, billTotal, editBill)} cur={cur} className="mt-1.5" />
      )}

      {open && (
        <div className="m-dialog absolute z-50 top-full mt-1 left-0 right-0 bg-surface rounded-xl shadow-[0_0_0_1px_var(--color-line),0_16px_40px_-16px_rgba(17,20,24,0.35)] overflow-hidden">
          <div className="max-h-52 overflow-y-auto">
            <button type="button" onClick={() => pick('WALKIN')}
              className={cn('w-full text-left px-3.5 py-2.5 font-tight text-[13px] font-semibold flex items-center justify-between hover:bg-tile border-b border-sep',
                selectedId === 'WALKIN' ? 'text-amber-text bg-amber-soft/50' : 'text-ink-2')}>
              Walk-in, no client
              {selectedId === 'WALKIN' && <Check size={13} />}
            </button>
            {list.map((c, i) => (
              <button key={c.id} type="button" onClick={() => pick(c.id)}
                className={cn('w-full text-left px-3.5 py-2 flex items-center justify-between hover:bg-tile',
                  selectedId === c.id && 'bg-amber-soft/50', q && i === 0 && 'bg-tile')}>
                <span className="flex flex-col min-w-0 flex-1">
                  <span className={cn('font-tight text-[13px] font-semibold truncate', selectedId === c.id ? 'text-amber-text' : 'text-ink')}>{c.name || 'Unnamed'}</span>
                  {(c.phone || c.address) && <span className="text-[11.5px] text-mute truncate">{c.phone || c.address}</span>}
                </span>
                {Number(c.outstanding_balance) > 0 && <Badge tone="warn" className="ml-2 shrink-0">Due {formatCurrency(c.outstanding_balance)}</Badge>}
                {selectedId === c.id && <Check size={13} className="shrink-0 text-amber-text ml-2" />}
              </button>
            ))}
            {q && list.length === 0 && (
              <div className="px-4 py-4 text-center text-[12px] text-mute">No clients match &quot;{q}&quot;</div>
            )}
          </div>
          {!showAdd ? (
            <button type="button" onClick={() => { setShowAdd(true); setNewCust((n) => ({ ...n, name: q.trim() })); }}
              className="w-full text-left px-3.5 py-2.5 font-tight text-[13px] font-semibold flex items-center gap-2 text-amber-text hover:bg-amber-soft/50 border-t border-sep">
              <Plus size={14} /> Add new customer
            </button>
          ) : (
            <div className="p-3 border-t border-sep bg-tile space-y-2">
              <div className="flex gap-1 rounded-pill bg-well p-[3px]" role="group" aria-label="Customer type">
                {[['B2C', 'Individual'], ['B2B', 'Business']].map(([v, label]) => (
                  <button key={v} type="button" onClick={() => setNewCust((n) => ({ ...n, type: v }))} aria-pressed={newCust.type === v}
                    className={cn('m-press flex-1 px-3 py-1.5 rounded-pill font-tight text-[12.5px] font-semibold',
                      newCust.type === v ? 'bg-surface text-ink shadow-[0_1px_2px_rgba(17,20,24,0.12)]' : 'text-body hover:text-ink')}>
                    {label}
                  </button>
                ))}
              </div>
              <input onBlur={nameBlur} value={newCust.name} onChange={(e) => setNewCust((n) => ({ ...n, name: e.target.value }))}
                placeholder="Customer name*" aria-label="Customer name" className={fieldCls} />
              <input value={newCust.phone} onChange={(e) => setNewCust((n) => ({ ...n, phone: e.target.value }))}
                inputMode="numeric" placeholder="Phone number*" aria-label="Phone number" className={fieldCls} />
              {newCust.type === 'B2C' ? (
                <input value={newCust.aadhaar} onChange={(e) => setNewCust((n) => ({ ...n, aadhaar: e.target.value }))}
                  inputMode="numeric" placeholder="Aadhaar, optional, 12 digits" aria-label="Aadhaar" className={fieldCls} />
              ) : (
                <input value={newCust.gstin} onChange={(e) => setNewCust((n) => ({ ...n, gstin: e.target.value.toUpperCase() }))}
                  placeholder="GSTIN, optional, 15 characters" aria-label="GSTIN" className={fieldCls} />
              )}
              <div key={shake ? err : 'ok'} className={shake}><FieldError message={err} /></div>
              <div className="flex gap-2 pt-0.5">
                <Button variant="secondary" size="sm" className="flex-1 bg-surface" onClick={() => setShowAdd(false)}>Cancel</Button>
                <Button size="sm" className="flex-1" onClick={save} disabled={saving}>{saving ? 'Saving' : 'Save and select'}</Button>
              </div>
            </div>
          )}
        </div>
      )}
      <DuplicateClientDialog matches={dupes} action="use"
        onClose={() => setDupes(null)}
        onAddAnyway={addAnyway}
        onPick={useExisting} />
    </div>
  );
}
