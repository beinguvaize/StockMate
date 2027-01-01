import { useCallback, useEffect, useMemo, useState } from 'react';
import { withStatus } from '../lib/serverReach';
import { withTimeLimit } from '../lib/writeOutcome';
import { notSent } from '../lib/paymentOnTheWay';
import { supabase, restInsert, restUpdate, probeConnectivity } from '../lib/supabase';
import { isElectron, queueFirst, upsertCachedRow, fetchWithCache, readFromServer } from '../lib/offline/hookAdapter';
import { useOnReconnect } from './useNeedsInternet';
import { generateRef, todayISOInAppTZ } from '../lib/utils';
import { fetchAllPages } from '../lib/fetchAllPages';
import { caseRow, NAME_FIELDS } from '../lib/shopTextStyle';
import { monthInterest, monthInterestBefore } from '../lib/loanInterest';
import { usePageRead } from './usePageRead';
import { readStore } from '../lib/readStore';
import { shadowLoan } from '../lib/rustcore/loanShadow';

// Resolve which account a payment lands in.
// Pass an account ID directly (from dynamic POS buttons) → returns it as-is
// after resolving UPI linked_bank_account_id. Pass a method string (CASH/UPI/
// BANK/CARD) → picks the DEFAULT account of that type first, then any account
// of that type, then any default account, then the first account overall.
export const accountForMethod = (accounts = [], methodOrId = 'CASH') => {
  const live = accounts.filter((a) => !a.deleted_at && a.type !== 'LOAN');
  // Direct account ID passed — resolve UPI→linked bank, else return as-is.
  const byId = live.find((a) => a.id === methodOrId);
  if (byId) return byId.linked_bank_account_id || byId.id;
  // Method string path.
  const want = { CASH: 'CASH', UPI: 'UPI', CARD: 'BANK', BANK: 'BANK' }[String(methodOrId || '').toUpperCase()] || 'CASH';
  const acc = live.find((a) => a.type === want && a.is_default)
    || live.find((a) => a.type === want)
    || live.find((a) => a.is_default)
    || live[0] || null;
  if (!acc) return '';
  return acc.linked_bank_account_id || acc.id;
};

// Build dynamic POS payment method buttons from accounts.
// Returns [{key, label, type, icon?}] ordered CASH → UPI → BANK → CARD,
// plus CREDIT appended by caller. Each key = account.id for precise routing.
export const buildPaymentMethods = (accounts = []) => {
  const live = accounts.filter((a) => !a.deleted_at && !['LOAN'].includes(a.type));
  const order = ['CASH', 'UPI', 'BANK', 'CARD'];
  return order.flatMap((t) =>
    live.filter((a) => a.type === t).map((a) => ({ key: a.id, label: a.name, type: t, upi_id: a.upi_id || null }))
  );
};

// Reducing-balance EMI for a loan. r = monthly rate. Returns rounded EMI.
export const emiOf = (principal, annualRatePct, months) => {
  const P = Number(principal) || 0, n = Number(months) || 0;
  const r = (Number(annualRatePct) || 0) / 12 / 100;
  if (P <= 0 || n <= 0) return 0;
  if (r === 0) return Math.round(P / n);
  const f = Math.pow(1 + r, n);
  return Math.round((P * r * f) / (f - 1));
};

/** pay_loan_emi's replay order: date, then created_at, then id. */
export const byEmiOrder = (a, b) =>
  String(a.date).localeCompare(String(b.date))
  || String(a.created_at || '').localeCompare(String(b.created_at || ''))
  || String(a.id).localeCompare(String(b.id));

/** The loan payment "Undo this payment" may undo: the latest one, if the
 *  server wrote it (ATX-EMI-*). Older-style rows cannot be undone here. */
export const undoableEmi = (payments = []) => {
  const last = payments.length ? [...payments].sort(byEmiOrder)[payments.length - 1] : null;
  return last && String(last.id).startsWith('ATX-EMI-') ? last : null;
};

