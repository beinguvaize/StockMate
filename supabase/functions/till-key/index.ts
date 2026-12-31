// till-key: see handler.js and docs/till-key-escrow.md. Deployed with JWT
// verification ON. Every database call uses the caller's own JWT through the
// anon key; the service role is not used here at all.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.99.1";
import { handle } from "./handler.js";

const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const client = (authHeader: string) =>
  createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_ANON_KEY")!, {
    global: { headers: { Authorization: authHeader } },
    auth: { persistSession: false, autoRefreshToken: false },
  });

Deno.serve((req) => handle(req, {
  // Read per request: a rotated secret applies as soon as the platform has it.
  env: { current: Deno.env.get("TILL_KEY_WRAP_KEY"), previous: Deno.env.get("TILL_KEY_WRAP_KEY_PREVIOUS") },
  rpc: (authHeader: string) => {
    const db = client(authHeader);
    return (fn: string, args: Record<string, unknown>) => db.rpc(fn, args);
  },
  getUser: async (authHeader: string) => {
    const jwt = authHeader.replace(/^Bearer\s+/, "");
    const { data, error } = await client(authHeader).auth.getUser(jwt);
    return !error && !!data?.user;
  },
  cors,
  log: (event: string, fields: Record<string, unknown>) => console.log(JSON.stringify({ fn: "till-key", event, ...fields })),
}));
