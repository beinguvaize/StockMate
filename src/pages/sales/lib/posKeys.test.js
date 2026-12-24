import { describe, it, expect } from 'vitest';
import { posKeyAction, isPrintableKey } from './posKeys';

const k = (key, extra = {}) => ({ key, code: extra.code || '', ctrlKey: false, metaKey: false, altKey: false, shiftKey: false, ...extra });

describe('register keys', () => {
  it('F-keys work everywhere, even inside a field', () => {
    for (const [key, a] of [['F2', 'search'], ['F3', 'client'], ['F6', 'discount'], ['F8', 'hold'], ['F10', 'pay']]) {
      expect(posKeyAction(k(key), { inEditable: true })).toBe(a);
    }
  });

  it('Alt+1..4 picks a method on the payment step only (Alt digit by code, so a Mac works)', () => {
    expect(posKeyAction(k('¡', { altKey: true, code: 'Digit1' }), { stage: 'payment', inEditable: true })).toBe('method:1');
    expect(posKeyAction(k('4', { altKey: true, code: 'Digit4' }), { stage: 'payment' })).toBe('method:4');
    expect(posKeyAction(k('5', { altKey: true, code: 'Digit5' }), { stage: 'payment' })).toBeNull();
    expect(posKeyAction(k('1', { altKey: true, code: 'Digit1' }), { stage: 'items' })).toBeNull();
  });

  it('plain letters and digits are never shortcuts (the barcode gun types them)', () => {
    for (const key of ['1', '7', 'a', 'P', ' ']) {
      expect(posKeyAction(k(key), { stage: 'items', inSearch: true, inEditable: true })).toBeNull();
      expect(posKeyAction(k(key), { stage: 'saved' })).toBeNull();
    }
    expect(isPrintableKey(k('7'))).toBe(true);
    expect(isPrintableKey(k('F2'))).toBe(false);
    expect(isPrintableKey(k('p', { ctrlKey: true }))).toBe(false);
  });

  it('Ctrl/Cmd+P prints on the saved step; Shift combos (Electron menu) are left alone', () => {
    expect(posKeyAction(k('p', { ctrlKey: true }), { stage: 'saved' })).toBe('print');
    expect(posKeyAction(k('p', { metaKey: true }), { stage: 'saved' })).toBe('print');
    expect(posKeyAction(k('p', { ctrlKey: true }), { stage: 'items' })).toBeNull();
    expect(posKeyAction(k('R', { ctrlKey: true, shiftKey: true }), { stage: 'saved' })).toBeNull();
    expect(posKeyAction(k('I', { ctrlKey: true, shiftKey: true }), {})).toBeNull();
  });

  it('Enter: next bill on saved, save on payment (not inside other fields); search keeps its own', () => {
    expect(posKeyAction(k('Enter'), { stage: 'saved' })).toBe('newSale');
    expect(posKeyAction(k('Enter'), { stage: 'payment' })).toBe('save');
    expect(posKeyAction(k('Enter'), { stage: 'payment', inEditable: true, inAmount: true })).toBe('save');
    expect(posKeyAction(k('Enter'), { stage: 'payment', inEditable: true })).toBeNull();
    expect(posKeyAction(k('Enter'), { stage: 'items', inSearch: true, inEditable: true })).toBeNull();
  });

  it('Esc goes back; arrows move in the list from the search box', () => {
    expect(posKeyAction(k('Escape'), { stage: 'payment', inEditable: true })).toBe('back');
    expect(posKeyAction(k('ArrowDown'), { stage: 'items', inSearch: true, inEditable: true })).toBe('down');
    expect(posKeyAction(k('ArrowUp'), { stage: 'items' })).toBe('up');
    expect(posKeyAction(k('ArrowDown'), { stage: 'items', inEditable: true })).toBeNull();
  });

  it('+ − Del act on the selected line only outside fields or in an empty search box', () => {
    const sel = { stage: 'items', lineSelected: true };
    expect(posKeyAction(k('+'), sel)).toBe('qtyUp');
    expect(posKeyAction(k('-'), sel)).toBe('qtyDown');
    expect(posKeyAction(k('Delete'), sel)).toBe('remove');
    expect(posKeyAction(k('+'), { ...sel, inEditable: true, inSearch: true, searchEmpty: true })).toBe('qtyUp');
    expect(posKeyAction(k('-'), { ...sel, inEditable: true, inSearch: true, searchEmpty: false })).toBeNull();
    expect(posKeyAction(k('Delete'), { ...sel, inEditable: true })).toBeNull();
    expect(posKeyAction(k('+'), { stage: 'items' })).toBeNull();
  });

  it('nothing while another dialog is open', () => {
    expect(posKeyAction(k('F10'), { modalOpen: true })).toBeNull();
  });
});
