import { clsx } from 'clsx';
import { twMerge } from 'tailwind-merge';

// shadcn/ui convention — merge conditional class names, with tailwind-merge
// resolving conflicts (cn('px-4','px-2') -> 'px-2') so overrides always win.
export const cn = (...inputs) => twMerge(clsx(inputs));

const BASE36 = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ';

/**
 * `n` characters drawn uniformly from `alphabet` using the platform CSPRNG.
 *
 * Rejection sampling: a byte is only used when it falls below the largest
 * multiple of the alphabet size, so no character is more likely than another.
 * Math.random is a last resort for a runtime with no Web Crypto (none of the
 * ones this app ships on), and it says so in the console.
 */
export function randomChars(n, alphabet = BASE36) {
  const size = alphabet.length;
  const limit = 256 - (256 % size);
  const c = typeof globalThis !== 'undefined' ? globalThis.crypto : undefined;
  let out = '';
  if (c && typeof c.getRandomValues === 'function') {
    while (out.length < n) {
      // getRandomValues refuses more than 65,536 bytes per call.
      const bytes = c.getRandomValues(new Uint8Array(Math.min(65536, (n - out.length) * 2)));
      for (let i = 0; i < bytes.length && out.length < n; i += 1) {
        if (bytes[i] < limit) out += alphabet[bytes[i] % size];
      }
    }
    return out;
  }
  console.warn('[utils] crypto.getRandomValues unavailable; ids fall back to Math.random');
  for (let i = 0; i < n; i += 1) out += alphabet[Math.floor(Math.random() * size)];
  return out;
}

/**
 * A reference id that is a primary key on the server, e.g.
 *   "SAL-3KD9QX7MTB2H-K7F2MX"
 *
 * Shape: <PREFIX>-<12 random>-<SHORT>, SHORT = 4 time chars + 2 random.
 *
 * The id used to be <PREFIX>-<SHORT> alone: 1,296 values per 28-minute clock
 * cycle, so two different sales could share an id, and process_sale reads an
 * id it already holds as a replay and drops the second sale without a word.
 * The middle 12 characters (from crypto.getRandomValues, ~62 bits) are what
 * make the id unique now; together with the 2 random characters of SHORT
 * that is ~72 bits per id.
 *
 * SHORT stays LAST and keeps its old 6-character shape on purpose: every
 * receipt, statement and list prints `id.split('-').pop()` as the bill
 * number, so what the cashier sees is unchanged in format, and an old id
 * ("SAL-K7F2MX") still prints exactly what it always printed.
 */
export const generateRef = (prefix = 'REF') => {
  const time = Date.now().toString(36).slice(-4).toUpperCase().padStart(4, '0');
  return `${prefix}-${randomChars(12)}-${time}${randomChars(2)}`;
};

/**
 * The short number printed for a reference id: its last dash-separated part.
 * Works for both shapes -- "SAL-K7F2MX" and "SAL-3KD9QX7MTB2H-K7F2MX" both
 * print "K7F2MX". NOT unique: see generateRef.
 */
export const refTail = (id) => (id ? String(id).split('-').pop().toUpperCase() : '');

export const generateUUID = () => {
  if (typeof crypto !== 'undefined' && crypto.randomUUID) {
    return crypto.randomUUID();
  }
  return 'xxxxxxxx-xxxx-4xxx-yxxx-xxxxxxxxxxxx'.replace(/[xy]/g, function(c) {
    var r = Math.random() * 16 | 0, v = c === 'x' ? r : (r & 0x3 | 0x8);
    return v.toString(16);
  });
};

/**
 * A money figure that prints as 0.00 is zero: never "-0.00". Float maths
 * leaves -0 or a tiny negative (e.g. -0.0000001) on a fully discounted bill,
 * and toLocaleString / toFixed print those with a minus sign. Anything that
 * rounds to 0.00 at two decimals becomes a plain 0; every other value is
 * returned untouched. Text only: never use the result as a saved figure.
 */
export const noNegZero = (n) => (Math.abs(n) < 0.005 ? 0 : n);

/**
 * A money figure for the screen. Digit grouping follows the SHOP's locale
 * (setAppTZ, from its country; en-IN by default), not the browser's: an Indian
 * shop on an en-US browser showed ₹1,234,567.00 at the till while its client
 * pages showed ₹12,34,567.00. A UAE shop gets en-AE (1,234,567.00).
 */
export const formatCurrency = (amount, currencySymbol = '₹') => {
  return `${currencySymbol}${noNegZero(parseFloat(amount || 0)).toLocaleString(_appLocale, {
    minimumFractionDigits: 2,
    maximumFractionDigits: 2
  })}`;
};

