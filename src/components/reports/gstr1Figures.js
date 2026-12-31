import { round2 } from '../../utils/financialCalculations';

/** The total row of each GSTR-1 table; moved from GSTR1Report unchanged. */
export const gstr1Totals = (gstr1) => ({
  b2b: {
    taxable: round2(gstr1.b2b.reduce((a, r) => a + r.taxable, 0)),
    cgst: round2(gstr1.b2b.reduce((a, r) => a + r.cgst, 0)),
    sgst: round2(gstr1.b2b.reduce((a, r) => a + r.sgst, 0)),
    igst: round2(gstr1.b2b.reduce((a, r) => a + r.igst, 0)),
    invoiceValue: round2(gstr1.b2b.reduce((a, r) => a + r.invoiceValue, 0)),
  },
  b2cl: {
    taxable: round2(gstr1.b2cl.reduce((a, r) => a + r.taxable, 0)),
    igst: round2(gstr1.b2cl.reduce((a, r) => a + r.igst, 0)),
    invoiceValue: round2(gstr1.b2cl.reduce((a, r) => a + r.invoiceValue, 0)),
  },
  b2cs: {
    taxable: round2(gstr1.b2cs.reduce((a, r) => a + r.taxable, 0)),
    cgst: round2(gstr1.b2cs.reduce((a, r) => a + r.cgst, 0)),
    sgst: round2(gstr1.b2cs.reduce((a, r) => a + r.sgst, 0)),
    igst: round2(gstr1.b2cs.reduce((a, r) => a + r.igst, 0)),
  },
  hsn: {
    qty: gstr1.hsn.reduce((a, r) => a + r.qty, 0),
    taxable: round2(gstr1.hsn.reduce((a, r) => a + r.taxable, 0)),
    cgst: round2(gstr1.hsn.reduce((a, r) => a + r.cgst, 0)),
    sgst: round2(gstr1.hsn.reduce((a, r) => a + r.sgst, 0)),
    igst: round2(gstr1.hsn.reduce((a, r) => a + r.igst, 0)),
    totalValue: round2(gstr1.hsn.reduce((a, r) => a + r.totalValue, 0)),
  },
});
