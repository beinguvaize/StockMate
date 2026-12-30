// Which barcodes are worth looking up. The same rule runs on the web
// (src/lib/gtin.js) and the phone (mobile_app/lib/core/utils/barcode.dart);
// all three must pass every case in shared/fixtures/gtin_cases.json. This one
// decides, the other two only save a pointless call.

/** The last digit of a GTIN, from the digits before it. */
export function checkDigit(body: string): string {
  let sum = 0;
  for (let i = 0; i < body.length; i++) sum += Number(body[body.length - 1 - i]) * (i % 2 === 0 ? 3 : 1);
  return String((10 - (sum % 10)) % 10);
}

// First three digits of a 13-digit code that never name a product everywhere:
// numbers a shop gives itself (ours start 29, older ones 21) and weighing-scale
// labels, coupons, refund slips, and magazines and books.
const REFUSED: [number, number][] = [[20, 29], [40, 49], [50, 59], [200, 299], [977, 979], [980, 999]];

/** The code to look up (8 or 13 digits; 12 gets a leading 0), or null. */
export function lookupCode(raw: unknown): string | null {
  const text = typeof raw === "string" ? raw.replace(/\s/g, "") : "";
  if (!/^(\d{8}|\d{12}|\d{13})$/.test(text)) return null;
  if (/^0+$/.test(text)) return null; // the check digit of all zeros is right
  if (checkDigit(text.slice(0, -1)) !== text.slice(-1)) return null;
  if (text.length === 8) return /^[02]/.test(text) ? null : text;
  const code = text.length === 12 ? `0${text}` : text;
  const prefix = Number(code.slice(0, 3));
  return REFUSED.some(([from, to]) => prefix >= from && prefix <= to) ? null : code;
}
