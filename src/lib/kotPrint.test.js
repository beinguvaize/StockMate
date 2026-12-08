import { describe, it, expect, afterEach, vi } from 'vitest';
import { printKOT, kotNotice } from './kotPrint';

const ticket = { ticket_no: 7, items: [{ name: 'Dosa', quantity: 2, station: 'Kitchen' }] };

afterEach(() => { delete globalThis.window; });

describe('printKOT', () => {
  it('returns false when the print window is refused', () => {
    globalThis.window = { open: vi.fn(() => null) };
    expect(printKOT(ticket)).toBe(false);
  });

  it('writes the ticket into the window it opened', () => {
    const doc = { write: vi.fn(), close: vi.fn() };
    globalThis.window = { open: vi.fn(() => ({ document: doc })) };
    expect(printKOT(ticket)).toBe(true);
    expect(globalThis.window.open).toHaveBeenCalledWith('', '_blank', expect.any(String));
    expect(doc.write.mock.calls[0][0]).toContain('KOT #7');
    expect(doc.close).toHaveBeenCalled();
  });
});

describe('kotNotice', () => {
  it('says sent to kitchen only when it printed', () => {
    expect(kotNotice(7, true)).toEqual({ text: 'KOT #7 sent to kitchen', type: 'success' });
  });

  it('gives the real reason when it did not print', () => {
    const n = kotNotice(7, false);
    expect(n.type).toBe('error');
    expect(n.text).toContain('KOT #7 saved');
    expect(n.text).toContain('did not print');
    expect(n.text).toContain('blocked');
    expect(n.text).not.toContain('sent to kitchen');
  });
});
