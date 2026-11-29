import { describe, it, expect } from 'vitest';
import fx from '../../shared/fixtures/text_case.json';
import { applyTextStyle, normalizeTextStyle, caseFields } from './textCase';

// Every case lives in shared/fixtures/text_case.json. The phone's suite
// (mobile_app/test/text_case_contract_test.dart) runs the same file against
// the Dart port. Add a case to the JSON, not to this file.

const section = (name) => {
  const s = fx[name];
  if (!Array.isArray(s) || !s.length) throw new Error(`fixture section "${name}" is missing or empty`);
  return s;
};
const show = (v) => JSON.stringify(v);

describe('shared fixture file', () => {
  it('has every section, and at least 40 Proper Case cases', () => {
    for (const n of ['proper', 'upper', 'asTyped', 'nonLatin', 'styles']) expect(section(n).length).toBeGreaterThan(0);
    expect(section('proper').length).toBeGreaterThanOrEqual(40);
  });
});

describe('Proper Case', () => {
  it.each(section('proper').map((c) => [show(c.input), c]))('%s', (_, c) => {
    expect(applyTextStyle(c.input, 'proper')).toBe(c.expect);
  });
  it('is the default style', () => {
    expect(applyTextStyle('PARLE G BISCUIT')).toBe('Parle G Biscuit');
    expect(applyTextStyle('ravi kumar', undefined)).toBe('Ravi Kumar');
    expect(applyTextStyle('ravi kumar', 'nonsense')).toBe('Ravi Kumar');
  });
});

describe('UPPER CASE', () => {
  it.each(section('upper').map((c) => [show(c.input), c]))('%s', (_, c) => {
    expect(applyTextStyle(c.input, 'upper')).toBe(c.expect);
  });
});

describe('As typed', () => {
  it.each(section('asTyped').map((c) => [show(c.input), c]))('%s', (_, c) => {
    expect(applyTextStyle(c.input, 'as_typed')).toBe(c.expect);
  });
});

describe('non-Latin text is returned unchanged in every style', () => {
  it.each(section('nonLatin').map((c) => [show(c.input), c]))('%s', (_, c) => {
    for (const s of ['proper', 'upper', 'as_typed']) expect(applyTextStyle(c.input, s)).toBe(c.input);
  });
});

describe('idempotent: applying twice changes nothing', () => {
  const all = [...section('proper'), ...section('upper'), ...section('asTyped'), ...section('nonLatin')].map((c) => c.input);
  it.each(['proper', 'upper', 'as_typed'])('%s', (s) => {
    for (const t of all) {
      const once = applyTextStyle(t, s);
      expect(applyTextStyle(once, s), show(t)).toBe(once);
    }
  });
});

describe('normalizeTextStyle', () => {
  it.each(section('styles').map((c) => [show(c.input), c]))('%s', (_, c) => {
    expect(normalizeTextStyle(c.input)).toBe(c.expect);
  });
});

describe('caseFields', () => {
  it('cases only the listed string keys and leaves the rest alone', () => {
    const row = { name: 'RAVI KUMAR', email: 'RAVI@SHOP.IN', gstin: '29abcde1234f1z5', phone: '98450 12345', balance: 10 };
    expect(caseFields(row, ['name', 'email_missing'], 'proper'))
      .toEqual({ ...row, name: 'Ravi Kumar' });
  });
  it('keeps a partial update partial (absent keys are not added)', () => {
    expect(caseFields({ stock: 5 }, ['name'], 'proper')).toEqual({ stock: 5 });
  });
  it('returns the same object when nothing changes', () => {
    const row = { name: 'Ravi Kumar' };
    expect(caseFields(row, ['name'], 'proper')).toBe(row);
  });
  it('leaves non-strings (null, numbers) alone', () => {
    expect(caseFields({ name: null, city: 5 }, ['name', 'city'], 'proper')).toEqual({ name: null, city: 5 });
  });
});

describe('non-strings pass through', () => {
  it.each([null, undefined, 5, true])('%s', (v) => {
    expect(applyTextStyle(v, 'proper')).toBe(v);
  });
});
