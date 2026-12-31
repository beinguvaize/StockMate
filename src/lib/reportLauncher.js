import { useEffect, useSyncExternalStore } from 'react';

/**
 * The floating "Report" button sits in the window's bottom-right corner.
 * A screen that keeps its own main action there (the register's "Take
 * payment") holds the launcher off while it is open and offers its own way
 * in through openReportIssue(), so the report form stays reachable and
 * nothing is drawn over a payment figure.
 */
let holds = 0;
const holdSubs = new Set();
const openSubs = new Set();
const emit = (subs) => subs.forEach((fn) => fn());

export const holdReportLauncher = () => {
  holds += 1;
  emit(holdSubs);
  let released = false;
  return () => {
    if (released) return;
    released = true;
    holds -= 1;
    emit(holdSubs);
  };
};

export const isReportLauncherHeld = () => holds > 0;

const subscribeHeld = (fn) => { holdSubs.add(fn); return () => holdSubs.delete(fn); };

/** True while any open screen is holding the floating launcher off. */
export const useReportLauncherHeld = () =>
  useSyncExternalStore(subscribeHeld, isReportLauncherHeld, () => false);

/** Hold the floating launcher off for as long as the calling screen is open. */
export const useHoldReportLauncher = () => { useEffect(() => holdReportLauncher(), []); };

export const openReportIssue = () => emit(openSubs);
export const onOpenReportIssue = (fn) => { openSubs.add(fn); return () => openSubs.delete(fn); };
