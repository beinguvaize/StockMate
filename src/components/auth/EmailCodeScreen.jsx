import React, { useEffect, useRef, useState } from 'react';
import { AuthTitle, AuthMark, AuthNote, AuthButton, AuthLink, Swap, OtpBoxes, Icon } from './AuthParts';
import { CODE_LENGTH, CODE_SENT, WRONG_CODE, resendEmailCode, verifyEmailCode } from '../../lib/emailCode';

/** Six digits out of whatever was pasted: "482 917", or the whole mail subject. */
const digitsOf = (text) => (/\b\d{6}\b/.exec(text)?.[0] ?? text.replace(/\D/g, '')).slice(0, CODE_LENGTH);

/**
 * "Check your email": the 6-digit code from the sign-up mail (approved picture
 * of 30 Dec 2026). Used by both sign-up pages, and after a sign-in with an
 * email that was never confirmed (`note` says so then).
 *
 * There is no success screen and nothing to navigate: a right code signs the
 * person in, AuthContext loads who they are, and GuestRoute (App.jsx) moves on
 * to shop setup. Until then the button stays on "Verifying…"; going there at
 * once would show the sign-in form for a moment.
 */
export default function EmailCodeScreen({ email, note = '', wait = 0, onChangeEmail, onSignIn, onForgot }) {
  const [code, setCode] = useState('');
  const [busy, setBusy] = useState(false);
  const [sending, setSending] = useState(false);
  // { tone, text }: the line under the boxes.
  const [said, setSaid] = useState(null);
  const [bad, setBad] = useState(false);
  const input = useRef(null);
  const checking = useRef(false);

  // Counted from the clock: a background tab slows timers down.
  const [now, setNow] = useState(() => Date.now());
  const [until, setUntil] = useState(() => Date.now() + wait * 1000);
  const left = Math.max(0, Math.ceil((until - now) / 1000));
  const waiting = left > 0;
  useEffect(() => {
    if (!waiting) return undefined;
    const t = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(t);
  }, [waiting]);
  const waitFor = (seconds) => {
    const at = Date.now();
    setNow(at);
    setUntil(at + seconds * 1000);
  };

  const verify = async (token) => {
    if (checking.current) return;
    if (token.length < CODE_LENGTH) {
      setSaid({ tone: 'rd', text: 'Enter the 6-digit code.' });
      input.current?.focus();
      return;
    }
    checking.current = true;
    setBusy(true); setSaid(null); setBad(false);
    const res = await verifyEmailCode(email, token);
    if (res.ok) return;
    checking.current = false;
    setBusy(false);
    if (res.wrong) {
      setCode(''); setBad(true);
      setSaid({ tone: 'rd', text: WRONG_CODE });
    } else {
      setSaid({ tone: res.limited ? 'am' : 'rd', text: res.error });
    }
    input.current?.focus();
  };

  const enter = (next) => {
    if (checking.current || next === code) return;
    setCode(next); setBad(false); setSaid(null);
    if (next.length === CODE_LENGTH) verify(next);
  };

  const sendAgain = async () => {
    if (sending || waiting || checking.current) return;
    setSending(true); setSaid(null); setBad(false);
    // The button is about to be switched off, and would drop the focus.
    input.current?.focus();
    const res = await resendEmailCode(email);
    setSending(false);
    waitFor(res.wait);
    if (res.sent) setCode('');
    setSaid(res.sent ? { tone: 'gr', text: CODE_SENT } : { tone: res.limited ? 'am' : 'rd', text: res.error });
  };

  return (
    <>
      {/* Left out on a phone, so that Verify stays above the number keypad. */}
      <div className="hidden lg:block"><AuthMark><Icon.mail size={24} /></AuthMark></div>
      <AuthTitle title="Check your email"
        sub={<span id="email-code-sub">Enter the 6-digit code for <b className="break-words font-semibold text-ink">{email}</b></span>} />
      {note && !said && <AuthNote tone="am"><span id="email-code-note">{note}</span></AuthNote>}
      <form noValidate onSubmit={(e) => { e.preventDefault(); verify(code); }}>
        <OtpBoxes ref={input} aria-label="6-digit code" type="text" inputMode="numeric" autoComplete="one-time-code"
          aria-describedby={said ? 'email-code-sub email-code-said' : note ? 'email-code-sub email-code-note' : 'email-code-sub'}
          autoFocus readOnly={busy} caret bad={bad} maxLength={null}
          value={code}
          onChange={(e) => enter(e.target.value.replace(/\D/g, '').slice(0, CODE_LENGTH))}
          onPaste={(e) => {
            // The whole code replaces what is there; the box's own paste would
            // add to it, spaces and all.
            const pasted = digitsOf(e.clipboardData?.getData('text') || '');
            if (pasted.length < CODE_LENGTH) return;
            e.preventDefault();
            enter(pasted);
          }} />
        {/* Always on the page, so a screen reader hears what appears in it. */}
        <div role="status">
          {said && said.tone !== 'rd' && <AuthNote tone={said.tone} role="none" className="mb-0 mt-3"><span id="email-code-said">{said.text}</span></AuthNote>}
        </div>
        {said?.tone === 'rd' && <AuthNote tone="rd" className="mb-0 mt-3"><span id="email-code-said">{said.text}</span></AuthNote>}
        <div className="mt-3 flex justify-between text-[13px]">
          <AuthLink disabled={busy} onClick={onChangeEmail}>Change email</AuthLink>
          {waiting
            ? <span className="text-body">Send again in {left}s</span>
            : <AuthLink disabled={busy || sending} onClick={sendAgain}>Send again</AuthLink>}
        </div>
        <AuthButton type="submit" className="mt-5" busy={busy} disabled={busy}>{busy ? 'Verifying…' : 'Verify'}</AuthButton>
      </form>
      <p className="mt-3 text-center text-[13px] text-body">No email? Look in spam.</p>
      {/* The same for everyone who signs up, so it does not tell whether the
          address has an account. A sign-in got the password right already. */}
      {!note && (
        <Swap>
          If this email is new, we sent a code.<br />
          Already have an account? <AuthLink onClick={onSignIn}>Sign in</AuthLink> or <AuthLink onClick={onForgot}>Forgot password</AuthLink>
        </Swap>
      )}
    </>
  );
}
