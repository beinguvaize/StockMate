// catalog-lookup: see handler.ts. Deployed with JWT verification ON.
// Secrets, set by the owner: CATALOG_CONTACT (the address Open Food Facts can
// write to; without it nothing is asked) and CATALOG_LOOKUP_ON ("off" stops it).
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.99.1";
import { handle } from "./handler.ts";

const options = { auth: { persistSession: false, autoRefreshToken: false } };
const url = Deno.env.get("SUPABASE_URL")!;
const anonKey = Deno.env.get("SUPABASE_ANON_KEY")!;
const anon = createClient(url, anonKey, options);
const admin = createClient(url, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, options);
const say = (write: (line: string) => void) => (event: string, fields = {}) =>
  write(JSON.stringify({ fn: "catalog-lookup", event, ...fields }));

Deno.serve((req) => handle(req, {
  // Read per request: a changed secret applies as soon as the platform has it.
  contact: Deno.env.get("CATALOG_CONTACT"),
  on: Deno.env.get("CATALOG_LOOKUP_ON"),
  signedIn: async (jwt) => {
    const { data, error } = await anon.auth.getUser(jwt);
    return !error && !!data?.user;
  },
  // Run as the caller: null unless the login is active in a shop (20270212).
  shopOf: async (jwt) =>
    await createClient(url, anonKey, { ...options, global: { headers: { Authorization: `Bearer ${jwt}` } } }).rpc("current_tenant_id"),
  begin: async (code, tenantId) => await admin.rpc("catalog_lookup_begin", { p_code: code, p_tenant_id: tenantId }),
  finish: async (code, outcome, item, error) =>
    await admin.rpc("catalog_lookup_finish", { p_code: code, p_outcome: outcome, p_item: item, p_error: error }),
  fetch,
  log: say(console.log),
  logError: say(console.error),
}));
