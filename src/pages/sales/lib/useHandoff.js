import { useEffect, useState } from 'react';
import { readHandoff } from '../../../lib/convertHandoff';

/**
 * What an estimate or order left for New sale (sessionStorage 'estimate_cart').
 *
 * Reading it takes nothing away: React can throw the first drawing of a page
 * away and start anew, and a new build can reload the page while it is still
 * opening. The items used to be gone by then and the bill opened empty.
 * They are used up when the bill opens, or when the person leaves before that.
 */
const KEY = 'estimate_cart';

const read = () => {
  try {
    const raw = sessionStorage.getItem(KEY);
    return { raw, handoff: raw ? readHandoff(raw) : null };
  } catch { return { raw: null, handoff: null }; }
};

/** What was handed over, read once for the life of the page; `raw` is for useHandoffDone. */
export const useHandoff = () => useState(read)[0];

/** @param {boolean} opening  the page is past its own loading: the bill is on screen now */
export function useHandoffDone(raw, opening) {
  useEffect(() => {
    const done = () => {
      // Only what was read: something newer is for the next bill.
      try { if (raw && sessionStorage.getItem(KEY) === raw) sessionStorage.removeItem(KEY); } catch { /* storage unavailable */ }
    };
    if (opening) done();
    return done;
  }, [raw, opening]);
}
