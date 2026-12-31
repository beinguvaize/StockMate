import React from 'react';
import { AuthShell, AuthTitle, AuthMark, AuthButton, Icon } from './auth/AuthParts';

/**
 * Shown when the app could not read who you are or which shop you belong to.
 *
 *   kind 'unreachable'  the server did not answer (a gateway 504 while the
 *                       database stalls, no connection, a 15 s time limit)
 *   kind 'unchecked'    the server answered with a refusal (401, 403, 42501):
 *                       the sign-in or the shop could not be checked. Its own
 *                       words: not "couldn't reach", not "not set up".
 *
 * Before this, both showed "This account is not set up yet", the shop-setup
 * page, or an empty page: a shop owner read it as having lost access. Same
 * frame as AccountNotProvisioned (approved auth-14); no new layout.
 */
const ServerUnreachable = ({ kind = 'unreachable', part = 'profile', detail, onRetry, onSignOut, retrying = false }) => {
  const unchecked = kind === 'unchecked';
  const title = !unchecked
    ? "Couldn't reach the server"
    : part === 'tenant' ? "Couldn't check your shop" : "Couldn't check your sign-in";
  const sub = !unchecked
    ? <>Nothing was changed. This is not about your account or your plan: the server did not answer in time. Try again in a moment.</>
    : <>
        Nothing was changed. The server answered, but it would not confirm {part === 'tenant' ? 'your shop for this sign-in' : 'who you are'}
        {detail ? <> ({detail})</> : null}. Try again, or sign out and sign in again.
      </>;
  return (
    <AuthShell>
      <AuthMark tone="am"><Icon.warn size={24} /></AuthMark>
      <AuthTitle title={title} sub={sub} />
      <AuthButton onClick={onRetry} disabled={retrying} busy={retrying}>Try again</AuthButton>
      {onSignOut && <AuthButton variant="alt" onClick={onSignOut}>Sign out</AuthButton>}
    </AuthShell>
  );
};

export default ServerUnreachable;
