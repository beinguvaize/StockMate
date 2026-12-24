/**
 * One phone number: digits and the marks people put between them, 10 to 13
 * digits in all. An address or two numbers together are not one.
 */
export const isOnePhone = (value) => {
  const s = String(value ?? '').trim();
  const digits = s.replace(/\D/g, '').length;
  return /^\+?[\d\s().-]+$/.test(s) && digits >= 10 && digits <= 13;
};

/** A mobile: 10 digits from 6 to 9, bare or behind 0 or 91 (+91). */
const MOBILE = /^(?:\+91|91|0)?[6-9]\d{9}$/;
/** Three groups of four is how a 12-digit ID is written, not a phone. */
const ID_GROUPS = /^\D*\d{4}[\s.-]+\d{4}[\s.-]+\d{4}\D*$/;

/**
 * A written date at the front: "09-12-2026 930" would otherwise pass as 0 and a
 * mobile. Day, month and year in that place only, so "+91-98-2012-3456" is not one.
 */
const DATE = /^\D*(?:0?[1-9]|[12]\d|3[01])\s*[-./ ]\s*(?:0?[1-9]|1[0-2])\s*[-./ ]\s*(?:(?:19|20)\d\d|\d\d(?!\d))/;
/** The same with no marks in the date, and a time after it: "06122026 930", "08122026 9.30". */
const PACKED_DATE = /^\D*(?:0?[1-9]|[12]\d|3[01])(?:0[1-9]|1[0-2])20\d\d[\s.-]+(?:\d{3,4}|\d{1,2}\.\d\d)\D*$/;
/**
 * A short year and a round amount: "081226 45000". Only round ones, because
 * 0 and two groups of five is also how a mobile is typed.
 */
const PACKED_AMOUNT = /^\D*(?:0[1-9]|[12]\d|3[01])(?:0[1-9]|1[0-2])2\d[\s.-]+\d{3}00\D*$/;
/** Day and month run together or apart, then the year by itself: "0 912 2026 930". */
const SPLIT_DATE = /^\D*(?:0[\s.-]?[1-9]|[12]\d|3[01])[\s.-]?(?:0[1-9]|1[0-2])[\s.-]+20\d\d[\s.-]+\d/;
/**
 * A landline typed 4-4-3 ("0612 2012 345") has the shape of a date and a time.
 * It is taken for the number when the middle group is no year from 2020 on.
 */
const LANDLINE_443 = /^\D*0\d{3}[\s.-]+20[01]\d[\s.-]+\d{3}\D*$/;
export const startsWithDate = (text) => !LANDLINE_443.test(text)
  && [DATE, PACKED_DATE, PACKED_AMOUNT, SPLIT_DATE].some((r) => r.test(text));

/**
 * The one mobile number written in a free-text field ("Mob: 9000000001",
 * "9000000001 Ravi"), or ''. It feeds WhatsApp links, so it is never a guess
 * between digits: a second run of digits, or any digit beside the number (a
 * door number, "(2)", a date), and there is no number.
 */
export const phoneIn = (value) => {
  const runs = (String(value ?? '').match(/[\d\s()+.-]+/g) || []).filter((r) => /\d/.test(r));
  if (runs.length !== 1 || ID_GROUPS.test(runs[0]) || startsWithDate(runs[0])) return '';
  if (!MOBILE.test(runs[0].replace(/[\s().-]/g, ''))) return '';
  let run = runs[0].replace(/^[^\d+(]+|\D+$/g, '');
  // "(9000000001)" loses its closing bracket above: drop the one left open.
  if (run.startsWith('(') && !run.includes(')')) run = run.slice(1);
  return run;
};

/**
 * A client's phone number. `phone` holds it; `contact` is the contact
 * person's name, and is used only for the number plainly in it (old rows).
 */
export const clientPhone = (client) => client?.phone || phoneIn(client?.contact);
