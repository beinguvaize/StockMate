/**
 * login-access: end (off) or allow (on) the sign-in sessions of a login.
 * Body: { user_id, state: "on" | "off" } or { action: "sync" }. Logic and checks:
 * ../_shared/loginAccessHandler.ts and public.login_access_check (20270215).
 * Needs the caller's JWT; uses the service key only for the admin ban call.
 */
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.99.1";
import { handleLoginAccess, isNoLoginError } from "../_shared/loginAccessHandler.ts";

const url = Deno.env.get("SUPABASE_URL") ?? "";
const anon = Deno.env.get("SUPABASE_ANON_KEY") ?? "";
const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "", {
  auth: { persistSession: false, autoRefreshToken: false },
});

Deno.serve((req) => handleLoginAccess(req, {
  checkAsCaller: async (jwt, userId, state) => {
    const asCaller = createClient(url, anon, {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { headers: { Authorization: `Bearer ${jwt}` } },
    });
    const { data, error } = await asCaller.rpc("login_access_check", { p_user_id: userId, p_state: state });
    return { data, error: error ? { message: error.message, hint: error.hint } : null };
  },
  listAsCaller: async (jwt) => {
    const asCaller = createClient(url, anon, {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { headers: { Authorization: `Bearer ${jwt}` } },
    });
    const { data, error } = await asCaller.rpc("login_access_list");
    return { data, error: error ? { message: error.message, hint: error.hint } : null };
  },
  readAuth: async (userId) => {
    const { data, error } = await admin.auth.admin.getUserById(userId);
    // Only GoTrue's own "user_not_found" (code, with status 404) means this
    // users row has no sign-in. Any other error, or no user, stays an error.
    if (isNoLoginError(error)) return { data: null, error: null };
    if (error) return { data: null, error: { message: error.message } };
    if (!data?.user) return { data: null, error: { message: "no user in the answer" } };
    const until = (data.user as { banned_until?: string | null }).banned_until;
    const banned = !!until && new Date(until).getTime() > Date.now();
    const by = (data.user.app_metadata as Record<string, unknown> | undefined)?.banned_by;
    return { data: { banned, bannedBy: typeof by === "string" ? by : null }, error: null };
  },
  setBan: async (userId, banDuration, bannedBy) => {
    const { error } = await admin.auth.admin.updateUserById(userId, {
      ban_duration: banDuration,
      app_metadata: { banned_by: bannedBy },
    });
    return { error: error ? { message: error.message } : null };
  },
}));
