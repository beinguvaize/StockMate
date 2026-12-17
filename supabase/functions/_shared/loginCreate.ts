// Rules for dynamic-service (create a login), kept pure so vitest can check
// them (src/lib/loginCreate.test.js).

/**
 * Does this new login take a seat that the plan's login cap counts?
 * A platform-admin login (GLOBAL_ADMIN) never does (public.user_takes_seat),
 * and only a platform admin may ask for one, so the seat pre-check must not
 * refuse it.
 */
export function needsSeatCheck(isGlobalAdmin: boolean, roles: unknown): boolean {
  const list = Array.isArray(roles) ? roles : [];
  // Exact spelling, as the database's seat rule and is_global_admin() test it:
  // 'global_admin' or ' GLOBAL_ADMIN' is not a platform admin, so it takes a seat.
  const wantsPlatformAdmin = list.some((r) => r === "GLOBAL_ADMIN");
  return !(isGlobalAdmin && wantsPlatformAdmin);
}

/**
 * Did the database ANSWER the profile write with a refusal (so nothing was
 * written), or is the outcome unknown (the write may have committed)?
 *
 *   REFUSED  PostgREST answered with a SQLSTATE / PGRST code: the statement
 *            failed and its transaction rolled back.
 *   UNKNOWN  no code (fetch failed, timeout), a bare HTTP status from a
 *            gateway, or a broken database connection (08xxx).
 */
export function profileErrorKind(err: { code?: unknown } | null | undefined): "REFUSED" | "UNKNOWN" {
  const code = String(err?.code ?? "").trim().toUpperCase();
  if (!code) return "UNKNOWN";
  if (/^\d{3}$/.test(code)) return "UNKNOWN";
  if (code.startsWith("08")) return "UNKNOWN";
  return "REFUSED";
}

export type ProfileReread = () => Promise<{ found: boolean; error?: unknown }>;

/**
 * What to do after the profile write failed.
 *
 *   delete_auth  the profile is PROVEN absent: remove the auth user just made
 *   success      the write did land after all: report the login as created
 *   keep         cannot tell: do NOT delete; report the failure and the
 *                auth user id so support can finish or remove it
 *
 * The auth user is deleted only on a proven refusal or a proven absence.
 */
export async function afterProfileError(
  err: { code?: unknown } | null | undefined,
  reread: ProfileReread,
): Promise<"delete_auth" | "success" | "keep"> {
  if (profileErrorKind(err) === "REFUSED") return "delete_auth";
  let r: { found: boolean; error?: unknown };
  try {
    r = await reread();
  } catch {
    return "keep";
  }
  if (r.error) return "keep";
  return r.found ? "success" : "delete_auth";
}

/** The auth API's answer for an email that already has a login. */
export function isAlreadyRegistered(message: unknown): boolean {
  return /already (been )?registered|already exists/i.test(String(message ?? ""));
}

/** Said for every "already registered" that is not our own unfinished login. */
export const ALREADY_REGISTERED_TEXT =
  "A login with this email already exists. Use a different email, or ask that person to sign in with it.";

/**
 * A retry hit "already registered". Make it again ONLY when it is provably
 * the login this function left unfinished (auth_login_by_email answers):
 *   - no profile row for that auth id, in any shop (soft-deleted included)
 *   - its APP metadata (service-role only) names this same shop
 *   - it has never signed in
 * User metadata is never read: anyone can set it on their own sign-up.
 */
export function unfinishedLoginAction(
  found: {
    id?: string | null;
    pending_login_tenant?: string | null;
    last_sign_in_at?: string | null;
    has_profile?: boolean | null;
  } | null | undefined,
  targetTenantId: string | null | undefined,
): "recreate" | "refuse" {
  if (!found?.id || !targetTenantId) return "refuse";
  if (found.has_profile !== false) return "refuse";
  if (found.last_sign_in_at) return "refuse";
  if (String(found.pending_login_tenant ?? "") !== String(targetTenantId)) return "refuse";
  return "recreate";
}