// Replay actual repayments (each with its own amount, supports custom/prepay)
// to get outstanding + interest/principal split. `payments` = [{amount,...}]
// oldest-first. Returns per-payment interest/principal too (for history).
//
// A loan paid off while interest was still worked out the old way (a rupee low
// at times, lib/loanInterest) stays paid off, with the figures it was paid off
// by. Without this it would open again for the odd rupee.
export const loanStats = (acc, payments = []) => {
  const now = replayLoan(acc, payments, monthInterest);
  if (now.outstanding === 0 || !payments.length) return now;
  const before = replayLoan(acc, payments, monthInterestBefore);
  return before.outstanding === 0 ? before : now;
};

const replayLoan = (acc, payments, monthInterestOf) => {
  const P = Number(acc.loan_principal) || 0;
  const n = Number(acc.loan_tenure_months) || 0;
  const emi = Number(acc.loan_emi) || emiOf(P, acc.loan_rate, n);
  let bal = P, interestPaid = 0, principalPaid = 0;
  const rows = payments.map((p) => {
    const interest = monthInterestOf(bal, acc.loan_rate);
    const principal = Math.min(Math.round(Number(p.amount) || 0) - interest, Math.round(bal));
    bal -= principal; interestPaid += interest; principalPaid += principal;
    return { ...p, interest, principal: Math.max(0, principal), balanceAfter: Math.max(0, Math.round(bal)) };
  });
  return { emi, outstanding: Math.max(0, Math.round(bal)), interestPaid, principalPaid, paid: payments.length, total: n, rows };
};

// Bank & Cash accounts + their ledger. Mirrors the lightweight hook style
// used by useEstimates (direct supabase, tenant passed in). Balance is derived
// from the transaction ledger so it can never drift from opening + flows.
// Was <p>-<time><0..999>: 1,000 values per millisecond from Math.random, so
// the two legs of a transfer (made in the same millisecond) collided 1 in 1,000.
const genId = (p) => generateRef(p);