// Tenant-configurable timezone/locale. TenantContext calls setAppTZ() after
// loading business_profile. Defaults to IST for India-first launch; any tenant
// in another country gets their own TZ applied automatically.
const DEFAULT_TZ = 'Asia/Kolkata';
const DEFAULT_LOCALE = 'en-IN';
let _appTimezone = DEFAULT_TZ;
let _appLocale = DEFAULT_LOCALE;

// ISO country code -> { tz, locale } mapping for common markets. Extend as
// tenants onboard new countries. Fallback: browser-resolved options.
// Keys support both ISO-2 codes and common display names. Normalised via
// resolveCountryTZ() which uppercases and strips spaces/punctuation.
const COUNTRY_TZ = {
  IN: { tz: 'Asia/Kolkata', locale: 'en-IN' },
  INDIA: { tz: 'Asia/Kolkata', locale: 'en-IN' },
  US: { tz: 'America/New_York', locale: 'en-US' },
  USA: { tz: 'America/New_York', locale: 'en-US' },
  UNITEDSTATES: { tz: 'America/New_York', locale: 'en-US' },
  GB: { tz: 'Europe/London', locale: 'en-GB' },
  UK: { tz: 'Europe/London', locale: 'en-GB' },
  UNITEDKINGDOM: { tz: 'Europe/London', locale: 'en-GB' },
  CA: { tz: 'America/Toronto', locale: 'en-CA' },
  CANADA: { tz: 'America/Toronto', locale: 'en-CA' },
  AU: { tz: 'Australia/Sydney', locale: 'en-AU' },
  AUSTRALIA: { tz: 'Australia/Sydney', locale: 'en-AU' },
  AE: { tz: 'Asia/Dubai', locale: 'en-AE' },
  UAE: { tz: 'Asia/Dubai', locale: 'en-AE' },
  UNITEDARABEMIRATES: { tz: 'Asia/Dubai', locale: 'en-AE' },
  SG: { tz: 'Asia/Singapore', locale: 'en-SG' },
  SINGAPORE: { tz: 'Asia/Singapore', locale: 'en-SG' },
  NZ: { tz: 'Pacific/Auckland', locale: 'en-NZ' },
  NEWZEALAND: { tz: 'Pacific/Auckland', locale: 'en-NZ' },
  ZA: { tz: 'Africa/Johannesburg', locale: 'en-ZA' },
  SOUTHAFRICA: { tz: 'Africa/Johannesburg', locale: 'en-ZA' },
  PH: { tz: 'Asia/Manila', locale: 'en-PH' },
  PHILIPPINES: { tz: 'Asia/Manila', locale: 'en-PH' },
  MY: { tz: 'Asia/Kuala_Lumpur', locale: 'en-MY' },
  MALAYSIA: { tz: 'Asia/Kuala_Lumpur', locale: 'en-MY' },
  BD: { tz: 'Asia/Dhaka', locale: 'en-BD' },
  BANGLADESH: { tz: 'Asia/Dhaka', locale: 'en-BD' },
  LK: { tz: 'Asia/Colombo', locale: 'en-LK' },
  SRILANKA: { tz: 'Asia/Colombo', locale: 'en-LK' },
  PK: { tz: 'Asia/Karachi', locale: 'en-PK' },
  PAKISTAN: { tz: 'Asia/Karachi', locale: 'en-PK' },
};

export const resolveCountryTZ = (country) => {
  if (!country) return null;
  const key = String(country).toUpperCase().replace(/[^A-Z]/g, '');
  return COUNTRY_TZ[key] || null;
};

// Each call describes ONE shop completely: what it does not say falls back to
// the India default, never to the shop opened before it (a shop with no
// country opened after a UAE shop used to keep en-AE / Asia/Dubai).
export const setAppTZ = ({ timezone, locale, country } = {}) => {
  const fromCountry = resolveCountryTZ(country);
  _appTimezone = timezone || fromCountry?.tz || DEFAULT_TZ;
  _appLocale = locale || fromCountry?.locale || DEFAULT_LOCALE;
};

export const getAppTimezone = () => _appTimezone;
export const getAppLocale = () => _appLocale;

// Back-compat exports. Prefer getAppTimezone()/getAppLocale() for live values.
export const APP_TIMEZONE = _appTimezone;
export const APP_LOCALE = _appLocale;

