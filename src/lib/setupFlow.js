/**
 * First-time setup, as steps (approved setup-01 to 13). Pure helpers only:
 * what each step needs before Continue, the state search, and the words the
 * plan cards and the welcome card show. Shop creation itself stays in
 * TenantSetup, exactly as it was.
 */
import { INDIAN_STATES } from './gstStates';
import { PLANS } from './tenancy';

export const SETUP_STEPS = ['Plan', 'Type', 'Name', 'Phone', 'Address', 'State'];

/**
 * The address step (approved setup-05) asks for five parts. They are joined
 * into business_profile.address, the one line every bill prints. Since
 * 20261206 the parts are also stored beside it (address_line1, address_area,
 * address_landmark, address_city, address_pin) and the database keeps the line
 * in step with them (shop_address_line, which must give the same line as
 * joinAddress below). A server without those columns stores the line only.
 */
export const EMPTY_ADDRESS = Object.freeze({ line1: '', area: '', landmark: '', city: '', pin: '' });

/** create-tenant keeps the first 500 characters; refuse rather than cut. */
export const ADDRESS_MAX = 500;

// One line, no doubled commas: newlines and runs of spaces become one space,
// and commas or spaces left at either end are dropped.
const tidy = (s) => String(s ?? '').replace(/\s+/g, ' ').trim().replace(/^[,\s]+|[,\s]+$/g, '');

/**
 * Fixed order, as an Indian address is written and as it prints on one line:
 * "14, 2nd Cross, Jayanagar, Near the bus stop, Bengaluru - 560041".
 * The landmark is left out when empty.
 */
export const joinAddress = (a = EMPTY_ADDRESS) => {
  const city = tidy(a.city);
  const pin = String(a.pin ?? '').trim();
  const tail = [city, pin].filter(Boolean).join(' - ');
  return [tidy(a.line1), tidy(a.area), tidy(a.landmark), tail].filter(Boolean).join(', ');
};

/**
 * What is wrong with each part, as the words shown under the field. An empty
 * object means the address may be saved.
 */
export const addressErrors = (a = EMPTY_ADDRESS) => {
  const e = {};
  if (!tidy(a.line1)) e.line1 = 'Enter the building or shop number and street.';
  if (!tidy(a.area)) e.area = 'Enter the area or locality.';
  if (!tidy(a.city)) e.city = 'Enter the city.';
  const pin = String(a.pin ?? '').trim();
  if (!pin) e.pin = 'Enter the 6-digit PIN code.';
  else if (!/^\d+$/.test(pin)) e.pin = 'PIN code can have numbers only.';
  else if (pin.length !== 6) e.pin = `PIN code must be 6 digits. This one has ${pin.length}.`;
  if (!Object.keys(e).length && joinAddress(a).length > ADDRESS_MAX) {
    e.line1 = `The address is too long to print. Keep it under ${ADDRESS_MAX} characters in all.`;
  }
  return e;
};

export const addressOk = (a) => Object.keys(addressErrors(a)).length === 0;

/** The parts as the server stores them: tidy, empty as ''. */
export const partsForServer = (a = EMPTY_ADDRESS) => ({
  line1: tidy(a.line1), area: tidy(a.area), landmark: tidy(a.landmark),
  city: tidy(a.city), pin: String(a.pin ?? '').replace(/\s/g, ''),
});

// ── After setup: the address in Settings (approved address-01 to 05) ─────────

const PART_COLS = { line1: 'address_line1', area: 'address_area', landmark: 'address_landmark', city: 'address_city', pin: 'address_pin' };

/**
 * Does this server keep the parts? Feature-detected from the profile row
 * itself (select * returns the columns only where they exist), so a database
 * without 20261206 gets today's single field.
 */
export const hasAddressParts = (profile) => !!profile && Object.prototype.hasOwnProperty.call(profile, 'address_line1');

const anyPart = (p) => Object.values(PART_COLS).some((c) => String(p?.[c] ?? '').trim());

/**
 * A shop with an address line and no parts: made before parts were kept, or
 * last changed by an older app (which clears them). Its line is shown as it
 * is, and the edit form puts it, unchanged, in the street line.
 */
export const isOlderShopAddress = (profile) =>
  hasAddressParts(profile) && !anyPart(profile) && !!String(profile?.address ?? '').trim();

