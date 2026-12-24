import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import BalanceFigure, { BalanceStrip, balanceLabel } from './BalanceFigure';

globalThis.React = React;
const r = (el) => renderToStaticMarkup(el);

describe('BalanceFigure', () => {
  it('owes: red text, positive figure, word, accessible label', () => {
    const h = r(<BalanceFigure amount={18450} />);
    expect(h).toContain('text-bad-text');
    expect(h).toContain('₹18,450');
    expect(h).toContain('Owes you');
    expect(h).toContain('aria-label="Owes you 18,450 rupees"');
  });
  it('advance: green, no minus sign', () => {
    const h = r(<BalanceFigure amount={-2000} />);
    expect(h).toContain('text-good-text');
    expect(h).toContain('₹2,000');
    expect(h).not.toContain('−');
    expect(h).toContain('Advance');
  });
  it('settled: grey pill in lists, quiet figure elsewhere', () => {
    expect(r(<BalanceFigure amount={0.3} settledAs="pill" />)).toContain('>Settled<');
    expect(r(<BalanceFigure amount={0} size="header" />)).toContain('Settled');
  });
  it('label for other currencies', () => {
    expect(balanceLabel(500, 'AED')).toBe('Owes you 500 AED');
  });
});

describe('BalanceStrip', () => {
  it('owes: now and after = balance + bill', () => {
    const h = r(<BalanceStrip balance={18450} billTotal={3240} />);
    expect(h).toContain('₹18,450');
    expect(h).toContain('₹21,690');
    expect(h).toContain('After this bill');
  });
  it('advance client: green advance, after says what they would owe', () => {
    const h = r(<BalanceStrip balance={-2000} billTotal={3240} />);
    expect(h).toContain('Advance');
    expect(h).toContain('₹1,240');
    expect(h).toContain('would owe you');
  });
  it('advance larger than the bill: still holds', () => {
    const h = r(<BalanceStrip balance={-5000} billTotal={3240} />);
    expect(h).toContain('₹1,760');
    expect(h).toContain('still advance');
  });
  it('empty cart: after equals now', () => {
    expect(r(<BalanceStrip balance={100} billTotal={0} />).match(/₹100/g).length).toBe(2);
  });
});
