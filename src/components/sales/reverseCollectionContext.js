import { createContext, useContext } from 'react';

/**
 * What the sales page tells the parts that can start a reversal: whether this
 * login may (can_refund, the cash refund rule), whether the server function
 * exists, how to open the dialog, and a counter that changes after a
 * reversal so lists re-read their rows. Outside the provider nothing shows.
 */
export const NO_REVERSE = { canReverse: false, available: false, version: 0, lastReversed: null, editSaleId: null, cur: '₹', open: () => {} };
export const ReverseCollectionContext = createContext(NO_REVERSE);
export const useReverseCollection = () => useContext(ReverseCollectionContext);
