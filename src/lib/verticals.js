// ─────────────────────────────────────────────────────────────────────────
// Vertical foundation (Stage A)
//
// One platform, many verticals. A tenant's `business_type` selects a default
// module set + a terminology map. `tenant.modules` (jsonb) is a per-tenant
// override layer on top of the defaults. Everything vertical-aware reads from
// here — nav gating, terminology, registration. Add a vertical = add an entry,
// not a rewrite.
//
// THIS AXIS IS CLIENT-SIDE, DELIBERATELY. The database enforces the PLAN axis
// (has_module_access + the plan_gate_* RLS policies) because a plan is an
// entitlement: letting a Free tenant reach Enterprise data would be a billing
// hole. A vertical toggle is not an entitlement, it is a preference about which
// parts of a paid-for product a shop wants to see. A restaurant that flips
// `vehicles` on is not stealing anything.
//
// So: never put anything behind a vertical toggle that must not be reached.
// Use the plan axis for that. This one decides what is SHOWN.
// ─────────────────────────────────────────────────────────────────────────

export const BUSINESS_TYPES = ['RETAIL', 'WHOLESALE', 'RESTAURANT', 'SERVICES'];

// The words for each kind of business (approved industry pictures, stage 1).
// `soon`: it cannot be chosen yet; a shop that already is one keeps it.
export const VERTICAL_META = {
  RETAIL:     { label: 'Shop',                          tagline: 'You sell over a counter' },
  WHOLESALE:  { label: 'Van / wholesale distribution',  tagline: 'You deliver to shops by van' },
  RESTAURANT: { label: 'Restaurant',                    tagline: 'Tables and kitchen', soon: true },
  SERVICES:   { label: 'Services',                      tagline: 'Appointments and repairs', soon: true },
};

// What a Shop sells, in the order it is asked.
export const SELLS_LABELS = {
  grocery: 'Grocery', hardware: 'Hardware', stationery: 'Stationery', bakery: 'Bakery',
  vegetables_fish: 'Vegetables or fish', mobile: 'Mobile phones', parts: 'Vehicle parts', other: 'Other',
};

// Module keys gate nav, routes and POS mode. Keep these stable — they are the
// vocabulary the rest of the app checks against.
//   Shared spine (always on, every vertical): dashboard, clients, sales,
//   invoices, expenses, reports, suppliers, purchases, daybook, settings, users.
//   The map below only lists the *vertical-specific* toggles; spine modules are
//   implied true and never gated.
export const DEFAULT_MODULES = {
  RETAIL: {
    inventory: true,
    orders: true,
    manufacturing: true,
    vehicles: true,        // van-sale / route
    pos: true,
    payroll: true,
    // restaurant-only
    tables: false, kot: false, modifiers: false, recipe_deduct: false, channels: false,
    // services-only
    appointments: false,
    // Capability packs. Off everywhere by default: a pack adds FIELDS to
    // the catalog, and a shop that does not sell parts should not be
    // asked for a part number. Any vertical can switch one on -- a retail
    // shop that also does repairs is the ordinary case, not the edge.
    automotive: false,
    supermarket: false,
  },
  RESTAURANT: {
    inventory: true,       // ingredient stock
    manufacturing: true,   // recipes / BOM (food costing)
    pos: true,
    payroll: true,
    orders: false,
    vehicles: false,
    // restaurant features
    tables: true, kot: true, modifiers: true,
    recipe_deduct: true,   // R5 — BOM ingredients auto-deducted on dish sale
    channels: false,       // phase R7 — Swiggy/Zomato via middleware
    appointments: false,
    // Capability packs. Off everywhere by default: a pack adds FIELDS to
    // the catalog, and a shop that does not sell parts should not be
    // asked for a part number. Any vertical can switch one on -- a retail
    // shop that also does repairs is the ordinary case, not the edge.
    automotive: false,
    supermarket: false,
  },
  SERVICES: {
    // The service catalog IS the inventory module, gated by `inventory` and
    // relabelled through TERMS below. A separate `service_catalog` flag used
    // to sit here declaring the same thing and gating nothing — no navItem
    // and no route ever asked for it. One switch, or the label and the
    // behaviour drift apart.
    inventory: true,       // = service catalog (no stock; relabelled)
    manufacturing: false,
    vehicles: false,
    orders: false,
    pos: true,             // counter billing
    payroll: true,
    tables: false, kot: false, modifiers: false, recipe_deduct: false, channels: false,
    // services features
    appointments: true,
    // Capability packs. Off everywhere by default: a pack adds FIELDS to
    // the catalog, and a shop that does not sell parts should not be
    // asked for a part number. Any vertical can switch one on -- a retail
    // shop that also does repairs is the ordinary case, not the edge.
    automotive: false,
    supermarket: false,
  },
};

