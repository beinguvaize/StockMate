import { useEffect, useRef } from 'react';
import { classifyWrite } from '../lib/serverReach';

/**
 * A change was sent from a dialog, the page was left, and only then the server said no, or
 * nothing at all. The dialog that would say it is gone, so it is said as a notice that stays.
 *
 * Returns { here, said }: `here.current` is false once the page is left, and
 * said(what, run) is `run` with that notice. `what` names the change and whose it is,
 * from the arguments: "Delete the payment of ₹200 to First Traders".
 *
 * `reread` reads this page's lists again. It is called when a change sent from a page that was left
 * has its answer: this page may be the same person's, opened again before it, and show them as they were.
 */
const pages = new Set();   // the open pages' reread

export function useLateFailure(notify, reread) {
  const here = useRef(true);
  useEffect(() => { here.current = true; return () => { here.current = false; }; }, []);
  const latest = useRef(reread);
  useEffect(() => { latest.current = reread; });
  useEffect(() => { const again = () => latest.current?.(); pages.add(again); return () => { pages.delete(again); }; }, []);
  const tell = (what, cause) => {
    if (here.current) return;
    const f = classifyWrite(cause, { noun: 'change' });
    notify(`${what}: ${f.maySaved ? `${f.title}. It may have gone through: look there before trying again. (${f.detail})` : `not done. ${f.detail}`}`, 'error', 0);
  };
  const said = (what, run) => async (...sent) => {
    let res;
    try { res = await run(...sent); } catch (error) { tell(what(...sent), error); throw error; }
    if (res?.success === false || res?.error) tell(what(...sent), res.error);
    if (!here.current) pages.forEach((again) => again());
    return res;
  };
  return { here, said };
}
