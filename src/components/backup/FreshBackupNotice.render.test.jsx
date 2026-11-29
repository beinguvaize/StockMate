import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

const state = { owner: true };
vi.mock('../../lib/supabase', () => ({ supabase: { rpc: () => { throw new Error('no server calls in this test'); } } }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ isOwner: state.owner, currentUser: { id: 'u1' } }) }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { name: 'Sample Shop' } }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));

globalThis.React = React;
const { FreshBackupNote, default: DashboardBackupNotice } = await import('./FreshBackupNotice.jsx');

describe('fresh backup notice', () => {
  it('says what to do, as drawn, with no close button', () => {
    const out = renderToStaticMarkup(<FreshBackupNote onDownload={() => {}} onSnooze={() => {}} />);
    expect(out).toContain('Download a new backup');
    expect(out).toContain('cannot be restored');
    expect(out).toContain('Remind me tomorrow');
    expect(out).toContain('Download backup');
    expect(out).toContain('role="status"');
    expect(out).not.toMatch(/aria-label="(Close|Dismiss)"/);
  });

  it('has no Remind me tomorrow on the Backup page copy', () => {
    const out = renderToStaticMarkup(<FreshBackupNote onDownload={() => {}} />);
    expect(out).not.toContain('Remind me tomorrow');
  });

  it('shows nothing on the Dashboard until the server has answered', () => {
    // First render has no status: on a server without backup_status it stays that way.
    expect(renderToStaticMarkup(<DashboardBackupNotice />)).toBe('');
    state.owner = false;
    expect(renderToStaticMarkup(<DashboardBackupNotice />)).toBe('');
  });
});
