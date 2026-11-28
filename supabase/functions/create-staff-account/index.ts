import { serve } from "https://deno.land/std@0.177.0/http/server.ts";

/**
 * Retired. This function created an auth user and a public.users row with the
 * service role and checked NOTHING about the caller -- not even that there was
 * one -- so anyone holding the public anon key could create a login, with any
 * roles. Nothing in the web or phone app calls it; logins are created by
 * dynamic-service, which checks the Users permission. It now refuses every
 * request. Delete the deployed function once this is rolled out.
 */
const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

serve((req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  return new Response(
    JSON.stringify({ error: "create-staff-account is retired. Create logins from Settings, Users & roles." }),
    { status: 410, headers: { ...corsHeaders, "Content-Type": "application/json" } },
  );
});
