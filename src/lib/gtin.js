/**
 * Which barcodes are worth looking up. The server decides
 * (supabase/functions/catalog-lookup/gtin.ts); this only saves a pointless
 * call. The phone has the same rule (mobile_app/lib/core/utils/barcode.dart).
 * All of them run shared/fixtures/gtin_cases.json: change them together.
 */

const checkDigit = (body) => {
  let sum = 0;
  for (let i = 0; i < body.length; i += 1) sum += Number(body[body.length - 1 - i]) * (i % 2 === 0 ? 3 : 1);
  return String((10 - (sum % 10)) % 10);
};

// First three digits of a 13-digit code: numbers a shop gives itself (ours
// start 29, older ones 21) and scale labels, coupons, refund slips, magazines
// and books.
const REFUSED = [[20, 29], [40, 49], [50, 59], [200, 299], [977, 979], [980, 999]];

/** The code to look up (8 or 13 digits; 12 gets a leading 0), or null. */
export function lookupCode(raw) {
  const text = String(raw ?? '').replace(/\s/g, '');
  if (!/^(\d{8}|\d{12}|\d{13})$/.test(text)) return null;
  if (/^0+$/.test(text)) return null;   // the check digit of all zeros is right
  if (checkDigit(text.slice(0, -1)) !== text.slice(-1)) return null;
  if (text.length === 8) return /^[02]/.test(text) ? null : text;
  const code = text.length === 12 ? `0${text}` : text;
  const prefix = Number(code.slice(0, 3));
  return REFUSED.some(([from, to]) => prefix >= from && prefix <= to) ? null : code;
}