// Van / wholesale: as Retail, without Manufacturing (the owner can switch it on).
DEFAULT_MODULES.WHOLESALE = { ...DEFAULT_MODULES.RETAIL, manufacturing: false };

// What a RETAIL shop sells (tenants.sells) moves some defaults. The database
// has the same list (shop_switch_defaults, 20270312) and verticals.test.js
// compares the two. Not chosen (null), or `other`: the plain Retail set.
export const SELLS_DEFAULTS = {
  grocery:         { vehicles: false, manufacturing: false, supermarket: true },
  vegetables_fish: { vehicles: false, manufacturing: false, supermarket: true },
  hardware:        { manufacturing: false },
  stationery:      { vehicles: false, manufacturing: false },
  bakery:          { vehicles: false },
  mobile:          { vehicles: false, manufacturing: false },
  parts:           { automotive: true },
  other:           {},
};

/** The switches a shop starts with, before its owner's own and its plan. */
export function defaultModules(businessType, sells) {
  const type = normalizeType(businessType);
  const bySells = type === 'RETAIL' && Object.hasOwn(SELLS_DEFAULTS, sells ?? '') ? SELLS_DEFAULTS[sells] : {};
  return { ...DEFAULT_MODULES[type], ...bySells };
}

// What each toggle MEANS, for the screen that switches them. Without this the
// settings page would render raw keys like `recipe_deduct`, which is a database
// column name, not a sentence a shopkeeper can act on.
//
// `plan` names the plan module the feature ALSO needs, where the two axes
// overlap. Turning a vertical toggle on cannot buy you a feature your plan does
// not include, and the screen has to be able to say so rather than offering a
// switch that appears to do nothing.
export const MODULE_META = {
  inventory:     { label: 'Stock & catalog',      help: 'Products, stock levels and valuation.', plan: 'inventory' },
  pos:           { label: 'Counter billing',      help: 'The point-of-sale screen.',             plan: 'sales' },
  orders:        { label: 'Order pipeline',       help: 'Quote to order to delivery.',           plan: 'sales' },
  manufacturing: { label: 'Manufacturing',        help: 'Bills of materials and production.',    plan: 'manufacturing' },
  vehicles:      { label: 'Vehicles & routes',    help: 'Van sales and delivery routes.',        plan: 'vehicles' },
  payroll:       { label: 'Staff & payroll',      help: 'Employees, attendance and salary.',     plan: 'payroll' },
  appointments:  { label: 'Appointments',         help: 'Bookings against a service catalog.',   plan: 'appointments' },
  tables:        { label: 'Tables',               help: 'Floor plan and table-wise orders.',     plan: 'sales' },
  kot:           { label: 'Kitchen display',      help: 'Send tickets to the kitchen screen.',   plan: 'kds' },
  modifiers:     { label: 'Item modifiers',       help: 'Add-ons and options on a line.',        plan: 'inventory' },
  recipe_deduct: { label: 'Deduct ingredients',   help: 'Take recipe ingredients out of stock on sale.', plan: 'manufacturing' },
  channels:      { label: 'Delivery channels',    help: 'Aggregator orders. Not built yet.',     plan: 'sales' },
  automotive:    { label: 'Parts catalog',        help: 'Part number, OEM cross-reference, vehicle fitment and warranty on every item.', plan: 'inventory' },
  supermarket:   { label: 'Weighing-scale labels', help: 'Scan a scale label and the till reads the weight or price off it instead of asking for the quantity.', plan: 'sales' },
};

// Every key the app knows. pos, orders, tables, modifiers and channels do
// nothing today, so no screen offers them.
export const MODULE_KEYS = Object.keys(DEFAULT_MODULES.RETAIL);

