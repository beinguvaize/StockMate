import { DEFAULT_DOC_TEXTS } from '../../../components/invoice/invoiceLayouts';

/** print_settings as saved for the shop, else the copy older saves left in this browser. */
const readPrefs = (business, tenantId) => {
  if (business?.print_settings && typeof business.print_settings === 'object') return business.print_settings;
  try { return JSON.parse(localStorage.getItem(`print_settings_${tenantId || 'default'}`)) || {}; } catch { return {}; }
};

/**
 * The shop's receipt settings, for this slip.
 * Paper: Settings saves two widths at once, "Receipt printer" (this slip's)
 * and the receipt design's. Where they differ this slip keeps the first, so
 * no counter's paper changes; with none saved it takes the design's.
 * Footer: a footer the shop typed for this slip long ago still prints until
 * it types one for the receipt.
 */
export function slipSettings(business, tenantId) {
  const prefs = readPrefs(business, tenantId);
  const bill = business?.bill_settings || {};
  const oldFooter = prefs.docTexts?.rcptFooter;
  return {
    ...bill,
    paper_width: String(prefs.paper || bill.paper_width) === '58' ? '58' : '80', // an old "A4" prints as 80
    footer_message: bill.footer_message
      || (typeof oldFooter === 'string' && oldFooter && oldFooter !== DEFAULT_DOC_TEXTS.rcptFooter ? oldFooter : undefined),
  };
}
