import { describe, it, expect, vi } from 'vitest';
import { holdReportLauncher, isReportLauncherHeld, openReportIssue, onOpenReportIssue } from './reportLauncher';

describe('report launcher', () => {
  it('stays off until every screen holding it has let go', () => {
    expect(isReportLauncherHeld()).toBe(false);
    const a = holdReportLauncher();
    const b = holdReportLauncher();
    a();
    a(); // releasing twice must not free the other hold
    expect(isReportLauncherHeld()).toBe(true);
    b();
    expect(isReportLauncherHeld()).toBe(false);
  });

  it('opens the report form on request, and stops once unsubscribed', () => {
    const fn = vi.fn();
    const off = onOpenReportIssue(fn);
    openReportIssue();
    off();
    openReportIssue();
    expect(fn).toHaveBeenCalledTimes(1);
  });
});
