import React from 'react';
import { AuthShell, AuthTitle, AuthMark, AuthButton, Icon } from './auth/AuthParts';

/**
 * Shown when the app could not read who you are or which shop you belong to
 * because the server did not answer (a gateway 504 while the database
 * stalls, no connection, a 15 s time limit).
 *
 * Before this, that same miss showed "This account is not set up yet", the
 * shop-setup page, or an empty page: a shop owner read it as having lost
 * access. It is not about the account or the plan, and the screen says so.
 * Same frame as AccountNotProvisioned (approved auth-14); no new layout.
 */
const ServerUnreachable = ({ onRetry, onSignOut }) => (
  <AuthShell>
    <AuthMark tone="am"><Icon.warn size={24} /></AuthMark>
    <AuthTitle
      title="Couldn't reach the server"
      sub={<>Nothing was changed. This is not about your account or your plan: the server did not answer in time. Try again in a moment.</>}
    />
    <AuthButton onClick={onRetry}>Try again</AuthButton>
    {onSignOut && <AuthButton variant="alt" onClick={onSignOut}>Sign out</AuthButton>}
  </AuthShell>
);

export default ServerUnreachable;