/** The edit form's starting parts. Nothing is split or guessed from an old line. */
export const addressFormFrom = (profile = {}) => {
  if (anyPart(profile)) {
    return Object.fromEntries(Object.entries(PART_COLS).map(([k, c]) => [k, String(profile?.[c] ?? '')]));
  }
  return { ...EMPTY_ADDRESS, line1: String(profile?.address ?? '') };
};

/**
 * The read view, three lines as the bill prints the parts: street and area,
 * the landmark (greyed), then city, PIN and state. Null when there are no
 * parts (show the old line instead).
 */
export const addressReadLines = (profile = {}) => {
  if (!anyPart(profile)) return null;
  const a = addressFormFrom(profile);
  const first = [tidy(a.line1), tidy(a.area)].filter(Boolean).join(', ');
  const cityPin = [tidy(a.city), String(a.pin ?? '').trim()].filter(Boolean).join(' ');
  const last = [cityPin, String(profile?.state ?? '').trim()].filter(Boolean).join(', ');
  return { first, landmark: tidy(a.landmark), last };
};

/**
 * The checks before Settings saves, in the words drawn for Settings
 * (address-04). Same rules as setup's addressErrors.
 */
export const settingsAddressErrors = (a = EMPTY_ADDRESS) => {
  const e = addressErrors(a);
  if (e.city) e.city = 'Add the city. It prints on every bill.';
  const pin = String(a.pin ?? '').trim();
  if (e.pin && /^\d+$/.test(pin) && pin.length !== 6) e.pin = `PIN code must be 6 digits. This has ${pin.length}.`;
  return e;
};

/**
 * The footer line while editing. A dropped connection is never "Not saved"
 * (it may have gone through); that case has its own line with Check again.
 */
export const addressFooterWords = ({ nErr = 0, failure = null } = {}) => {
  if (nErr) return `Fix the ${nErr === 1 ? 'marked field' : `${nErr} marked fields`} to save.`;
  if (failure?.kind === 'UNCONFIRMED') return 'Could not confirm the save. Check again';
  if (failure) return 'Not saved. Reason shown above.';
  return 'Only the address is saved here. New bills and reprints show this address.';
};

/**
 * May the person leave this step? The same fields the old single form
 * required, one at a time: name and phone trimmed, a valid address, a state
 * picked.
 */
export const canContinue = (step, f) => {
  switch (step) {
    case 1: return !!f.plan;
    case 2: return !!f.businessType;
    case 3: return !!f.businessName?.trim();
    case 4: return !!f.businessPhone?.trim();
    case 5: return addressOk(f.address);
    case 6: return !!f.businessState;
    default: return false;
  }
};

/** Every field present, and the address valid. */
export const canCreate = (f) =>
  !!(f.businessName?.trim() && f.businessPhone?.trim() && addressOk(f.address) && f.businessState);

/** States whose name matches what was typed (case and spaces ignored). */
export const filterStates = (query, list = INDIAN_STATES) => {
  const q = String(query || '').trim().toLowerCase().replace(/\s+/g, ' ');
  if (!q) return list;
  return list.filter((s) => s.name.toLowerCase().includes(q) || s.code === q);
};

// Card numbers come from tenancy.js PLANS, so a price, bill cap or seat cap
// changed there shows here without a second edit.
const priceOf = (id) => PLANS[id].price.replace('/yr', '');
/** "300 bills a month" / "Unlimited bills". */
export const billsLine = (id) => (PLANS[id].maxInvoices < 0 ? 'Unlimited bills' : `${PLANS[id].maxInvoices.toLocaleString('en-IN')} bills a month`);
/** "1 user" / "3 users" / "Unlimited users". */
export const usersLine = (id) => {
  const n = PLANS[id].maxUsers;
  if (n < 0) return 'Unlimited users';
  return `${n} user${n === 1 ? '' : 's'}`;
};

