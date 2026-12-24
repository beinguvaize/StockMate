/**
 * login-access: end or allow the sign-in sessions of a login the shop just
 * switched off, removed or switched back on.
 *
 * Body: { user_id, state: "on" | "off" }. The caller's own JWT is required.
 *  1. public.login_access_check(user_id, state) runs AS THE CALLER: the
 *     caller may manage logins (can_manage_users), the login is in the
 *     caller's shop, is not the caller, not a platform admin, its users row
 *     already says the same thing (off/removed for "off", active for "on"),
 *     and an owner is not left without another active owner (20270215).
 *  2. Then, with the service key, auth.admin.updateUserById(id,
 *     { ban_duration }): "876000h" for off, "none" for on. A ban stops the
 *     refresh token, so other devices are signed out when their access token
 *     next refreshes (within the hour); 20270212 already cut data access.
 * Whose ban is it (17 Dec): an "off" ban writes app_metadata.banned_by =
 * "shop"; "on" lifts only a ban the shop set. A login banned some other way
 * (platform) is left as it is, both ways.
 *
 * Body { action: "sync" } (no user_id): makes every login the caller may
 * change match its users row (public.login_access_list(), as the caller):
 * active ones are allowed (shop bans lifted), off or removed ones banned.
 * Idempotent; the Users page calls it when a switch-on did not reach the
 * sign-in side. Answer: { ok, synced, failed: [user ids] }.
 *
 * Every failure is logged and answered with a plain message the screen shows.
 * Tested under vitest with fakes (src/lib/loginAccessHandler.test.jsx).
 */

export const BAN_OFF = "876000h";
export const BAN_ON = "none";

export type AuthState = { banned: boolean; bannedBy: string | null };

export type LoginAccessDeps = {
  /** login_access_check called with the caller's JWT (RLS and auth.uid() as the caller). */
  checkAsCaller: (jwt: string, userId: string, state: "on" | "off") =>
    PromiseLike<{ data: unknown; error: { message: string; hint?: string | null } | null }>;
  /** login_access_list() with the caller's JWT. */
  listAsCaller: (jwt: string) =>
    PromiseLike<{ data: unknown; error: { message: string; hint?: string | null } | null }>;
  /** auth.admin.getUserById with the service key: is it banned now, and by whom.
   *  { data: null, error: null } = this users row has no sign-in login at all. */
  readAuth: (userId: string) => PromiseLike<{ data: AuthState | null; error: { message: string } | null }>;
  /** auth.admin.updateUserById(userId, { ban_duration, app_metadata: { banned_by } }) with the service key. */
  setBan: (userId: string, banDuration: string, bannedBy: string | null) => PromiseLike<{ error: { message: string } | null }>;
  log?: (...a: unknown[]) => void;
  cors?: Record<string, string>;
};

export const BANNED_BY_SHOP = "shop";

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

/** GoTrue's answer for a login that does not exist: code user_not_found
 *  AND status 404. A bare 404 or "not found" text is NOT enough. */
export function isNoLoginError(err: unknown): boolean {
  const e = err as { code?: unknown; status?: unknown } | null | undefined;
  return !!e && e.code === "user_not_found" && e.status === 404;
}

/**
 * Make one login's sign-in side follow its users row. Never lifts a ban the
 * shop did not set; never marks someone else's ban as the shop's.
 */
export async function applyLoginState(
  deps: Pick<LoginAccessDeps, "readAuth" | "setBan">, userId: string, state: "on" | "off",
): Promise<{ error: string | null; changed: boolean; noLogin?: boolean }> {
  // A users.id that is not a uuid cannot be a sign-in login: skip it,
  // without asking the admin API.
  if (!UUID_RE.test(userId)) return { error: null, changed: false, noLogin: true };
  let cur;
  try { cur = await deps.readAuth(userId); } catch (e) { return { error: String(e), changed: false }; }
  if (cur.error) return { error: cur.error.message, changed: false };
  // No sign-in login behind this users row: nothing to ban or lift. Not a
  // failure, so it neither fails a sync nor keeps a retry marker alive.
  if (!cur.data) return { error: null, changed: false, noLogin: true };
  const { banned, bannedBy } = cur.data;
  const ours = bannedBy === BANNED_BY_SHOP;
  if (state === "off") {
    if (banned && !ours) return { error: null, changed: false };   // someone else's ban stands
    if (banned && ours) return { error: null, changed: false };    // already done
  } else {
    if (!ours) return { error: null, changed: false };             // not banned, or not ours to lift
  }
  let r;
  try {
    r = state === "off"
      ? await deps.setBan(userId, BAN_OFF, BANNED_BY_SHOP)
      : await deps.setBan(userId, BAN_ON, null);
  } catch (e) { r = { error: { message: String(e) } }; }
  return r.error ? { error: r.error.message, changed: false } : { error: null, changed: true };
}

