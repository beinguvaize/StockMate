/**
 * What a purchase bill is called on screen and paper. One bill can hold purchases that
 * were entered with their own bill numbers: naming the first alone hides the others.
 * Display only; what is saved and sent keeps the bill's own `bill_no`.
 * b: a bill with its lines, or one purchase row.
 */
export const billNumbers = (b) => [...new Set([b, ...(b?.lines || [])].map((x) => String(x?.bill_no || '').trim()).filter(Boolean))];

/** Where space is short, as on the Purchases list: "INV 1 +1 more". '' without a number. */
export const billNoShort = (b) => {
  const nos = billNumbers(b);
  return nos.length > 1 ? `${nos[0]} +${nos.length - 1} more` : nos[0] || '';
};

/** Where there is room: every number. '' without one. */
export const billNoAll = (b, between = ', ') => billNumbers(b).join(between);
