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

/** A written date: "09-12-2026 930" would otherwise pass as 0 and a mobile. */
const DATE = /\d{1,2}[-./]\d{1,2}[-./](19|20)\d\d/;

/**
 * The one mobile number written in a free-text field ("Mob: 9000000001",
 * "9000000001 Ravi"), or ''. It feeds WhatsApp links, so it is never a guess
 * between digits: a second run of digits, or any digit beside the number (a
 * door number, "(2)", a date), and there is no number.
 */
export const phoneIn = (value) => {
  const runs = (String(value ?? '').match(/[\d\s()+.-]+/g) || []).filter((r) => /\d/.test(r));
  if (runs.length !== 1 || ID_GROUPS.test(runs[0]) || DATE.test(runs[0])) return '';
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
