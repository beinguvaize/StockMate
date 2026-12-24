/**
 * One month's interest on what is still owed on a loan, in whole rupees, half up.
 *
 * Multiply first, divide last. A rate divided by 12 first is cut short (13 / 12),
 * so an interest of exactly 812.50 came out a hair below and lost a rupee.
 * The inner round makes balance x rate a whole number (rates to 6 decimals), so
 * the only division is the last one.
 */
export const monthInterest = (balance, annualRatePct) =>
  Math.round(Math.round((Number(balance) || 0) * (Number(annualRatePct) || 0) * 1e6) / 12e8);

/**
 * The same as it was worked out before this file (divided by 12 first). Only to
 * know a loan that was paid off by it (useAccounts.loanStats). Never for a new
 * payment.
 */
export const monthInterestBefore = (balance, annualRatePct) =>
  Math.round((Number(balance) || 0) * ((Number(annualRatePct) || 0) / 12 / 100));