const SHOP_SWITCHES = ['inventory', 'vehicles', 'manufacturing', 'payroll', 'supermarket', 'automotive'];
const SWITCHES = {
  RETAIL: SHOP_SWITCHES,
  WHOLESALE: SHOP_SWITCHES,
  RESTAURANT: ['inventory', 'kot', 'recipe_deduct', 'manufacturing', 'payroll', 'vehicles'],
  SERVICES: ['inventory', 'appointments', 'payroll', 'vehicles', 'manufacturing'],
};
const LIVE_SWITCHES = [...new Set(Object.values(SWITCHES).flat())];

/**
 * The switches Settings lists for this shop: those of its kind, and any other
 * that is on or that the owner set, so nothing in use is out of reach.
 */
export function switchesFor(tenant) {
  const own = ownSwitches(tenant);
  const now = resolveModules(tenant);
  const usual = SWITCHES[normalizeType(tenant?.business_type)];
  return [...usual, ...LIVE_SWITCHES.filter((k) => !usual.includes(k) && (now[k] || k in own))];
}

/** The switches the owner set by hand (tenants.modules), as { key: on }. */
export function ownSwitches(tenant) {
  const m = tenant?.modules;
  if (!m || typeof m !== 'object') return {};
  return Object.fromEntries(Object.entries(m).filter(([k, v]) => LIVE_SWITCHES.includes(k) && typeof v === 'boolean'));
}

/** "Shop, Grocery" / "Van / wholesale distribution". */
export function kindWords(businessType, sells) {
  const type = normalizeType(businessType);
  const what = type === 'RETAIL' && Object.hasOwn(SELLS_LABELS, sells ?? '') ? SELLS_LABELS[sells] : '';
  return [VERTICAL_META[type].label, what].filter(Boolean).join(', ');
}

/** What choosing this kind of goods shows and hides, against a plain Shop. */
export function sellsStartsWith(sells) {
  const plain = DEFAULT_MODULES.RETAIL;
  const diff = Object.entries(SELLS_DEFAULTS[sells] || {}).filter(([k, v]) => plain[k] !== v);
  const names = (on) => diff.filter(([, v]) => v === on).map(([k]) => MODULE_META[k].label.toLowerCase().replace('&', 'and'));
  return { shown: names(true), hidden: names(false) };
}

// Terminology — only the labels that differ per vertical. Anything not
// overridden falls back to the RETAIL/base word.
const BASE_TERMS = {
  product: 'Product', products: 'Products',
  inventory: 'Inventory',
  customer: 'Customer', customers: 'Customers',
  sale: 'Sale', sales: 'Sales',
  catalog: 'Catalog',
  recipe: 'Bill of Materials', recipes: 'Bills of Materials',
  build: 'Build',
};

export const TERMS = {
  RETAIL: { ...BASE_TERMS },
  WHOLESALE: { ...BASE_TERMS },
  RESTAURANT: {
    ...BASE_TERMS,
    product: 'Dish', products: 'Dishes',
    inventory: 'Menu',
    customer: 'Guest', customers: 'Guests',
    sale: 'Order', sales: 'Orders',
    catalog: 'Menu',
    recipe: 'Recipe', recipes: 'Recipes',
    build: 'Prep',
  },
  SERVICES: {
    ...BASE_TERMS,
    product: 'Service', products: 'Services',
    inventory: 'Service Catalog',
    sale: 'Booking', sales: 'Bookings',
    catalog: 'Service Catalog',
  },
};

// Normalize whatever the DB hands back to a known type.
export function normalizeType(businessType) {
  const t = String(businessType || 'RETAIL').toUpperCase();
  return Object.hasOwn(DEFAULT_MODULES, t) ? t : 'RETAIL';
}

// Effective modules = the defaults for the kind of shop and what it sells,
// overlaid with the switches the owner set.
export function resolveModules(tenant) {
  const overrides = (tenant && typeof tenant.modules === 'object' && tenant.modules) || {};
  return { ...defaultModules(tenant?.business_type, tenant?.sells), ...overrides };
}

// Single module check. Unknown keys default to enabled (spine modules aren't
// listed in the map and must not be hidden).
export function isModuleEnabled(modules, key) {
  if (!modules || !(key in modules)) return true;
  return !!modules[key];
}

// Terminology lookup with graceful fallback.
export function term(businessType, key) {
  const type = normalizeType(businessType);
  return (TERMS[type] && TERMS[type][key]) || BASE_TERMS[key] || key;
}