const DEFAULT_CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const HINT_STATUS: Record<string, number> = { not_signed_in: 401, forbidden: 403, not_found: 404, conflict: 409 };

export const OFF_LATER =
  "The login is switched off, but its session could not be ended now. It will end within the hour.";
export const ON_LATER =
  "The login is switched on, but signing in may stay blocked for now. Switch it on again in a minute.";

export async function handleLoginAccess(req: Request, deps: LoginAccessDeps): Promise<Response> {
  const cors = deps.cors ?? DEFAULT_CORS;
  const log = deps.log ?? ((...a: unknown[]) => console.error(...a));
  const reply = (body: unknown, status = 200) =>
    new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return reply({ error: "method_not_allowed", message: "Use POST." }, 405);

  const h = req.headers.get("Authorization") ?? "";
  const jwt = h.startsWith("Bearer ") ? h.slice(7).trim() : "";
  if (!jwt) return reply({ error: "not_signed_in", message: "Please sign in again." }, 401);

  let body: Record<string, unknown> | null = null;
  try {
    const b = await req.json();
    body = b && typeof b === "object" ? b as Record<string, unknown> : null;
  } catch { body = null; }
  if (body?.action === "sync") return await sync(jwt, deps, reply, log);

  const userId = typeof body?.user_id === "string" ? body.user_id.trim() : "";
  const state = body?.state === "on" || body?.state === "off" ? body.state : null;
  if (!userId || !state) {
    return reply({ error: "bad_request", message: "Say which login, and on or off." }, 400);
  }

  let check;
  try {
    check = await deps.checkAsCaller(jwt, userId, state);
  } catch (e) {
    log("login-access: check failed", userId, state, e);
    return reply({ error: "server_error", message: state === "off" ? OFF_LATER : ON_LATER }, 500);
  }
  if (check.error) {
    const status = HINT_STATUS[String(check.error.hint ?? "")];
    const message = String(check.error.message ?? "").replace(/^LOGIN_ACCESS:\s*/, "");
    if (status) return reply({ error: check.error.hint, message }, status);
    log("login-access: check failed", userId, state, check.error.message);
    return reply({ error: "server_error", message: state === "off" ? OFF_LATER : ON_LATER }, 500);
  }

  const ban = await applyLoginState(deps, userId, state);
  if (ban.error) {
    log("login-access: ban update failed", userId, state, ban.error);
    return reply({ error: "ban_failed", message: state === "off" ? OFF_LATER : ON_LATER }, 502);
  }
  return reply({ ok: true, state });
}

/** The most logins one sync call touches (a shop has a handful). */
export const SYNC_MAX = 100;

async function sync(
  jwt: string, deps: LoginAccessDeps,
  reply: (body: unknown, status?: number) => Response, log: (...a: unknown[]) => void,
): Promise<Response> {
  let list;
  try {
    list = await deps.listAsCaller(jwt);
  } catch (e) {
    log("login-access: sync list failed", e);
    return reply({ error: "server_error", message: "Could not check the logins now. Try again in a minute." }, 500);
  }
  if (list.error) {
    const status = HINT_STATUS[String(list.error.hint ?? "")];
    const message = String(list.error.message ?? "").replace(/^LOGIN_ACCESS:\s*/, "");
    if (status) return reply({ error: list.error.hint, message }, status);
    log("login-access: sync list failed", list.error.message);
    return reply({ error: "server_error", message: "Could not check the logins now. Try again in a minute." }, 500);
  }
  const rows = (Array.isArray(list.data) ? list.data : [])
    .filter((r): r is { user_id: string; state: "on" | "off" } =>
      !!r && typeof (r as { user_id?: unknown }).user_id === "string"
      && ((r as { state?: unknown }).state === "on" || (r as { state?: unknown }).state === "off"))
    .slice(0, SYNC_MAX);
  const failed: string[] = [];
  const noLogin: string[] = [];
  let changed = 0;
  for (const r of rows) {
    const res = await applyLoginState(deps, r.user_id, r.state);
    if (res.error) { failed.push(r.user_id); log("login-access: sync failed for", r.user_id, r.state, res.error); }
    else if (res.noLogin) noLogin.push(r.user_id);
    else if (res.changed) changed++;
  }
  return reply({ ok: failed.length === 0, synced: rows.length, changed, failed, no_login: noLogin }, failed.length ? 502 : 200);
}
