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
 * Every failure is logged and answered with a plain message the screen shows.
 * Tested under vitest with fakes (src/lib/loginAccessHandler.test.jsx).
 */

export const BAN_OFF = "876000h";
export const BAN_ON = "none";

export type LoginAccessDeps = {
  /** login_access_check called with the caller's JWT (RLS and auth.uid() as the caller). */
  checkAsCaller: (jwt: string, userId: string, state: "on" | "off") =>
    Promise<{ data: unknown; error: { message: string; hint?: string | null } | null }>;
  /** auth.admin.updateUserById(userId, { ban_duration }) with the service key. */
  setBan: (userId: string, banDuration: string) => Promise<{ error: { message: string } | null }>;
  log?: (...a: unknown[]) => void;
  cors?: Record<string, string>;
};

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

  let ban;
  try {
    ban = await deps.setBan(userId, state === "off" ? BAN_OFF : BAN_ON);
  } catch (e) {
    ban = { error: { message: String(e) } };
  }
  if (ban.error) {
    log("login-access: ban update failed", userId, state, ban.error.message);
    return reply({ error: "ban_failed", message: state === "off" ? OFF_LATER : ON_LATER }, 502);
  }
  return reply({ ok: true, state });
}
