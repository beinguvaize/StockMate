// account-deletion: see handler.ts. Deployed with --no-verify-jwt: the public
// page has no login, and the mail job is checked by its own key.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.99.1";
import { handle } from "./handler.ts";

const admin = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
  auth: { persistSession: false, autoRefreshToken: false },
});

Deno.serve((req) => handle(req, {
  env: (k) => Deno.env.get(k),
  rpc: async (fn, args) => await admin.rpc(fn, args),
  fetch: (...a) => fetch(...a),
  // @ts-ignore EdgeRuntime is provided by the Supabase runtime (as in drive-backup)
  background: (p) => EdgeRuntime.waitUntil(p),
  log: (event, fields = {}) => console.log(JSON.stringify({ fn: "account-deletion", event, ...fields })),
}));
