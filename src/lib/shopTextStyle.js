// The shop's "Text style" choice, held once for the whole app.
//
// Stored in the free-form `settings` table (key 'text_style', value
// 'proper' | 'upper' | 'as_typed'), the same table and shape as
// 'expense_categories', so no migration. A shop with no row is Proper Case.
// The phone reads the same row (mobile_app/lib/core/shop_text_style.dart).
//
// Write paths read it synchronously (getShopTextStyle) so the value cased
// before an insert, an update or an offline queue entry is the one the shop
// chose; screens read it through useShopTextStyle.

import { useSyncExternalStore } from 'react';
import { supabase } from './supabase';
import { applyTextStyle, caseFields, normalizeTextStyle } from './textCase';
import { isMissingRpc } from './backupStatus';
import { withStatus } from './serverReach';

export const TEXT_STYLE_KEY = 'text_style';
const cacheKey = (tenantId) => `bl_text_style:${tenantId}`;

let current = 'proper';
const listeners = new Set();
const emit = () => listeners.forEach((l) => l());

const readCache = (tenantId) => {
  try { return localStorage.getItem(cacheKey(tenantId)); } catch { return null; }
};
const writeCache = (tenantId, style) => {
  try { localStorage.setItem(cacheKey(tenantId), style); } catch { /* private mode: the server copy is the truth */ }
};

export const getShopTextStyle = () => current;

/** Set the in-memory value (tests, and after a load or save). */
export const setShopTextStyleLocal = (style) => {
  const next = normalizeTextStyle(style);
  if (next !== current) { current = next; emit(); }
};

/**
 * Load the shop's style. The cached copy applies at once (offline start);
 * the server row then replaces it. A failed read is logged and keeps the
 * cached or default value: casing is a convenience and must never block.
 */
export const loadShopTextStyle = async (tenantId) => {
  if (!tenantId) { setShopTextStyleLocal('proper'); return; }
  setShopTextStyleLocal(readCache(tenantId));
  const { data, error } = await supabase.from('settings').select('value')
    .eq('key', TEXT_STYLE_KEY).eq('tenant_id', tenantId).maybeSingle();
  if (error) {
    console.error('[textStyle] could not read the shop text style; keeping', current, error);
    return;
  }
  const style = normalizeTextStyle(data?.value);
  writeCache(tenantId, style);
  setShopTextStyleLocal(style);
};

/**
 * The server's refusal in plain words: "SHOP_SETTING_FORBIDDEN: Only the shop
 * owner can change this." reads "Only the shop owner can change this.". The
 * stable code stays on the error as `reason`; anything else (a dropped
 * connection included) is returned untouched, so lib/writeOutcome still
 * tells "refused" from "could not confirm".
 */
export const plainShopSettingError = (error) => {
  const msg = String(error?.message || '');
  const m = /^(SHOP_SETTING_[A-Z_]+):\s*(.+)$/s.exec(msg);
  if (!m) return error;
  const plain = new Error(m[2].trim());
  plain.reason = m[1];
  plain.code = error.code;
  plain.cause = error;
  return plain;
};

/**
 * Save the shop's style. Returns { error } so the screen can say why.
 *
 * Through set_shop_setting (20261231_shop_preferences_permission): the owner
 * or a Settings-edit role, on any plan. A server without that function (it
 * answers PGRST202 before running anything) gets today's direct save.
 */
export const saveShopTextStyle = async (tenantId, style) => {
  if (!tenantId) return { error: new Error('No shop is open.') };
  const value = normalizeTextStyle(style);
  let { error } = withStatus(await supabase.rpc('set_shop_setting',
    { p_tenant_id: tenantId, p_key: TEXT_STYLE_KEY, p_value: value }));
  if (error && isMissingRpc(error)) {
    ({ error } = withStatus(await supabase.from('settings')
      .upsert({ key: TEXT_STYLE_KEY, value, tenant_id: tenantId }, { onConflict: 'key,tenant_id' })));
  }
  if (error) {
    console.error('[textStyle] save failed:', error);
    return { error: plainShopSettingError(error) };
  }
  writeCache(tenantId, value);
  setShopTextStyleLocal(value);
  return { error: null };
};

/**
 * After a save the connection dropped on: read the row back. true = the
 * server holds `style`, false = it does not; throws when the read fails.
 */
export const shopTextStyleSaved = async (tenantId, style) => {
  const { data, error } = await supabase.from('settings').select('value')
    .eq('key', TEXT_STYLE_KEY).eq('tenant_id', tenantId).maybeSingle();
  if (error) throw error;
  const saved = data?.value === normalizeTextStyle(style);
  if (saved) { writeCache(tenantId, normalizeTextStyle(style)); setShopTextStyleLocal(style); }
  return saved;
};

const subscribe = (l) => { listeners.add(l); return () => listeners.delete(l); };
export const useShopTextStyle = () => useSyncExternalStore(subscribe, getShopTextStyle, getShopTextStyle);

/** A name-like value in the shop's style. */
export const caseName = (text) => applyTextStyle(text, current);
/** A copy of a row with its name-like keys in the shop's style. */
export const caseRow = (row, keys) => caseFields(row, keys, current);

// The value setter React's onChange listens behind: setting through it and
// firing 'input' makes React run the field's own onChange with the new value,
// so any form (controlled or not, whatever its handler reads) takes it.
const protoOf = (el) => {
  if (typeof HTMLTextAreaElement !== 'undefined' && el instanceof HTMLTextAreaElement) return HTMLTextAreaElement.prototype;
  if (typeof HTMLInputElement !== 'undefined' && el instanceof HTMLInputElement) return HTMLInputElement.prototype;
  return null;
};
const setNativeValue = (el, value) => {
  const setter = protoOf(el) && Object.getOwnPropertyDescriptor(protoOf(el), 'value')?.set;
  if (setter) setter.call(el, value); else el.value = value;
  if (typeof el.dispatchEvent === 'function') el.dispatchEvent(new Event('input', { bubbles: true }));
};

/**
 * onBlur for a name-like field: on leaving it the text is put in the shop's
 * style, so the user sees the result before saving. Never while typing (no
 * cursor jumps). Pass the field's own onBlur to keep it.
 */
export const caseOnBlur = (ownOnBlur) => (e) => {
  const el = e?.target;
  if (el && typeof el.value === 'string') {
    const next = caseName(el.value);
    if (next !== el.value) setNativeValue(el, next);
  }
  if (ownOnBlur) ownOnBlur(e);
};
/** The plain handler, for a field with no onBlur of its own. */
export const nameBlur = caseOnBlur();

/**
 * The name-like columns of each table: the save-time safety net cases these
 * (and only these) in the write hooks, before the insert, the update or the
 * offline queue entry, so the queued row carries the cased value too. Codes,
 * numbers, contact details and notes are never listed. One place.
 */
export const NAME_FIELDS = Object.freeze({
  products: ['name', 'category', 'brand'],
  product_categories: ['name'],
  inventory_locations: ['name', 'address'],
  clients: ['name', 'contact', 'contact_person', 'address'],
  suppliers: ['name', 'contact_person', 'address'],
  users: ['name'],
  vehicles: ['name', 'driverName', 'driver_name'],
  employees: ['name'],
  accounts: ['name', 'bank_name', 'lender'],
  expense_categories: ['name'],
  address_parts: ['line1', 'area', 'landmark', 'city'],
});
