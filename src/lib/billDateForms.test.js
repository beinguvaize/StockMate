import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
import { join } from 'path';

/**
 * Every form that feeds a money date bounds its date box (min/max) and checks
 * the date BEFORE it saves or queues (lib/billDate, same rule as the server's
 * 20270223). Read from the source: these forms need the app shell to render.
 * The offline-sales code (local-first rule, sale queue, sync engine) is not
 * touched: the check lives in the form layer only.
 */
const read = (p) => readFileSync(join(process.cwd(), p), 'utf8');
const FORMS = {
  'src/pages/documents/CreateDocument.jsx': /const badDate = cfg\.save === 'estimate' && !date \? null : dateProblem\(date\);\n\s+if \(badDate\) return fail\(badDate\);/,
  'src/pages/sales/components/SalesReturnForm.jsx': /dateProblem\(date, \{ what: 'return' \}\)/,
  'src/components/clients/CollectPaymentDialog.jsx': /dateProblem\(date, \{ what: 'payment' \}\)/,
  'src/components/clients/EditPaymentDialog.jsx': /dateProblem\(form\.date, \{ what: 'payment' \}\)/,
  'src/pages/ClientSettlement.jsx': /dateProblem\(paymentData\.date, \{ what: 'payment' \}\)/,
  'src/components/expenses/ExpenseForm.jsx': /dateProblem\(form\.date, \{ what: 'expense' \}\)/,
  'src/pages/purchases/components/PurchaseForm.jsx': /dateProblem\(formData\.date\)/,
  'src/pages/purchases/components/MultiPurchaseForm.jsx': /dateProblem\(header\.date\)/,
  'src/pages/purchases/components/BillEditForm.jsx': /dateProblem\(date\)/,
  'src/pages/purchases/components/PurchaseReturnForm.jsx': /dateProblem\(formData\.date, \{ what: 'return' \}\)/,
  'src/pages/purchases/index.jsx': /dateProblem\(payDate, \{ what: 'payment' \}\)/,
};

describe('money date forms check the date before saving', () => {
  for (const [file, check] of Object.entries(FORMS)) {
    it(file, () => {
      const src = read(file);
      expect(src).toMatch(check);
    });
  }
  it('the date boxes carry min/max', () => {
    for (const file of Object.keys(FORMS).filter((f) => !f.endsWith('purchases/index.jsx'))) {
      expect(read(file)).toMatch(/type="date"[^>]*\{\.\.\.dateBounds\(\)\}|\{\.\.\.dateBounds\(\)\}[^>]*type="date"|type="date"\s+className=\{field\}[^>]*\{\.\.\.dateBounds\(\)\}/);
    }
    expect(read('src/pages/purchases/components/PayBillsDialog.jsx')).toMatch(/\{\.\.\.dateBounds\(\)\}/);
  });
  it('the frozen offline-sales code is not where the check lives', () => {
    for (const f of ['src/hooks/useSales.js', 'src/lib/offline/syncEngine.js']) {
      expect(read(f)).not.toMatch(/billDate/);
    }
  });
});
