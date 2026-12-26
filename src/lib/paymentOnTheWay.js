/**
 * The supplier payments this device has sent and has no answer to yet. A second payment for
 * the same bill does not start before that, whatever screen starts it: the lists, the
 * supplier ledger, "Pay now" in Edit bill. A hold outlives the page that sent the payment.
 * Every request ends (the server calls have a time limit), so none stays for ever.
 *
 *   hold: { lines, suppliers, by, page }
 *     lines      ids of the bill lines, or null for a payment to the whole supplier
 *     suppliers  their ids; a whole-supplier payment meets every bill of that supplier
 *     by         one flow (one press of Pay or Save), whose own steps do not meet it
 *     page       the screen that holds it (usePayCheck)
 *
 * Other tabs are met by the browser's own locks, which end with the tab that has them.
 */
const holds = new Set();
const listeners = new Set();
let version = 0;

const meets = (a, b) => (a.lines && b.lines
  ? a.lines.some((id) => b.lines.includes(id))
  : a.suppliers.some((id) => id && b.suppliers.includes(id)));
const tell = (ended) => { version += 1; for (const fn of [...listeners]) fn(ended); };

/** The payment on its way that `want` would meet, or undefined. This tab's only. */
export const paymentOnTheWay = (want) => [...holds].find((h) => meets(h, want) && !(want.page && h.page === want.page));

const ending = new Set();   // this tab's own locks that are let go, but not given back yet

// One lock: a function that ends it, or null when another tab has it.
const lock = (locks, name, mode) => new Promise((resolve) => {
  const done = locks.request(`bookledger:pay:${name}`, { mode, ifAvailable: true }, (got) => (got
    ? new Promise((end) => { resolve(() => { ending.add(done); end(); }); }) : resolve(null)))
    .catch((err) => { console.error('[payments] the browser gives no lock; other tabs are not asked:', err); resolve(() => {}); })
    .finally(() => { ending.delete(done); });
});

async function lockTabs({ lines, suppliers }) {
  const locks = globalThis.navigator?.locks;
  if (!locks?.request) return () => {};
  await Promise.all([...ending]);
  const names = [...new Set(suppliers.filter(Boolean))].map((id) => [`supplier:${id}`, lines ? 'shared' : 'exclusive'])
    .concat([...new Set(lines || [])].map((id) => [`line:${id}`, 'exclusive']));
  const got = await Promise.all(names.map(([name, mode]) => lock(locks, name, mode)));
  const end = () => got.forEach((fn) => fn?.());
  if (got.every(Boolean)) return end;
  end();
  return null;
}

/** Holds the bills; gives the function that lets them go, or null: one of them has a payment on its way. */
export async function holdForPayment({ lines = null, suppliers, by = {}, page = null }) {
  const hold = { lines, suppliers, by, page };
  if ([...holds].some((h) => meets(h, hold))) return null;
  holds.add(hold);   // at once: a second press in this tab meets it
  tell(null);
  const end = await lockTabs(hold);
  if (!end) { holds.delete(hold); tell(null); return null; }
  return () => { if (!holds.delete(hold)) return; end(); tell(hold); };
}

/** fn(hold) when one has ended, fn(null) when one has started. */
export const onPaymentOnTheWay = (fn) => { listeners.add(fn); return () => { listeners.delete(fn); }; };
export const paymentsVersion = () => version;

export const ON_THE_WAY = 'another payment here is still on its way. Wait for its answer, then look at what is paid';
/** Nothing was sent: the answer of a payment that met one on its way, or whose figures were old. */
export const notSent = (why, more) => ({
  success: false, held: true, ...more,
  error: Object.assign(new Error(why), { status: 409, code: 'PAYMENT_NOT_SENT' }),
});
export const metOnTheWay = () => notSent(ON_THE_WAY, { onTheWay: true });
