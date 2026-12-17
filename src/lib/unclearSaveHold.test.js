import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';

// After a save that may have gone through, the screen must not offer a blind
// second save that could make a second row. Pinned in the source (no DOM
// test setup in this repo).
const src = (p) => readFileSync(new URL(`../${p}`, import.meta.url), 'utf8');

describe('a save that may have gone through holds Save', () => {
  it('CreateDocument: closing the toast does not re-enable Save', () => {
    const s = src('pages/documents/CreateDocument.jsx');
    expect(s).toMatch(/disabled=\{saving \|\| unsure\}/);
    expect(s).toMatch(/if \(f\.maySaved && !sameId\) setUnsure\(true\)/);
    // Invoice only resends the same id: Save stays offered there.
    expect(s).toMatch(/return fail\(res\.error, \{ sameId: true \}\)/);
    // The toast's close clears only the toast.
    expect(s).toMatch(/onClose=\{\(\) => setFailure\(null\)\}/);
    expect(s).not.toMatch(/setUnsure\(false\)/);
  });

  it('Users: Create login held on an unclear answer; one id per opened form', () => {
    const s = src('pages/Users.jsx');
    expect(s).toMatch(/disabled=\{isSaving \|\| unconfirmed\}/);
    expect(s).toMatch(/classifyWrite\(formError\)\.maySaved/);
    expect(s).toMatch(/addUser\(\{ \.\.\.formData, id: addId \}/);
    const h = src('hooks/usePeople.js');
    expect(h).toMatch(/id: userData\.id \|\| generateUUID\(\)/);
    expect(h).not.toMatch(/saving again is safe/);
  });

  it('Expense: Check again keeps the typed form when the expense is not there', () => {
    const s = src('components/expenses/ExpenseForm.jsx');
    expect(s).toMatch(/\.from\('expenses'\)\.select\('id'\)\.eq\('id', newId\.current\)/);
    expect(s).toMatch(/It did not save\. Your entry is still here/);
    expect(s).toMatch(/addExpense\(newId\.current \? \{ \.\.\.expenseData, id: newId\.current \}/);
    expect(src('hooks/useFinance.js')).toMatch(/const id = expense\.id \|\| crypto\.randomUUID\(\)/);
  });

  it('supabase-js goes through gatewayBody; the rest* helpers do not need it', () => {
    const s = src('lib/supabase.js');
    expect(s).toMatch(/global: \{ fetch: clientFetch \}/);
    expect(s).toMatch(/gatewayBody\(res, input\)/);
  });
});