/** Plan cards on step 1. Prices and limits read from tenancy.js PLANS. */
export const SETUP_PLANS = [
  {
    id: 'FREE', label: 'Free', price: priceOf('FREE'), per: '', tagline: 'Try everything a single shop needs.',
    features: ['Dashboard, inventory', 'Sales and counter', 'GST invoices', 'Clients, expenses', billsLine('FREE'), usersLine('FREE')],
    locked: ['Purchases, suppliers', 'Reports, payroll'],
  },
  {
    id: 'GROWTH', label: 'Growth', price: priceOf('GROWTH'), per: '/ year', tagline: 'For a shop finding its feet.', badge: 'Most popular',
    features: ['All Free features', 'Purchases and suppliers', 'Estimates', 'Basic reports, Profit & Loss', 'GSTR export', billsLine('GROWTH'), usersLine('GROWTH')],
    locked: ['Detailed reports', 'Payroll', 'Vehicles, manufacturing', 'Multi-location stock'],
  },
  {
    id: 'PRO', label: 'Pro', price: priceOf('PRO'), per: '/ year', tagline: 'For growing teams.',
    features: ['All Growth features', 'Detailed reports', 'Payroll and attendance', 'Vehicles and routes', 'Manufacturing', 'Multi-location stock', 'Price lists, WAC costing', `${billsLine('PRO')}, ${usersLine('PRO')}`],
    locked: ['Audit log', 'Barcode labels'],
  },
  {
    id: 'ENTERPRISE', label: 'Enterprise', price: priceOf('ENTERPRISE'), per: '/ year', tagline: 'For several locations.',
    features: ['All Pro features', 'Audit log', 'Barcode labels', 'Priority support', usersLine('ENTERPRISE')],
    locked: [],
  },
];

export const planLabel = (id) =>
  (SETUP_PLANS.find((p) => p.id === String(id || '').toUpperCase()) || SETUP_PLANS[0]).label;

/**
 * "What is included" on the welcome card, by the plan the shop was created
 * on. STARTER is the old name for GROWTH.
 */
const INCLUDES = {
  FREE: {
    items: ['Dashboard', 'Inventory', 'Sales, counter and GST invoices', 'Clients', 'Expenses and Day Book', billsLine('FREE')],
    more: 'Purchases, suppliers and reports come with Growth; payroll with Pro.',
  },
  GROWTH: {
    items: ['Dashboard and basic reports', 'Inventory and purchases', 'Sales, counter and GST invoices', 'Clients and suppliers', 'Estimates', 'Expenses and Day Book', 'GSTR export', billsLine('GROWTH')],
    more: 'Detailed reports, payroll, vehicles, manufacturing and multi-location stock come with Pro.',
  },
  PRO: {
    items: ['Everything in Growth', 'Detailed reports', 'Payroll and attendance', 'Vehicles and routes', 'Manufacturing', 'Multi-location stock', 'Price lists and WAC costing', billsLine('PRO')],
    more: 'Audit log and barcode labels come with Enterprise.',
  },
  ENTERPRISE: {
    items: ['Everything in Pro', 'Audit log', 'Barcode labels', 'Priority support', usersLine('ENTERPRISE')],
    more: null,
  },
};

export const welcomeIncludes = (plan) => {
  const p = String(plan || '').toUpperCase();
  return INCLUDES[p === 'STARTER' ? 'GROWTH' : p] || INCLUDES.FREE;
};

/** The four first-day tasks after the shop exists. */
export const ONBOARD_STEPS = [
  { id: 'profile', title: 'Business profile', small: 'GSTIN, logo and bank details for invoices',
    q: 'Add your GST number, logo and bank details', qs: 'They print on every invoice. Takes about two minutes.',
    go: 'Open Settings, Business', path: '/settings' },
  { id: 'product', title: 'First product', small: 'With HSN code and GST rate',
    q: 'Add your first product', qs: 'Include the HSN code and GST rate so bills come out right.',
    go: 'Go to Inventory', path: '/inventory' },
  { id: 'client', title: 'First client', small: 'Save a customer for fast billing',
    q: 'Add your first client', qs: 'Add their GSTIN for B2B bills. Walk-in customers need nothing.',
    go: 'Go to Clients', path: '/clients' },
  { id: 'sale', title: 'First sale', small: 'A counter sale or a GST invoice',
    q: 'Make your first sale', qs: 'A quick counter sale, or a formal GST invoice.',
    go: 'Go to Sales', path: '/sales' },
];

/** Pill on each checklist row: done, the current one, skipped, or still to come. */
export const rowState = (i, current, completed, id) => {
  if (completed.has(id)) return 'done';
  if (i === current) return 'now';
  if (i < current) return 'skipped';
  return 'next';
};