export const formatDate = (dateString) => {
  if (!dateString) return 'N/A';
  // Plain YYYY-MM-DD: treat as wall-clock IST date (no TZ shift).
  const ymd = typeof dateString === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(dateString);
  if (ymd) {
    const [y, m, day] = dateString.split('-').map(Number);
    // Build UTC timestamp at IST midnight so rendering in IST gives same Y-M-D.
    const d = new Date(Date.UTC(y, m - 1, day));
    return d.toLocaleDateString(_appLocale, {
      year: 'numeric', month: 'short', day: 'numeric',
      timeZone: _appTimezone
    });
  }
  const d = new Date(dateString);
  if (isNaN(d.getTime())) return 'N/A';
  return d.toLocaleDateString(_appLocale, {
    year: 'numeric', month: 'short', day: 'numeric',
    timeZone: _appTimezone
  });
};

/**
 * Just the clock time, in the app's timezone.
 *
 * A bill carries invoice_date, which is date-only — the time it was rung up
 * lives in created_at. Documents that show only the date cannot distinguish two
 * bills to the same customer on the same day, which is exactly when a customer
 * queries one.
 *
 * Returns '' rather than 'N/A' for a missing or date-only value: a receipt
 * should print nothing there, not an apology.
 */
export const formatTime = (value) => {
  if (!value) return '';
  // A plain YYYY-MM-DD carries no time. Nothing to show, and parsing it would
  // invent midnight.
  if (typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value)) return '';
  const d = new Date(value);
  if (isNaN(d.getTime())) return '';
  // Built from parts, not toLocaleTimeString: the case of "am/pm" is locale
  // DATA, and it changed (Node 26 / ICU 79 / CLDR 49 prints en-IN as "2:57 PM";
  // older data printed "2:57 pm"), so the same bill printed differently by
  // browser and version. The house style is lower case.
  const parts = new Intl.DateTimeFormat(_appLocale, {
    hour: 'numeric', minute: '2-digit', hour12: true,
    timeZone: _appTimezone,
  }).formatToParts(d);
  const part = (type) => parts.find((x) => x.type === type)?.value;
  const hour = part('hour');
  const minute = part('minute');
  const period = part('dayPeriod');
  if (hour && minute && period) return `${hour}:${minute} ${period.toLowerCase()}`;
  return parts.map((x) => x.value).join('');
};

/**
 * Short date and time for lists, the redesign's house style: "22 Nov, 4:10 pm".
 * A date-only value (YYYY-MM-DD) prints just "22 Nov" rather than inventing
 * a midnight time. Display only; returns '' for nothing or garbage.
 */
export const formatShortDateTime = (value) => {
  if (!value) return '';
  const ymd = typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value);
  const d = ymd
    ? (() => { const [y, m, day] = value.split('-').map(Number); return new Date(Date.UTC(y, m - 1, day)); })()
    : new Date(value);
  if (isNaN(d.getTime())) return '';
  const date = d.toLocaleDateString(_appLocale, { day: 'numeric', month: 'short', timeZone: ymd ? 'UTC' : _appTimezone });
  const time = ymd ? '' : formatTime(d);
  return time ? `${date}, ${time}` : date;
};

export const formatDateTime = (dateString) => {
  if (!dateString) return 'N/A';
  const d = new Date(dateString);
  if (isNaN(d.getTime())) return 'N/A';
  return d.toLocaleString(_appLocale, {
    dateStyle: 'medium',
    timeStyle: 'short',
    timeZone: _appTimezone
  });
};

/**
 * Parse a YYYY-MM-DD date string as a LOCAL midnight Date (no UTC shift).
 * Safe to use for comparisons, aging calculations, sorting.
 * Falls back to full ISO parse for timestamp strings.
 */
export const parseLocalDate = (dateStr) => {
  if (!dateStr) return new Date(NaN);
  const ymd = typeof dateStr === 'string' && /^\d{4}-\d{2}-\d{2}/.test(dateStr);
  if (ymd) {
    const [y, m, d] = dateStr.split('T')[0].split('-').map(Number);
    return new Date(y, m - 1, d); // local midnight, no UTC shift
  }
  return new Date(dateStr);
};

// YYYY-MM-DD string for today in IST (use for default form dates).
export const todayISOInAppTZ = () => {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: _appTimezone,
    year: 'numeric', month: '2-digit', day: '2-digit'
  }).formatToParts(new Date());
  const y = parts.find(p => p.type === 'year').value;
  const m = parts.find(p => p.type === 'month').value;
  const d = parts.find(p => p.type === 'day').value;
  return `${y}-${m}-${d}`;
};
