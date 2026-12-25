/// Is e-invoicing real yet? No: nothing is connected to the government's
/// invoice portal, so no IRN in the books came from it. While this is false no
/// screen offers to make one, and none shows a stored one as generated. The web
/// has its own (src/lib/eInvoice.js); switch both on together.
const bool kEInvoicingLive =
    bool.fromEnvironment('E_INVOICING_LIVE', defaultValue: false);

const kEInvoicingNotYet = 'E-invoicing is not available yet';
