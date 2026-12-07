import React from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * Which fields take the shop's Text style on screen. The real Input is tested
 * directly (its blur cases only when `cased`); the screens are rendered with
 * an Input that prints its `cased` flag, so a NEVER field (GSTIN, email,
 * phone, barcode, SKU, HSN) picking it up by mistake fails here.
 */
globalThis.React = React;

const { Input: RealInput } = await vi.importActual('../components/ui/input.jsx');
const store = await import('./shopTextStyle');

vi.mock('../components/ui/input', async () => {
  const R = await import('react');
  const Input = R.forwardRef(({ cased, ...p }, ref) => R.createElement('input', { ...p, ref, 'data-cased': cased ? 'yes' : 'no' }));
  return { Input };
});
vi.mock('../components/ui/Dialog', async () => {
  const R = await import('react');
  return { default: ({ children, footer }) => R.createElement('div', null, children, footer) };
});
vi.mock('../context/TenantContext', () => ({
  useTenant: () => ({ businessType: 'RETAIL', isModuleOn: () => false, currentTenantId: 't1', businessProfile: {} }),
}));

afterEach(() => store.setShopTextStyleLocal('proper'));

const blurWith = (onBlur, value) => {
  const target = { value };
  onBlur({ target });
  return target.value;
};

describe('the shared Input', () => {
  it('cased: blur puts the text in the shop style', () => {
    const el = RealInput.render({ cased: true }, null);
    expect(blurWith(el.props.onBlur, '  PARLE G BISCUIT ')).toBe('Parle G Biscuit');
  });
  it('cased: follows the shop style (UPPER CASE, As typed)', () => {
    const el = RealInput.render({ cased: true }, null);
    store.setShopTextStyleLocal('upper');
    expect(blurWith(el.props.onBlur, 'ravi kumar')).toBe('RAVI KUMAR');
    store.setShopTextStyleLocal('as_typed');
    expect(blurWith(el.props.onBlur, 'rAVI')).toBe('rAVI');
  });
  it('cased keeps the field\'s own onBlur', () => {
    const own = vi.fn();
    const el = RealInput.render({ cased: true, onBlur: own }, null);
    blurWith(el.props.onBlur, 'ravi');
    expect(own).toHaveBeenCalledTimes(1);
  });
  it('not cased: nothing is attached, the value is never touched', () => {
    const own = vi.fn();
    expect(RealInput.render({}, null).props.onBlur).toBeUndefined();
    expect(RealInput.render({ onBlur: own }, null).props.onBlur).toBe(own);
  });
});

const casedFlags = (html) => {
  const out = {};
  for (const m of html.matchAll(/<input[^>]*>/g)) {
    const tag = m[0];
    const key = (/id="([^"]+)"/.exec(tag) || /placeholder="([^"]+)"/.exec(tag) || [])[1];
    const flag = (/data-cased="(yes|no)"/.exec(tag) || [])[1];
    if (key && flag) out[key] = flag;
  }
  return out;
};

describe('Add client form', () => {
  it('cases name, contact and address; never phone, email, PIN or GSTIN', async () => {
    const { default: ClientForm } = await import('../components/clients/ClientForm.jsx');
    const f = casedFlags(renderToStaticMarkup(<ClientForm addClient={() => {}} updateClient={() => {}} onCancel={() => {}} />));
    expect(f).toMatchObject({
      'Business or client name': 'yes', 'Person to ask for': 'yes', 'Shop, street, area, city': 'yes',
      'Mobile number': 'no', 'billing@example.com': 'no', '6 digits': 'no', '15 characters': 'no',
    });
  });
});

describe('Add supplier form', () => {
  it('cases name and contact person; never phone, GSTIN or email', async () => {
    const { default: SupplierForm } = await import('../components/suppliers/SupplierForm.jsx');
    const f = casedFlags(renderToStaticMarkup(<SupplierForm open onClose={() => {}} addSupplier={() => {}} updateSupplier={() => {}} />));
    expect(f).toMatchObject({ 'sup-name': 'yes', 'sup-contact': 'yes' });
    expect(Object.entries(f).filter(([k]) => !['sup-name', 'sup-contact'].includes(k)).every(([, v]) => v === 'no')).toBe(true);
  });
});

describe('Add item form', () => {
  it('cases name and category; never SKU, barcode or HSN', async () => {
    const { default: AddItemModal } = await import('../pages/inventory/components/AddItemModal.jsx');
    const f = casedFlags(renderToStaticMarkup(
      <AddItemModal isOpen onClose={() => {}} onSave={() => {}} productCategories={[]} tenantId="t1" existingBarcodes={new Set()} />));
    expect(f['it-name']).toBe('yes');
    expect(f['it-cat']).toBe('yes');
    expect(f['it-barcode']).toBe('no');
    const others = Object.entries(f).filter(([k]) => !['it-name', 'it-cat'].includes(k));
    expect(others.length).toBeGreaterThan(3);
    expect(others.every(([, v]) => v === 'no')).toBe(true);
  });
});

describe('save-time safety net keys', () => {
  it('never lists a contact, tax or code column', () => {
    const NEVER = ['email', 'phone', 'gstin', 'gst_no', 'pan', 'pan_no', 'ifsc', 'ifsc_code', 'upi_id', 'hsn', 'hsn_code',
      'barcode', 'sku', 'plate', 'vehicle_no', 'account_no', 'bill_no', 'notes', 'note', 'pin', 'pin_code', 'unit'];
    for (const [table, keys] of Object.entries(store.NAME_FIELDS)) {
      for (const k of keys) expect(NEVER, `${table}.${k}`).not.toContain(k);
    }
  });
  it('caseRow leaves GSTIN, email and barcode exactly as typed', () => {
    const row = { name: 'AMUL BUTTER 500ML', barcode: '8901262010016', gstin: '29abcde1234f1z5', email: 'Orders@AMUL.coop' };
    expect(store.caseRow(row, store.NAME_FIELDS.products)).toEqual({ ...row, name: 'Amul Butter 500ml' });
    expect(store.caseRow(row, store.NAME_FIELDS.suppliers)).toEqual({ ...row, name: 'Amul Butter 500ml' });
  });
});
