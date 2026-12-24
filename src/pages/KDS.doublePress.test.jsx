import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * The kitchen button changes under the finger as soon as it is pressed
 * (Start -> Ready -> Served), so the second press of a double press used to
 * move the ticket a second step. Made-up tickets.
 */
const db = { rows: [], writes: [], answer: null };
vi.mock('../lib/supabase', () => ({
  supabase: {
    from: () => ({
      select: () => ({ eq: () => ({ neq: () => ({ order: async () => ({ data: db.rows.filter((r) => r.status !== 'SERVED').map((r) => ({ ...r })) }) }) }) }),
      update: (patch) => ({ eq: (_c, id) => ({ eq: () => new Promise((resolve) => {
        db.writes.push([id, patch.status]);
        db.answer = async () => { db.rows.find((r) => r.id === id).status = patch.status; resolve({}); };
      }) }) }),
    }),
  },
}));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));

globalThis.React = React;
const { default: KDS } = await import('./KDS.jsx');

let dom; let root; let act;
beforeEach(async () => {
  db.writes = []; db.answer = null;
  db.rows = [
    { id: 'k1', ticket_no: 1, status: 'NEW', items: [], created_at: '2026-12-10T10:00:00Z' },
    { id: 'k2', ticket_no: 2, status: 'NEW', items: [], created_at: '2026-12-10T10:01:00Z' },
  ];
  vi.useFakeTimers({ toFake: ['Date'], now: new Date('2026-12-10T10:05:00Z') });
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(<KDS />); });
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.useRealTimers(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const button = (no) => {
  const card = walk(dom.document.body, (n) => n.nodeName === 'ARTICLE' && String(n.getAttribute('aria-label')).startsWith(`Ticket #${no}`))[0];
  return walk(card, (n) => n.nodeName === 'BUTTON')[0];
};
// Where the finger is: the same place unless said otherwise.
const press = (no, x = 100, y = 300) => act(async () => { props(button(no)).onClick({ clientX: x, clientY: y }); });
const answer = () => act(async () => { await db.answer(); });
const wait = (ms) => vi.setSystemTime(Date.now() + ms);

describe('a double press on the kitchen screen', () => {
  it('moves the ticket one step, while the first write is still going', async () => {
    await press(1);
    wait(2000);
    await press(1);
    expect(db.writes).toEqual([['k1', 'PREPARING']]);
    expect(button(1).textContent).toBe('Ready');
  });

  it('moves one step even when the first write answers at once', async () => {
    await press(1);
    await answer();
    wait(200);
    await press(1);
    expect(db.writes).toEqual([['k1', 'PREPARING']]);
  });

  it('does not land on the next ticket that moved under the finger', async () => {
    await press(1);
    await answer();
    wait(200);
    await press(2);
    expect(db.writes).toEqual([['k1', 'PREPARING']]);
  });

  it('a later press is the next step', async () => {
    await press(1);
    await answer();
    wait(1000);
    await press(1);
    expect(db.writes).toEqual([['k1', 'PREPARING'], ['k1', 'READY']]);
  });

  it('two tickets in different places, 300 ms apart, both move', async () => {
    await press(1, 100, 300);
    wait(300);
    await press(2, 420, 300);
    expect(db.writes).toEqual([['k1', 'PREPARING'], ['k2', 'PREPARING']]);
  });

  it('another ticket a few pixels from the last press is the one that slid there', async () => {
    await press(1, 100, 300);
    wait(300);
    await press(2, 120, 325);
    expect(db.writes).toEqual([['k1', 'PREPARING']]);
  });

  it('the same ticket soon after is one press, wherever it now is', async () => {
    await press(1, 100, 300);
    await answer();
    wait(300);
    await press(1, 420, 300);
    expect(db.writes).toEqual([['k1', 'PREPARING']]);
  });

  it('keyboard presses (no pointer position) on two tickets both count', async () => {
    await press(1, 0, 0);
    wait(300);
    await press(2, 0, 0);
    expect(db.writes).toEqual([['k1', 'PREPARING'], ['k2', 'PREPARING']]);
  });
});
