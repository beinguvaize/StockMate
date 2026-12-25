/**
 * Is e-invoicing real yet? No: nothing is connected to the government's
 * invoice portal, so no IRN in the books came from it. While this is false no
 * screen offers to make one, and none shows a stored one as generated.
 * Set it to true only with a working connection (the phone has its own:
 * mobile_app/lib/features/invoices/data/e_invoice.dart).
 */
export const E_INVOICING_LIVE = false;

export const E_INVOICING_NOT_YET = 'E-invoicing is not available yet';
