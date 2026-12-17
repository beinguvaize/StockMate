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

/**
 * A retry hit "already registered". Finish that login (write its profile)
 * only when it is provably the unfinished one: an auth user with NO profile
 * row whose metadata names the SAME shop. Anything else is a real clash.
 */
export function finishUnfinishedLogin(
  found: { id?: string | null; tenant_id?: string | null } | null | undefined,
  profileExists: boolean,
  targetTenantId: string | null | undefined,
): "finish" | "refuse" {
  if (!found?.id || profileExists) return "refuse";
  if (!targetTenantId || String(found.tenant_id ?? "") !== String(targetTenantId)) return "refuse";
  return "finish";
}
