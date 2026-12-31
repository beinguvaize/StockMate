/**
 * The register's keys. One map, so the hints printed beside the controls and
 * the handler cannot disagree.
 * ==========================================================================
 *
 *   F2 search · F3 client · F6 discount · F8 hold · F10 take payment
 *   Alt+1..4 payment method (payment step) · Ctrl/Cmd+P print (saved step)
 *   Enter add / save / next bill · Esc back · ↑ ↓ move
 *   + − quantity and Del remove, on the selected bill line
 *
 * No plain letter or digit is ever a shortcut: a barcode gun types those into
 * the search box. Inside a text field only the F-keys, Alt+digit, Ctrl+P and
 * Esc are taken; everything else is the field's own. Shift+Ctrl/Cmd combos
 * (Electron's Reload App, DevTools) are never touched.
 */

export const POS_KEYS = Object.freeze({
  search: 'F2', client: 'F3', discount: 'F6', hold: 'F8', pay: 'F10',
  print: 'Ctrl P', back: 'Esc', enter: 'Enter',
});

const FKEYS = { F2: 'search', F3: 'client', F6: 'discount', F8: 'hold', F10: 'pay' };

/** True when the key types a character (a barcode digit, a letter). */
export function isPrintableKey(e) {
  return !!e && typeof e.key === 'string' && e.key.length === 1 && !e.ctrlKey && !e.metaKey && !e.altKey;
}

/**
 * The action for a keydown, or null to leave it alone.
 *   ctx.stage        'items' | 'payment' | 'saved'
 *   ctx.inEditable   focus is in an input / textarea / select / contenteditable
 *   ctx.inSearch     focus is in the item search box
 *   ctx.searchEmpty  the search box holds nothing
 *   ctx.lineSelected a bill line is selected
 *   ctx.inAmount     focus is in the payment amount field (Enter saves)
 *   ctx.modalOpen    another dialog is open (its own keys win)
 */
export function posKeyAction(e, ctx = {}) {
  if (!e || ctx.modalOpen) return null;
  const { stage = 'items', inEditable = false, inSearch = false, searchEmpty = true, lineSelected = false } = ctx;
  const mod = e.ctrlKey || e.metaKey;

  if (!mod && !e.altKey && !e.shiftKey && FKEYS[e.key]) return FKEYS[e.key];

  if (e.altKey && !mod && /^Digit[1-4]$/.test(e.code || '')) {
    return stage === 'payment' ? `method:${Number(e.code.slice(5))}` : null;
  }

  if (mod && !e.shiftKey && !e.altKey && (e.key === 'p' || e.key === 'P')) {
    return stage === 'saved' ? 'print' : null;
  }

  if (e.key === 'Escape' && !mod && !e.altKey) return 'back';

  // Below: keys a field owns, so only outside one (or in an empty search box,
  // where +, − and Del have nothing of their own to do).
  const freeHere = !inEditable || (inSearch && searchEmpty);

  if (e.key === 'Enter' && !mod && !e.altKey && !e.shiftKey) {
    if (stage === 'saved' && !inEditable) return 'newSale';
    if (stage === 'payment' && (!inEditable || ctx.inAmount)) return 'save';
    return null; // the search box's own Enter (scan / add) handles items
  }

  if (stage === 'items' && (e.key === 'ArrowDown' || e.key === 'ArrowUp') && !mod && !e.altKey) {
    if (inSearch || !inEditable) return e.key === 'ArrowDown' ? 'down' : 'up';
    return null;
  }

  if (stage === 'items' && lineSelected && freeHere && !mod && !e.altKey) {
    if (e.key === '+' || e.key === '=') return 'qtyUp';
    if (e.key === '-' || e.key === '_') return 'qtyDown';
    if (e.key === 'Delete') return 'remove';
  }
  return null;
}
