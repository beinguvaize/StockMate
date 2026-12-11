/**
 * Real dependencies for the billing handlers (_shared/billingHandlers.ts):
 * Deno.env, the service-role client, global fetch. Deno only; the handlers
 * themselves are tested under vitest with fakes.
 */
import { createClient } from "npm:@supabase/supabase-js@2.99.1";
import type { BillingDeps } from "./billingHandlers.ts";

export function billingDeps(): BillingDeps {
  const admin = createClient(
    Deno.env.get("SUPABASE_URL") ?? "",
    Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "",
    { auth: { persistSession: false, autoRefreshToken: false } },
  );
  return {
    env: (k) => Deno.env.get(k),
    userIdFromToken: async (jwt) => {
      const { data, error } = await admin.auth.getUser(jwt);
      return error || !data?.user ? null : data.user.id;
    },
    rpc: async (fn, args) => {
      const { data, error } = await admin.rpc(fn, args);
      return { data, error: error ? { message: error.message, hint: error.hint, code: error.code } : null };
    },
    fetch: (...a) => fetch(...a),
  };
}
