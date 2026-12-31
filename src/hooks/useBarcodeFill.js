import { useCallback, useEffect, useRef, useState } from 'react';
import { flushSync } from 'react-dom';
import { lookupCode } from '../lib/gtin';
import { barcodeTaken, fillFrom, lookupBarcode, lookupIsLive, undoPatch } from '../lib/catalogLookup';
import { caseName } from '../lib/shopTextStyle';

export const TYPING_PAUSE_MS = 700;
const NOTHING = { kind: null, answer: null, filled: {} };

/**
 * The barcode box of Add Product (approved barcode-fill board).
 *
 * `enabled` is off on Edit Product and for services: then nothing is looked up
 * and nothing shows. `set` takes a patch for the form.
 */
export function useBarcodeFill({ enabled, form, set, existingBarcodes, categories }) {
  const [look, setLook] = useState(NOTHING);
  const held = useRef(false);   // a save is running
  // What a late reply must see: the form as it is then, not when it was asked.
  const now = useRef({ form, set, look, existingBarcodes, categories });
  useEffect(() => { now.current = { form, set, look, existingBarcodes, categories }; });
  const asking = useRef({ timer: null, ctl: null, done: null });   // done: the text last checked

  const stop = useCallback(() => {
    clearTimeout(asking.current.timer);
    asking.current.ctl?.abort();
    asking.current = { timer: null, ctl: null, done: asking.current.done };
  }, []);
  const clear = useCallback(() => { stop(); asking.current.done = null; setLook(NOTHING); }, [stop]);

  // Closed, or turned into a service: a reply still on its way is dropped.
  useEffect(() => stop, [enabled, stop]);

  const check = useCallback(async (raw) => {
    const text = String(raw || '').trim();
    if (held.current) return;
    stop();
    asking.current.done = text;
    if (!text) return;
    if (barcodeTaken(text, now.current.existingBarcodes)) { setLook({ ...NOTHING, kind: 'dup' }); return; }
    const code = lookupCode(text);
    if (!code) return;
    if (typeof navigator !== 'undefined' && navigator.onLine === false) {
      if (lookupIsLive()) setLook({ ...NOTHING, kind: 'offline' });
      return;
    }
    const ctl = new AbortController();
    asking.current.ctl = ctl;
    if (lookupIsLive()) setLook({ ...NOTHING, kind: 'looking' });
    const reply = await lookupBarcode(code, { signal: ctl.signal });
    if (ctl.signal.aborted) {
      if (!asking.current.ctl) setLook((l) => (l.kind === 'looking' ? NOTHING : l));
      if (asking.current.done === text) asking.current.done = null;   // never answered: may be asked again
      return;
    }
    asking.current.ctl = null;
    if (reply.kind !== 'found') { setLook({ ...NOTHING, kind: reply.kind === 'silent' ? null : reply.kind }); return; }
    const { patch, filled, ...answer } = fillFrom(reply.item, now.current.form, { categories: now.current.categories, style: caseName });
    // At once, not when React gets to it: a Save pressed next must send what shows.
    flushSync(() => {
      setLook({ kind: answer.kind, answer: { ...answer, item: reply.item }, filled });
      if (Object.keys(patch).length) now.current.set(patch);
    });
  }, [stop]);

  /** The box changed. `own`: Assign made the code, so it is never looked up. */
  const change = (value, { own = false } = {}) => {
    const { form: f, look: l } = now.current;
    const before = lookupCode(f.barcode);
    if (!enabled || (!own && before && before === lookupCode(value))) {
      // The same code written another way (a space, a leading 0): nothing to ask again.
      if (asking.current.done !== null) asking.current.done = value.trim();
      set({ barcode: value });
      return;
    }
    // Another barcode is another product: what we filled for the last one goes.
    set({ barcode: value, ...undoPatch(l.filled, f) });
    clear();
    if (own) asking.current.done = value;
    else if (value.trim()) asking.current.timer = setTimeout(() => check(value), TYPING_PAUSE_MS);
  };

  return {
    look: enabled && form.barcode ? look : NOTHING,
    inputProps: {
      onChange: (e) => change(e.target.value),
      // A scanner ends with Enter: that must look up, never save the form.
      // Ctrl or Cmd Enter still saves (AddItemModal listens for it).
      onKeyDown: (e) => {
        if (e.key !== 'Enter' || e.ctrlKey || e.metaKey) return;
        e.preventDefault();
        e.target.select?.();   // the next scan replaces this one, not adds to it
        const again = asking.current.done !== e.target.value.trim() || ['fail', 'offline'].includes(look.kind);
        if (enabled && again && look.kind !== 'looking') check(e.target.value);
      },
      onBlur: (e) => { if (enabled && asking.current.done !== e.target.value.trim()) check(e.target.value); },
    },
    assign: (code) => change(code, { own: true }),
    /** A save starts: a reply from now on is dropped, or the form would show
     *  something that is not in the saved row. `release` when it is over. */
    hold: () => { held.current = true; if (asking.current.ctl) clear(); else stop(); },
    release: () => { held.current = false; },
    /** Becoming a service: the patch that takes back what we filled. */
    takeBack: () => { clear(); return undoPatch(look.filled, form); },
    undo: () => { set(undoPatch(look.filled, form)); setLook(NOTHING); },
    /** Puts our suggestion in place of what he typed; Undo gives his back. */
    use: (key, value) => {
      setLook((l) => ({ ...l, filled: { ...l.filled, [key]: { value, before: form[key] || '' } } }));
      set({ [key]: value });
    },
  };
}
