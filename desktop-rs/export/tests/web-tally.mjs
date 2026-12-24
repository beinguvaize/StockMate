// Writes web-tally.xml with the web's own code, from the documents that tests/tally.rs has too.
//   node desktop-rs/export/tests/web-tally.mjs
import { writeFileSync } from 'node:fs';
import { buildSaleVoucher, buildPurchaseVoucher, buildTallyXml } from '../../../src/lib/tallyExport.js';

const sale = (number, date, partyName, taxable, cgst, sgst, igst, roundOff, narration) => buildSaleVoucher({ number, date, partyName, taxable, cgst, sgst, igst, roundOff, narration });
const xml = buildTallyXml({
  parties: [
    { name: 'Ram & Sons <Retail>', gst_no: '32ABCDE1234F1Z5', state: 'Kerala', address: "12 'Main' Road\nThrissur" },
    { name: 'ശ്രീലക്ഷ്മി സ്റ്റോഴ്സ്' },
  ],
  vouchers: [
    sale('C1/26-27/1', '2026-04-01', 'Ram & Sons <Retail>', 1000, 90, 90, 0, 0, 'first "bill"'),
    sale('C1/26-27/2', '2026-12-24', 'ശ്രീലക്ഷ്മി സ്റ്റോഴ്സ്', 1234.56, 0, 0, 222.22, 0.22, ''),
    sale('C1/26-27/3', '2027-03-31', '', 100.4, 0, 0, 0, -0.4, ''),
    sale('C1/26-27/4', '2026-12-24', '', 0.1, 0.2, 0.2, 0, 0, ''),
    buildPurchaseVoucher({ number: 'P&1', date: '2026-05-06', partyName: 'Ram & Sons <Retail>', taxable: 99999999.99, cgst: 0.01, sgst: 0.01, igst: 0 }),
  ],
});
writeFileSync(new URL('./web-tally.xml', import.meta.url), xml);