export function useAccounts(tenantId) {
  const [accounts, setAccounts] = useState([]);
  const [txns, setTxns] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);
  // Desktop: the list could not be read and this computer has no copy of it
  // (fetchWithCache answers [] then). Not "no accounts".
  const [accountsUnread, setAccountsUnread] = useState(null);
  // The ledger (account_transactions) is read apart from the accounts list,
  // and only from the server (lib/needsInternet). Every balance is a sum over
  // it, so a stale or missing copy gives a confident wrong figure: the screens
  // that show a balance show "Needs internet" / "Did not load" instead
  // (ledgerError), with the real reason. The ACCOUNTS list still comes from
  // this computer's copy: the till builds its payment buttons from it, and a
  // ledger that cannot be read must never take those away (it used to: one
  // Promise.all, so a failed ledger read emptied the accounts too).
  const [ledgerError, setLedgerError] = useState(null);
  const [ledgerLoading, setLedgerLoading] = useState(true);

  // The shop whose accounts and ledger have both been asked for once. Until
  // then a sum over them is not a balance.
  const [readFor, setReadFor] = useState(null);

  // finally, not a trailing call: a rejected fetch used to leave `loading`
  // true forever, which is why the desktop app sat on "Loading accounts…"
  // indefinitely instead of showing an empty state or an error.
  const fetchAll = useCallback(async () => {
    if (!tenantId) { setLoading(false); setLedgerLoading(false); return; }
    setLoading(true);
    setLedgerLoading(true);
    // Accounts: through the offline cache on desktop (fetchWithCache is a
    // pass-through on web), so the till has its payment accounts offline.
    const accP = fetchWithCache('accounts', () => fetchAllPages(() =>
      supabase.from('accounts').select('*').is('deleted_at', null)
        .eq('tenant_id', tenantId).order('created_at'), { label: 'accounts' }))
      .then((accRes) => {
        // Cached rows are whole-table, so re-apply what the query would have done.
        setAccounts((accRes.data || []).filter(a => a.tenant_id === tenantId && !a.deleted_at));
        setError(null);
        setAccountsUnread(accRes.error && !(accRes.data || []).length ? accRes.error : null);
      }, (e) => {
        console.error('accounts fetch failed:', e);
        setError(e);
      });
    // The ledger: server only. Paged to the shared ceiling, which warns rather
    // than truncating in silence -- the largest tenant already holds 1,670
    // rows and the newest 1000 would be a confidently wrong balance. The real
    // fix is a server-side aggregate, recorded in the plan as such.
    const txP = readFromServer('account_transactions', () => fetchAllPages(() =>
      supabase.from('account_transactions').select('*')
        .eq('tenant_id', tenantId).order('date', { ascending: false }), { label: 'account_transactions' }))
      .then((rows) => {
        setTxns((rows || []).filter(t => t.tenant_id === tenantId));
        setLedgerError(null);
      }, (e) => {
        // Kept, logged and shown (as the Details line), never swallowed.
        console.error('[accounts] ledger read failed:', e);
        setLedgerError(e);
      });
    try {
      await Promise.all([accP, txP]);
    } finally {
      setLoading(false);
      setLedgerLoading(false);
      setReadFor(tenantId);
    }
  }, [tenantId]);

  // The internet came back: a ledger that could not be read is read again,
  // by itself (board E). Nothing happens when it was read fine.
  useOnReconnect(() => { if (ledgerError) fetchAll(); });

  useEffect(() => { fetchAll(); }, [fetchAll]);

  // Derived balance per account = opening + Σ IN − Σ OUT.
  const balances = useMemo(() => {
    const map = {};
    accounts.forEach((a) => { map[a.id] = Number(a.opening_balance) || 0; });
    txns.forEach((t) => {
      if (map[t.account_id] === undefined) return;
      map[t.account_id] += (t.direction === 'IN' ? 1 : -1) * (Number(t.amount) || 0);
    });
    return map;
  }, [accounts, txns]);

  const createAccount = async (rawAccount) => {
    const a = caseRow(rawAccount, NAME_FIELDS.accounts);
    const isLoan = (a.type || 'BANK') === 'LOAN';
    const row = {
      id: genId('ACC'), tenant_id: tenantId,
      name: a.name, type: a.type || 'BANK',
      bank_name: a.bank_name || null, account_no: a.account_no || null, ifsc: a.ifsc || null,
      upi_id: a.upi_id || null,
      linked_bank_account_id: a.linked_bank_account_id || null,
      opening_balance: Number(a.opening_balance) || 0, is_default: !!a.is_default,
      lender: a.lender || null,
      loan_principal: isLoan ? Number(a.loan_principal) || 0 : null,
      loan_rate: isLoan ? Number(a.loan_rate) || 0 : null,
      loan_tenure_months: isLoan ? Number(a.loan_tenure_months) || 0 : null,
      loan_start: isLoan ? (a.loan_start || todayISOInAppTZ()) : null,
      loan_emi: isLoan ? emiOf(a.loan_principal, a.loan_rate, a.loan_tenure_months) : null,
    };
    if (isElectron()) {
      const q = await queueFirst({ table: 'accounts', type: 'insert', payload: row }, 'createAccount');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('accounts', row);
        fetchAll();
        return { error: null, queued: true };
      }
    }
    const { error } = await restInsert('accounts', row);
    if (!error && isLoan) shadowLoan(tenantId, { ...row, loan_emi: null }, [], null, { emi: row.loan_emi });
    if (!error) fetchAll();
    return { error };
  };

  const updateAccount = async (id, patch) => {
    const row = { ...caseRow(patch, NAME_FIELDS.accounts), updated_at: new Date().toISOString() };
    if ('linked_bank_account_id' in row) row.linked_bank_account_id = row.linked_bank_account_id || null;
    if (isElectron()) {
      const q = await queueFirst({ table: 'accounts', type: 'update', payload: { ...row, id } }, 'updateAccount');
      if (q.stop) return q.stop;
      if (q.queued) {
        fetchAll();
        return { error: null, queued: true };
      }
    }
    const { error } = await restUpdate('accounts', row, { id, tenant_id: tenantId });
    if (!error) fetchAll();
    return { error };
  };

  const removeAccount = async (id) => {
    if (isElectron()) {
      const q = await queueFirst({ table: 'accounts', type: 'delete', payload: { id } }, 'removeAccount');
      if (q.stop) return q.stop;
      if (q.queued) {
        fetchAll();
        return { error: null, queued: true };
      }
    }
    const { error } = await restUpdate('accounts', { deleted_at: new Date().toISOString() }, { id, tenant_id: tenantId });
    if (!error) fetchAll();
    return { error };
  };

  // Mark one account as default for its type; clears is_default on siblings first.
  const setDefaultAccount = async (id) => {
    const acc = accounts.find(a => a.id === id);
    if (!acc) return { error: new Error('Account not found') };
    // Clear default on all same-type accounts in this tenant
    await supabase.from('accounts')
      .update({ is_default: false })
      .eq('tenant_id', tenantId)
      .eq('type', acc.type)
      .is('deleted_at', null);
    const { error } = await restUpdate('accounts', { is_default: true }, { id, tenant_id: tenantId });
    if (!error) fetchAll();
    return { error };
  };

  // Manual ledger entry (money in / out, not tied to a sale).
  const addTxn = async (t) => {
    const row = {
      id: t.id || genId('ATX'), tenant_id: tenantId, account_id: t.account_id,
      date: t.date || todayISOInAppTZ(),
      direction: t.direction, amount: Number(t.amount) || 0,
      mode: t.mode || null, ref_type: t.ref_type || 'MANUAL', ref_id: t.ref_id || null,
      counter_account_id: t.counter_account_id || null, note: t.note || null,
    };
    if (isElectron()) {
      const q = await queueFirst({ table: 'account_transactions', type: 'insert', payload: row }, 'addTxn');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('account_transactions', row);
        fetchAll();
        return { error: null, queued: true };
      }
    }
    const { error } = await restInsert('account_transactions', row);
    if (!error) fetchAll();
    return { error };
  };

  // Transfer = OUT of source + IN to destination, linked by counter_account_id.
  const transfer = async ({ from, to, amount, date, note }) => {
    if (from === to) return { error: new Error('Pick two different accounts') };
    const amt = Number(amount) || 0;
    if (amt <= 0) return { error: new Error('Enter an amount') };
    const d = date || todayISOInAppTZ();
    const out = { id: genId('ATX'), tenant_id: tenantId, account_id: from, date: d, direction: 'OUT', amount: amt, ref_type: 'TRANSFER', counter_account_id: to, note: note || 'Transfer out' };
    const inn = { id: genId('ATX'), tenant_id: tenantId, account_id: to,   date: d, direction: 'IN',  amount: amt, ref_type: 'TRANSFER', counter_account_id: from, note: note || 'Transfer in' };
    if (isElectron()) {
      const q = await queueFirst({ table: 'account_transactions', type: 'insert', payload: [out, inn] }, 'transfer');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('account_transactions', out);
        await upsertCachedRow('account_transactions', inn);
        fetchAll();
        return { error: null, queued: true };
      }
    }
    const { error } = await restInsert('account_transactions', [out, inn]);
    if (!error) fetchAll();
    return { error };
  };

  // Repayments per loan account (LOAN_EMI ledger entries), oldest-first.
  const loanPayments = useMemo(() => {
    const m = {};
    txns.filter((x) => x.ref_type === 'LOAN_EMI' && x.ref_id)
      .forEach((x) => { (m[x.ref_id] = m[x.ref_id] || []).push(x); });
    // The server's replay order (pay_loan_emi): date, then when written, then id.
    Object.values(m).forEach((arr) => arr.sort(byEmiOrder));
    return m;
  }, [txns]);

  // Record a loan repayment — fixed EMI or a custom amount (part/prepay).
  // The server does it (pay_loan_emi, 20270220): it works out interest and
  // principal with the same replay as loanStats, writes the cash/bank OUT and
  // the interest expense in one transaction (the interest's cash leaves once,
  // with the EMI), and the GL posts the principal against Loans Payable.
  // `key` is one per payment (lib/loanPayKeys keeps it until the server has
  // answered, also over a closed dialog): a retry after a lost answer returns
  // the first payment instead of paying twice.
  // Needs the internet: offline it fails with the real reason, as before
  // (payEMI never queued).
  // Pay EMI and its undo write (or remove) an interest expense: the shared
  // Expenses and Day Book lists (lib/readStore, keys 'expenses' and 'day_book'
  // as in useFinance's FIN_KEYS) re-check now, so Expenses, the Day Book and
  // the Dashboard do not show the old figures.
  const refreshExpenses = () => { readStore.refresh(tenantId, ['expenses', 'day_book']).catch(() => {}); };

  // `resend`: an earlier try got no answer, so this payment may be saved.
  const payEMI = async ({ loan, fromAccountId, date, amount, key, resend = false }) => {
    if (!key) return { error: new Error('The payment has no id. Close the screen and try again.') };
    // The browser says offline, and the server does not answer a small read
    // either (the browser can be wrong): nothing is sent, and that is certain.
    if (!resend && globalThis.navigator?.onLine === false && !(await probeConnectivity())) {
      return notSent('There is no internet, so the payment was not sent. Connect, then press Pay again.');
    }
    const from = accounts.find((a) => a.id === fromAccountId);
    const mode = ['CASH', 'UPI', 'BANK', 'CARD'].includes(from?.type) ? from.type : 'BANK';
    const asked = Math.round(Number(amount) || 0);
    const { data, error } = withStatus(await supabase.rpc('pay_loan_emi', {
      p_key: key, p_loan_id: loan.id, p_from_account_id: fromAccountId,
      p_amount: asked > 0 ? asked : null, p_date: date || todayISOInAppTZ(), p_mode: mode,
    }));
    if (error) return { error };
    if (data && !data.replay) {
      // The server's own split against the core's, in the background.
      const st = loanStats(loan, loanPayments[loan.id] || []);
      shadowLoan(tenantId, loan, loanPayments[loan.id], amount, {
        emi: st.emi, outstanding: st.outstanding, interest_paid: st.interestPaid, principal_paid: st.principalPaid,
        amount: data.amount, interest: data.interest, principal: data.principal,
      });
    }
    fetchAll();
    refreshExpenses();
    // A retry of a payment the server already has: nothing new was paid. The
    // first try may have been for another amount or from another account.
    if (data?.replay) {
      let paidFrom = null;
      try {
        const row = await withTimeLimit(supabase.from('account_transactions').select('account_id').eq('id', data.transaction_id).limit(1), 5000);
        if (row.error) throw row.error;
        paidFrom = row.data?.[0]?.account_id;
      } catch (err) { console.error('[accounts] the account of the recorded payment could not be read:', err); }
      const other = paidFrom && paidFrom !== fromAccountId ? accounts.find((a) => a.id === paidFrom)?.name || 'another account' : null;
      const otherAmount = asked > 0 && Number(data.amount) !== asked;
      if (other || otherAmount || !paidFrom) {
        return { error: null, warning: `This payment was already recorded${otherAmount ? ` as ₹${data.amount}` : ''}${other ? ` from ${other}` : ''}. Nothing new was paid.${paidFrom ? '' : ' Look at the loan to see from which account.'}` };
      }
    }
    return { error: null, result: data };
  };

  // Undo the loan's latest EMI (reverse_loan_emi, 20270220): both rows and
  // their journals go in one transaction. `key` is one per undo (the button
  // keeps it), so a retry after a lost answer is the same undo.
  const reverseEMI = async ({ emiId, key }) => {
    if (!key || !emiId) return { error: new Error('The undo has no id. Close the screen and try again.') };
    const { data, error } = withStatus(await supabase.rpc('reverse_loan_emi', { p_key: key, p_emi_id: emiId }));
    if (error) return { error };
    fetchAll();
    refreshExpenses();
    return { error: null, result: data };
  };

  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(fetchAll, { loading: loading || ledgerLoading, error: error || ledgerError, enabled: !!tenantId });
  return { accounts, txns, balances, loading, error, accountsUnread, unsettled: readFor !== tenantId, ledgerError, ledgerLoading, refetch: fetchAll, createAccount, updateAccount, removeAccount, setDefaultAccount, addTxn, transfer, loanPayments, payEMI, reverseEMI };
}
