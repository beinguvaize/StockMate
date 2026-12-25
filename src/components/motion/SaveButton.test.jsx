import { readFileSync } from 'node:fs';
import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** The Save button the purchase form and the sale screens share. */
globalThis.React = React;
let dom; let root; let save; let gone;
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; gone = false;
  vi.useFakeTimers();
  const { createRoot } = await import('react-dom/client');
  const { default: SaveButton, useSaveStatus } = await import('./SaveButton');
  const Form = () => {
    const state = useSaveStatus();
    React.useEffect(() => { save = state; });
    return <SaveButton status={state.status} idleLabel="Save bill" />;
  };
  root = createRoot(dom.container);
  await act(async () => root.render(<Form />));
});
afterEach(async () => { if (!gone) await act(async () => root.unmount()); vi.useRealTimers(); dom.cleanup(); });
const leave = async () => { gone = true; await act(async () => root.unmount()); };
const label = () => dom.container.textContent;
const icons = () => { let n = 0; const walk = (el) => { for (const c of el.childNodes || []) { if (/^svg$/i.test(c.nodeName)) n += 1; walk(c); } }; walk(dom.container); return n; };

it('Saving, then the "Saved" tick for a second and a half, then as before', async () => {
  expect([label(), icons()]).toEqual(['Save bill', 0]);
  await act(async () => save.start());
  expect(label()).toBe('Saving');
  await act(async () => save.ok());
  expect([label(), icons()]).toEqual(['Saved', 1]);
  await act(async () => vi.advanceTimersByTime(1499));
  expect(label()).toBe('Saved');
  await act(async () => vi.advanceTimersByTime(1));
  expect(label()).toBe('Save bill');
});

it('a refused save gives the button back; a new save ends the wait of the last', async () => {
  await act(async () => save.fail());
  expect(label()).toBe('Save bill');
  await act(async () => save.start());
  await act(async () => vi.advanceTimersByTime(5000));
  expect(label()).toBe('Saving');
});

it('the screen is left while the tick shows: no timer stays', async () => {
  await act(async () => save.ok());
  await leave();
  expect(vi.getTimerCount()).toBe(0);
});

it('the answer comes after the screen is left: no timer is started', async () => {
  await act(async () => save.start());
  await leave();
  const before = vi.getTimerCount();
  save.ok();
  expect(vi.getTimerCount()).toBe(before);
});

it.each(['InvoiceBuilder', 'pos/OutstandingPromptModal', 'pos/PaymentPane'])('%s (sale) keeps the button\'s own words', (file) => {
  const code = readFileSync(new URL(`../../pages/sales/components/${file}.jsx`, import.meta.url), 'utf8');
  expect(code).toMatch(/components\/motion\/SaveButton'/);
  expect(code).not.toContain('savedLabel');
});
