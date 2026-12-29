/**
 * Words in a CSV are always text: a spreadsheet must not read a name or a
 * number on a bill as a formula. Never for an amount.
 */

/** A text value that starts with = + - @, a tab or a line break gets an apostrophe. Anything else is as it was. */
export const asText = (v) => (typeof v === 'string' ? v.replace(/^[=+\-@\t\r]/, "'$&") : v);

/**
 * For the generic exporters, which are not told which column holds money: a
 * figure below zero that arrives as a string ("-50.00") stays a number.
 */
export const asTextUnlessBelowZero = (v) => (typeof v === 'string' && /^-\d+(\.\d+)?$/.test(v) ? v : asText(v));

/** Quoted only when it has to be, quotes doubled. */
export const csvCell = (v) => {
  const s = v === null || v === undefined ? '' : String(v);
  return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
};

/** Words are always text in the file, also when they start with a sign. */
export const csvText = (v) => csvCell(asText(String(v ?? '')));

/** Always quoted, quotes doubled. */
export const quotedCell = (v) => `"${String(v ?? '').replace(/"/g, '""')}"`;
