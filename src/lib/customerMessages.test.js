import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';

vi.mock('./supabase', () => ({ supabase: {} }));
const { shareToWhatsApp } = await import('./gstEngine');
const { buildReminderMessage } = await import('./reminders');

/**
 * /embed/invoice opens only for the shop's own signed-in staff, so a customer
 * who tapped it saw "Invoice not found". The two texts a customer gets carry
 * no link until token links are live. Every other word stays.
 */
const INV = {
  id: 'INV-S1', invoice_number: 'INV-0001', invoice_date: '2026-12-10', payment_status: 'UNPAID',
  items: [{ name: 'Item A', qty: 1, rate: 100, total: 118 }],
  taxable_amount: 100, cgst_amount: 9, sgst_amount: 9, igst_amount: 0, is_interstate: false, grand_total: 118, paid_amount: 0,
};
const SHOP = { name: 'Sample Traders', upi_id: 'sample@upi' };
const CLIENT = { name: 'Test Buyer', contact: '9000000000', gst_no: '' };
let opened;
beforeEach(() => {
  opened = '';
  vi.stubGlobal('window', { location: { origin: 'https://app.example' }, open: (u) => { opened = u; } });
});
afterEach(() => vi.unstubAllGlobals());

describe('texts sent to a customer carry no invoice link', () => {
  it('WhatsApp share', () => {
    shareToWhatsApp(INV, CLIENT, SHOP);
    const t = decodeURIComponent(opened.split('?text=')[1]);
    expect(t).not.toMatch(/https?:|embed|View invoice/);
    expect(t.replace(/\n{2,}/g, '\n').split('\n')).toEqual([
      '*Sample Traders*', '*GST Invoice: INV-0001*', 'Date: 10 Dec 2026', '*Bill To:* Test Buyer', 'GSTIN: URD', '*Items:*',
      '• Item A × 1 = ₹118.00', '*Subtotal:* ₹100.00', '*CGST:* ₹9.00', '*SGST:* ₹9.00', '*─────────────────*', '*TOTAL: ₹118.00*',
      '⚠️ *Amount Due: ₹118.00*', '💳 Pay via UPI: sample@upi', 'Thank you for your business! 🙏',
    ]);
  });
  it('payment reminder', () => {
    expect(buildReminderMessage(INV, CLIENT, SHOP)).toBe(
      'Sample Traders\nReminder: Invoice INV-0001 has ₹118.00 due.\nDear Test Buyer, kindly clear the pending amount.\nUPI: sample@upi');
  });
});
