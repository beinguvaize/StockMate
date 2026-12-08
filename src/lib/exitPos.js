/**
 * Where "Exit POS" goes. Back to the screen the cashier came from when there
 * is one; otherwise home. navigate(-1) alone did nothing when Sales was the
 * first screen of the session (the app opened on it, or after sign-in), so
 * the button left full screen but stayed on Sales.
 *
 * React Router keeps its own position in history.state.idx (0 = the first
 * entry it made). Anything else (no state, a non-number) counts as no history.
 */
export function exitPosTarget(historyState) {
  const idx = historyState && typeof historyState.idx === 'number' ? historyState.idx : 0;
  return idx > 0 ? -1 : '/';
}
