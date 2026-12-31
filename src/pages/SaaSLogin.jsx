import React, { useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { supabase } from '../lib/supabase';
import { codeForSignIn, EMAIL_TAKEN, isUnconfirmed, signUpWithCode } from '../lib/emailCode';
import EmailCodeScreen from '../components/auth/EmailCodeScreen';
import {
  AuthShell, AuthTitle, AuthField, AuthInput, PasswordInput, AuthNote,
  AuthButton, OrRule, GoogleG, AuthLink, Swap, Hint,
} from '../components/auth/AuthParts';

const SaaSLogin = () => {
  const navigate = useNavigate();
  const [mode, setMode] = useState('login'); // 'login' | 'signup'
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [name, setName] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [error, setError] = useState('');
  // The code screen: { email, note, wait }. The form under it keeps what was typed.
  const [code, setCode] = useState(null);
  // Back from the code screen with "Change email".
  const [emailFocus, setEmailFocus] = useState(false);
  const [loading, setLoading] = useState(false);
  const [googleLoading, setGoogleLoading] = useState(false);

  // ── Google OAuth ────────────────────────────────────────────────────────────
  const handleGoogleSignIn = async () => {
    setGoogleLoading(true);
    setError('');
    const { error } = await supabase.auth.signInWithOAuth({
      provider: 'google',
      options: {
        redirectTo: `${window.location.origin}/welcome`,
        queryParams: { access_type: 'offline', prompt: 'consent' },
      },
    });
    if (error) {
      setError(error.message);
      setGoogleLoading(false);
    }
    // On success Supabase redirects browser — no further action needed
  };

  // ── Email Login ─────────────────────────────────────────────────────────────
  const handleLogin = async (e) => {
    e.preventDefault();
    setLoading(true);
    setError('');
    const { error } = await supabase.auth.signInWithPassword({ email, password });
    const next = isUnconfirmed(error) ? await codeForSignIn(email) : null;
    setLoading(false);
    if (next) { setCode({ email, ...next }); return; }
    if (error) { setError(error.message); return; }
    // RootRedirect handles where to send them
    navigate('/');
  };

  // ── Email Signup ────────────────────────────────────────────────────────────
  const handleSignUp = async (e) => {
    e.preventDefault();
    setError('');
    if (password !== confirmPassword) { setError('Passwords do not match'); return; }
    if (password.length < 8) { setError('Password must be at least 8 characters'); return; }

    setLoading(true);
    const res = await signUpWithCode({ email, password, name });
    setLoading(false);

    if (res.error) { setError(res.error); return; }
    if (!res.session) { setCode({ email, wait: res.wait }); return; }
    // Auto-confirmed (no email confirmation needed) — go set up workspace
    navigate('/welcome');
  };

  const switchTo = (m) => { setMode(m); setError(''); setCode(null); setEmailFocus(false); };
  const pwBad = !!error && error !== EMAIL_TAKEN && /password/i.test(error);

  const google = (
    <AuthButton variant="gg" onClick={handleGoogleSignIn} disabled={googleLoading || loading} busy={googleLoading}>
      {!googleLoading && <GoogleG />}Continue with Google
    </AuthButton>
  );

  let body;
  if (code) {
    body = (
      <EmailCodeScreen {...code} onChangeEmail={() => { switchTo(mode); setEmailFocus(true); }} onSignIn={() => switchTo('login')}
        // Password reset lives on the sign-in page.
        onForgot={() => navigate('/login', { state: { mode: 'forgot', email: code.email } })} />
    );
  } else if (mode === 'login') {
    body = (
      <>
        <AuthTitle title="Welcome back" sub="Sign in to your shop." />
        <form onSubmit={handleLogin}>
          <AuthField label="Email" htmlFor="reg-login-email">
            <AuthInput id="reg-login-email" type="email" placeholder="you@business.com" required autoFocus={emailFocus} bad={!!error}
              value={email} onChange={e => setEmail(e.target.value)} />
          </AuthField>
          <AuthField label="Password" htmlFor="reg-login-password"
            // Password reset lives on the sign-in page.
            action={<AuthLink className="text-[12.5px]" onClick={() => navigate('/login', { state: { mode: 'forgot', email } })}>Forgot password?</AuthLink>}>
            <PasswordInput id="reg-login-password" placeholder="Password" required bad={!!error}
              value={password} onChange={e => setPassword(e.target.value)} />
          </AuthField>
          {error && <AuthNote tone="rd">{error}</AuthNote>}
          <AuthButton type="submit" disabled={loading} busy={loading}>Sign in</AuthButton>
        </form>
        <OrRule />
        {google}
        <Swap>New to bookledger? <AuthLink onClick={() => switchTo('signup')}>Create an account</AuthLink></Swap>
      </>
    );
  } else {
    body = (
      <>
        <AuthTitle title="Create your account" sub="60 days free. No card needed." />
        <form onSubmit={handleSignUp}>
          <AuthField label="Full name" htmlFor="reg-name">
            <AuthInput id="reg-name" type="text" placeholder="Full name" required
              value={name} onChange={e => setName(e.target.value)} />
          </AuthField>
          <AuthField label="Email" htmlFor="reg-email">
            <AuthInput id="reg-email" type="email" placeholder="you@business.com" required autoFocus={emailFocus}
              value={email} onChange={e => setEmail(e.target.value)} />
          </AuthField>
          <AuthField label="Password" htmlFor="reg-password">
            <PasswordInput id="reg-password" placeholder="Password" required bad={pwBad}
              value={password} onChange={e => setPassword(e.target.value)} />
          </AuthField>
          <AuthField label="Confirm password" htmlFor="reg-confirm">
            <PasswordInput id="reg-confirm" placeholder="Confirm password" required bad={pwBad}
              value={confirmPassword} onChange={e => setConfirmPassword(e.target.value)} />
          </AuthField>
          {error
            ? <AuthNote tone="rd">{error}</AuthNote>
            : <Hint className="-mt-1.5 mb-3">At least 8 characters.</Hint>}
          <AuthButton type="submit" disabled={loading} busy={loading}>Start free trial</AuthButton>
          <p className="mt-3 text-center text-[12px] text-mute">By signing up you agree to the Terms of Service.</p>
        </form>
        <OrRule />
        {google}
        <Swap>Already have an account? <AuthLink onClick={() => switchTo('login')}>Sign in</AuthLink></Swap>
      </>
    );
  }

  return <AuthShell top={!!code}>{body}</AuthShell>;
};

export default SaaSLogin;
