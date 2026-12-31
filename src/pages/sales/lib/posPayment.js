/**
 * The payment step's figures, from what the cashier typed.
 * ==========================================================================
 *
 * resolvePaid is the rule handleCompleteSale has always used (moved here
 * unchanged), so the "after this bill" figure and the saved paid amount come
 * from one place. Nothing here changes what is charged or saved.
 */

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

/**
 * What is paid now, the status it gives, and what was handed over.
 *   blank field -> paid in full, or nothing on Client credit
 *   typed       -> capped at the bill (more than the bill is change/dues)
 */
export function resolvePaid(amountReceived, total, isCredit) {
  const raw = String(amountReceived ?? '').trim();
  const explicitPaid = raw === '' ? null : Math.max(0, parseFloat(raw) || 0);
  let paid;
  let status;
  if (explicitPaid !== null) {
    paid = Math.min(explicitPaid, total); // cap, change is cash
    status = paid >= total ? 'COMPLETED' : paid > 0 ? 'PARTIAL' : 'PENDING';
  } else {
    paid = isCredit ? 0 : total;
    status = isCredit ? 'PENDING' : 'COMPLETED';
  }
  const tendered = explicitPaid !== null ? explicitPaid : (isCredit ? 0 : total);
  return { explicitPaid, paid, status, tendered };
}

/**
 * What a UPI QR asks for now: the typed amount, to the paisa, when it is less
 * than the bill, otherwise the bill (the phone's upiAmount). The saved figures
 * come from resolvePaid; this only words the request for money.
 */
export function upiAmount(amountReceived, total) {
  const { explicitPaid } = resolvePaid(amountReceived, total, false);
  if (explicitPaid === null) return total;
  return r2(explicitPaid) < r2(total) ? r2(explicitPaid) : total;
}

/**
 * What the client will owe after this bill: what they owe now plus only the
 * part of this bill that goes on the account (bill minus paid now). It used to
 * add the whole bill, so a part payment read too high (2,350 + 1,389 = 3,739
 * where 3,239 is true).
 */
export function owedAfterBill(owes, total, paidNow) {
  const onAccount = Math.max(0, (Number(total) || 0) - (Number(paidNow) || 0));
  return r2((Number(owes) || 0) + onAccount);
}

/** Bill minus paid now, never below zero: what goes on the client's account. */
export function toAccount(total, paidNow) {
  return r2(Math.max(0, (Number(total) || 0) - (Number(paidNow) || 0)));
}

const NICE = [100, 200, 500, 1000, 2000, 5000, 10000, 20000, 50000];

/**
 * Amount chips under the field. Part payment (Client credit): the two largest
 * round amounts under the bill (500 and 1,000 on a 1,389 bill). Paid now:
 * the next two round amounts at or above it (notes the customer hands over).
 * Then Exact. "Nothing now" only when a client is on the bill: a walk-in left
 * owing is an open owner decision, so the screen does not offer it.
 */
export function amountChips(total, { credit = false, hasClient = false } = {}) {
  const bill = r2(total);
  const out = [];
  if (bill > 0) {
    if (credit) {
      NICE.filter((n) => n < bill).slice(-2).forEach((n) => out.push({ key: `n${n}`, label: null, value: n }));
    } else {
      const ups = [];
      for (const step of [100, 500, 1000, 2000, 5000]) {
        const v = Math.ceil(bill / step) * step;
        if (v > bill && !ups.includes(v)) ups.push(v);
      }
      ups.sort((a, b) => a - b).slice(0, 2).forEach((n) => out.push({ key: `n${n}`, label: null, value: n }));
    }
    out.push({ key: 'exact', label: 'Exact', value: bill });
  }
  if (hasClient) out.push({ key: 'nothing', label: 'Nothing now', value: 0 });
  return out;
}
