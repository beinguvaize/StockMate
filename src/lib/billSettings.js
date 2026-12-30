/**
 * The thermal slip settings (business_profile.bill_settings, Settings >
 * Printing), read one way by every slip: the bill (POSReceipt) and the
 * refund slip (RefundSlip).
 */

// Printed as they are, so a value that is not text is ignored, never a crash.
const text = (v) => (typeof v === 'string' ? v : '');

/** Merge tenant bill_settings with safe defaults so all keys are always defined. */
export const resolveBillSettings = (raw) => { raw = raw ?? {}; return ({
  show_business_name:  raw.show_business_name  ?? true,
  show_address:        raw.show_address        ?? true,
  show_phone:          raw.show_phone          ?? true,
  show_gstin:          raw.show_gstin          ?? true,
  show_customer_name:  raw.show_customer_name  ?? true,
  show_customer_gstin: raw.show_customer_gstin ?? true,
  show_tax_breakdown:  raw.show_tax_breakdown  ?? true,
  show_upi:            raw.show_upi            ?? true,
  // Separate toggle so business can put a QR on the GST invoice but not
  // on every thermal POS slip (or vice versa).
  show_upi_invoice:    raw.show_upi_invoice    ?? true,
  show_discount:       raw.show_discount       ?? true,
  show_party_balance:  raw.show_party_balance  ?? true,
  // Every field is independently toggleable.
  show_bill_no:        raw.show_bill_no        ?? true,
  show_date:           raw.show_date           ?? true,
  show_customer_phone: raw.show_customer_phone ?? true,
  show_payment_status: raw.show_payment_status ?? true,
  show_footer:         raw.show_footer         ?? true,
  // The bill's own number as a scannable code. On by default: the counter
  // already has a scanner, and finding a returned bill by reading digits
  // off paper is the slow half of a return.
  show_barcode:        raw.show_barcode        ?? true,
  show_terms:          raw.show_terms          ?? true,
  // Thermal paper width: '80' (302px) or '58' (219px). Drives the print @page.
  // Saved as a number it means the same.
  paper_width:         String(raw.paper_width || '80'),
  bill_title:          text(raw.bill_title)    || 'TAX INVOICE',
  footer_message:      text(raw.footer_message) || 'Thank You for Your Business!',
  // Editable prefix labels (fall back to defaults when blank).
  labels:              raw.labels              || {},
}); };

// Prefix-label resolver — tenant override or the default text.
export const billLabel = (labels, key, def) => {
  const v = labels?.[key];
  return (typeof v === 'string' && v.trim() !== '') ? v : def;
};
