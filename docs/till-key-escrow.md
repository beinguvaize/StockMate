# Till key escrow (option A)

Each till encrypts its local database with its own key. The server keeps a
spare copy so the owner can recover a till's data when the PC dies. Option A:
the spare copy is wrapped by the `till-key` edge function with a second key,
`TILL_KEY_WRAP_KEY`, that lives in the function's secrets and never in the
database.

Code: `supabase/functions/till-key/` (`wrap.js` crypto, `handler.js` requests),
`supabase/migrations/20270185_till_shifts_keys_status.sql` (tables + RPCs).
Tests: `src/lib/tillKeyWrap.test.js`, `supabase/tests/till_shifts_keys_test.sql`.
Till-facing shapes: `docs/till-server-contract.md` section 9.

## How it works

- The till sends its key to the function (`deposit`). The function checks the
  session, then calls the database AS THE CALLER, so the database's own rules
  still decide (shop login, till registered to the shop; for fetch: owner
  only, signed in within 10 minutes or second factor, 5 per hour; every call
  logged).
- The function wraps the key: AES-256-GCM, a new random 12-byte nonce each
  time, and the shop id + till id + version bound in as additional data. A
  blob copied to another shop, till or version will not open.
- Stored envelope: `tkw1.<kid>.<nonce>.<ciphertext+tag>` (base64url). `kid` =
  first 8 hex of SHA-256 of the wrap key, so each blob says which wrap key
  made it. A table CHECK and the RPC refuse anything else, so a raw key cannot
  be stored by anyone, including through SQL.
- "Same key again?" is answered by a keyed fingerprint (HMAC-SHA256 with a
  subkey of the wrap key). The database compares it but cannot reverse it.
- `fetch` returns envelopes from the database; the function opens them and
  hands the key back with `Cache-Control: no-store`.
- Neither the function nor the database logs a key, a fingerprint or an
  envelope. Errors carry codes only.

### Why the RPCs stay callable by signed-in logins

The function calls them with the caller's JWT so the existing rules (owner
check, fresh sign-in from the JWT's `amr`/`aal`, rate limit, log) keep
deciding without being re-written in the function and without giving the
function the service role. The database is closed instead by only ever
accepting and returning ciphertext:

- Calling `till_key_deposit` directly with a raw key → `not_wrapped`; the
  table CHECK refuses it even for a superuser insert.
- Calling `till_key_fetch` directly → envelopes only; useless without the
  function's secret.
- The one thing a direct caller can do is store a made-up string that LOOKS
  like an envelope. It will not open (GCM tag), so the function never hands
  it out as a key; at worst it is a junk version next to the real ones (the
  same thing a shop login can already do by depositing a wrong key through
  the function). Fetch returns every live version, newest first, and marks
  the ones that do not open.

## What option A protects against, and what it does not

Protects against:
- A database dump or backup copy leaking: it holds only ciphertext.
- Someone with SQL access only (a leaked DB password, a support session, a
  bad query tool): they can read envelopes, not keys.
- A shop login calling the RPCs directly: no way to read a key except
  through the function and its owner rules.
- A blob moved between shops, tills or versions: it will not open.

Does NOT protect against:
- An operator who has BOTH database access and the function's secrets (the
  Supabase project owner can read both). They can unwrap every key. Option A
  splits the two; it does not remove the trust in whoever holds both.
- A stolen owner session that signed in within the last 10 minutes: it can
  fetch (5 per hour, and every fetch is in the log the owner can read).
- Malware on the till PC itself: it already has the key in memory.
- Losing the wrap key: every envelope made with it is gone for good. Keep a
  copy of the secret somewhere offline that only the owner controls.

## Going live on production (owner does the secret himself)

Order matters: secret, then function, then migration. With the secret
missing the function refuses (`TILL_KEY_WRAP_KEY_MISSING`) and stores
nothing; with the migration missing it just errors. No order stores a raw key.

1. Secret (owner, on his own machine; the value is never shown or saved):

   ```
   printf 'TILL_KEY_WRAP_KEY=%s\n' "$(openssl rand -base64 32)" \
     | supabase secrets set --project-ref <prod ref> --env-file /dev/stdin
   ```

   Also keep an offline copy: generate once into a password manager instead,
   then set it from there. `supabase secrets list` shows the NAME only.
2. Function: `supabase functions deploy till-key --project-ref <prod ref>`
   (JWT verification stays on; do not pass `--no-verify-jwt`).
3. Migration: apply `20270184_till_sales` and `20270185_till_shifts_keys_status`
   by name (Supabase MCP `apply_migration`, as for other migrations).
4. Check: an unauthenticated POST to `/functions/v1/till-key` → 401; a
   signed-in till's deposit → `{ ok: true, version: 1 }`; the row in
   `_till_key_escrow` starts with `tkw1.`.

## Rotating the wrap key

1. Set `TILL_KEY_WRAP_KEY_PREVIOUS` to the CURRENT value and
   `TILL_KEY_WRAP_KEY` to a new one, in one `secrets set` (the owner copies
   the old value from his offline copy; never through a chat or a file in the
   repo).
2. Tills deposit on every start: each one's next deposit has a new
   fingerprint, so it is stored as a new version wrapped with the new key.
   Old versions still open with `_PREVIOUS` (fetch marks them `rewrap_due`).
3. Watch progress (no key material in this query):

   ```sql
   SELECT split_part(wrapped_key, '.', 2) AS kid, count(*)
     FROM public._till_key_escrow WHERE revoked_at IS NULL GROUP BY 1;
   ```

   When every live till has a version under the new kid, optionally revoke
   the old versions, then unset `TILL_KEY_WRAP_KEY_PREVIOUS`. Versions still
   under the old kid become unopenable (`TILL_KEY_WRAP_KEY_UNKNOWN`).

## Recovery when a till PC dies

1. The owner signs in again (fresh sign-in, or second factor) on the new PC's
   till app or the owner screen.
2. The app calls `fetch` for the dead till's device id → the key versions,
   newest first.
3. The app opens the dead till's database copy (from its backup) trying each
   key; the first that opens it is the one.
4. The new till registers as a new device (new prefix) and deposits its own
   new key; the owner may revoke the dead till's versions afterwards.

Every fetch, allowed or refused, appears in `till_key_log_list()`.
