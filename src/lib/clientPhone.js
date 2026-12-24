/**
 * One phone number: digits and the marks people put between them, 10 to 13
 * digits in all. An address or two numbers together are not one.
 */
export const isOnePhone = (value) => {
  const s = String(value ?? '').trim();
  const digits = s.replace(/\D/g, '').length;
  return /^\+?[\d\s().-]+$/.test(s) && digits >= 10 && digits <= 13;
};

/**
 * The one phone number written in a free-text field ("Mob: 9000000001",
 * "9000000001 Ravi"), or ''. Nothing is taken when there is a second run of
 * digits: which one is the number would be a guess.
 */
export const phoneIn = (value) => {
  const runs = (String(value ?? '').match(/[\d\s()+.-]+/g) || []).filter((r) => /\d/.test(r));
  if (runs.length !== 1) return '';
  let run = runs[0].replace(/^[^\d+(]+|\D+$/g, '');
  // "(9000000001)" loses its closing bracket above: drop the one left open.
  if (run.startsWith('(') && !run.includes(')')) run = run.slice(1);
  return isOnePhone(run) ? run : '';
};

/**
 * A client's phone number. `phone` holds it; `contact` is the contact
 * person's name, and is used only for the number plainly in it (old rows).
 */
export const clientPhone = (client) => client?.phone || phoneIn(client?.contact);
