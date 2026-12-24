import { serve } from "https://deno.land/std@0.177.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";
import { afterProfileError, ALREADY_REGISTERED_TEXT, isAlreadyRegistered, LOGIN_IN_PROGRESS_TEXT, needsSeatCheck, unfinishedLoginAction } from "../_shared/loginCreate.ts";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
};

serve(async (req) => {
  if (req.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }

  try {
    const supabaseAdmin = createClient(
      Deno.env.get("SUPABASE_URL") ?? "",
      Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") ?? "",
      { auth: { persistSession: false } }
    );

    // No usable token (missing header, or the bare anon key) -> 401, never a
    // service-role write.
    const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "").trim();
    const unauthorized = () => new Response(
      JSON.stringify({ error: "Unauthorized" }),
      { status: 401, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
    if (!token) return unauthorized();
    const { data: { user: caller }, error: callerError } = await supabaseAdmin.auth.getUser(token);

    if (callerError || !caller) return unauthorized();

    const { data: adminProfile } = await supabaseAdmin
      .from("users")
      .select("tenant_id, roles, permissions, status, deleted_at")
      .eq("id", caller.id)
      .single();

    // Production v14 fell back to the REQUESTED tenant_id when the caller had
    // no public.users row or no tenant, so any auth user could write a login
    // (any roles) into any shop. No row, or no tenant, is refused here; only
    // a platform admin may name a tenant.
    if (!adminProfile) {
      return new Response(
        JSON.stringify({ error: "Your login has no profile in this shop." }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }
    // A login that is off or removed does nothing here, whatever its role: an
    // owner and a platform admin too. Same rule as the database (20270212):
    // deleted_at set, or status INACTIVE in any case or spacing.
    if (adminProfile.deleted_at
      || String(adminProfile.status ?? "").replace(/\s/g, "").toUpperCase() === "INACTIVE") {
      return new Response(
        JSON.stringify({ error: "This login is switched off." }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }
    if (!adminProfile.tenant_id && !(adminProfile.roles || []).includes('GLOBAL_ADMIN')) {
      return new Response(
        JSON.stringify({ error: "Your login does not belong to a shop." }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    const { email, password, name, roles, permissions, tenant_id: requestedTenantId } = await req.json();

    // Who may create a login: the owner, a platform admin, or a login whose
    // own public.users row switches Users edit on -- the same rule as
    // public.can_manage_users() and the web (src/lib/userPermissions.js).
    // This function writes with the service role, so RLS does not stop it;
    // before this check ANY signed-in member could create a login, even an
    // owner. Read from public.users, never from user_metadata.
    const callerRoles: string[] = adminProfile.roles || [];
    const isGlobalAdmin = callerRoles.includes('GLOBAL_ADMIN');
    const isOwner = isGlobalAdmin || callerRoles.includes('OWNER');
    const usersEdit = adminProfile.permissions?.users?.edit === true
      && !adminProfile.deleted_at
      && (adminProfile.status ?? 'ACTIVE') === 'ACTIVE';
    if (!isOwner && !usersEdit) {
      return new Response(
        JSON.stringify({ error: "Your login does not have the Users permission. Ask the owner." }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }
    const requestedRoles: string[] = Array.isArray(roles) ? roles : [];
    if (requestedRoles.includes('GLOBAL_ADMIN') && !isGlobalAdmin) {
      return new Response(
        JSON.stringify({ error: "A platform admin is not created from here." }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }
    if (requestedRoles.includes('OWNER') && !isOwner) {
      return new Response(
        JSON.stringify({ error: "Only the owner can create another owner." }),
        { status: 403, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // Determine target tenant: Default to caller's tenant, but allow override if GLOBAL_ADMIN
    let targetTenantId = adminProfile.tenant_id;
    
    if (isGlobalAdmin && requestedTenantId) {
      targetTenantId = requestedTenantId;
    }
    if (!targetTenantId) {
      return new Response(
        JSON.stringify({ error: "Cannot determine target tenant." }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    if (!email || !password || !name) {
      return new Response(
        JSON.stringify({ error: "email, password, and name are required" }),
        { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // Step 0: the plan's login cap (20270207). Asked BEFORE the auth user is
    // made, so a refused login leaves no orphan account. The users trigger
    // checks again (the real guard); this only avoids the orphan. A platform
    // admin making a GLOBAL_ADMIN login takes no seat, so is not asked.
    if (needsSeatCheck(isGlobalAdmin, requestedRoles)) {
      const { data: seat, error: seatError } = await supabaseAdmin.rpc("plan_seat_status", { p_tenant: targetTenantId });
      if (seatError) {
        console.error("plan_seat_status failed:", seatError);
        return new Response(
          JSON.stringify({ error: `Could not check the plan's login limit: ${seatError.message}` }),
          { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      if (seat?.full) {
        const plan = String(seat.plan || "").toLowerCase().replace(/^./, (c: string) => c.toUpperCase());
        return new Response(
          JSON.stringify({
            error: `PLAN_USER_LIMIT: the ${plan} plan allows ${seat.users_limit} login${seat.users_limit === 1 ? "" : "s"}, and this shop has ${seat.users_active}. Upgrade the plan, or switch off a login first.`,
            code: "PLAN-02",
          }),
          { status: 409, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
    }

    // Step 1: Create auth user with admin API. APP metadata (only the service
    // role can write it) marks the login as made by us for this shop until
    // its profile is written; user metadata is never trusted for a decision.
    const createLogin = () => supabaseAdmin.auth.admin.createUser({
      email,
      password,
      email_confirm: true,
      user_metadata: { name, roles, permissions, tenant_id: targetTenantId },
      app_metadata: { pending_login_tenant: targetTenantId },
    });
    let { data: authData, error: authError } = await createLogin();

    if (authError) {
      // A retry after a login this function left half-made (auth user kept,
      // no profile, see below) lands here as "already registered". Recover
      // ONLY that case, proven from facts a person cannot set themselves:
      // no profile row in any shop, our APP-metadata marker naming this same
      // shop, and never signed in. Recovery DELETES the old auth user and
      // makes it again, so no earlier session can survive.
      if (!isAlreadyRegistered(authError.message)) {
        return new Response(
          JSON.stringify({ error: authError.message }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      const { data: found, error: findError } = await supabaseAdmin.rpc("auth_login_by_email", { p_email: email });
      if (findError) {
        console.error("auth_login_by_email failed:", findError);
        return new Response(
          JSON.stringify({ error: `${authError.message} (could not check whether it was left unfinished: ${findError.message})` }),
          { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      const action = unfinishedLoginAction(found, targetTenantId);
      if (action === "wait") {
        return new Response(
          JSON.stringify({ error: LOGIN_IN_PROGRESS_TEXT }),
          { status: 409, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      if (action !== "recreate") {
        return new Response(
          JSON.stringify({ error: ALREADY_REGISTERED_TEXT }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      const { error: delError } = await supabaseAdmin.auth.admin.deleteUser(found.id);
      if (delError) {
        console.error("Could not remove the unfinished login:", delError);
        return new Response(
          JSON.stringify({ error: `A login for this email was left unfinished earlier and could not be removed: ${delError.message}`, orphan_auth_user: found.id }),
          { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      console.log("Removed a login left without a profile; making it again:", found.id);
      ({ data: authData, error: authError } = await createLogin());
      if (authError) {
        return new Response(
          JSON.stringify({ error: authError.message }),
          { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
    }
    const userId: string = authData.user!.id;

    // Step 2: Upsert into public.users. (Production v14 writes only this
    // table; the old public.profiles write is not part of the live function.)
    const { error: profileError } = await supabaseAdmin.from("users").upsert({
      id: userId,
      email,
      name,
      roles: roles || ["STAFF"],
      permissions: permissions || {},
      status: "ACTIVE",
      tenant_id: targetTenantId
    }, { onConflict: "id" });

    if (profileError) {
      // Never report success for a login with no profile: it cannot sign in
      // to the shop. But never delete the auth user unless the profile is
      // PROVEN absent: a dropped connection may hide a write that landed
      // (this is also where the users trigger's PLAN_USER_LIMIT arrives, on a
      // race; that is a proven refusal).
      console.error("Profile save error:", profileError);
      const next = await afterProfileError(profileError, async () => {
        const { data, error } = await supabaseAdmin.from("users").select("id").eq("id", userId).maybeSingle();
        return { found: !!data, error };
      });
      if (next === "success") {
        console.error("Profile write reported an error but the row is there; treating the login as created:", userId);
        return new Response(
          JSON.stringify({ id: userId, email, name, roles, permissions, tenant_id: targetTenantId }),
          { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
        );
      }
      let undoError: unknown = null;
      if (next === "delete_auth") {
        const { error } = await supabaseAdmin.auth.admin.deleteUser(userId);
        undoError = error;
        if (undoError) console.error("Could not remove the auth user after the profile failed:", undoError);
      } else {
        console.error("Could not tell whether the profile was saved; the auth user is kept:", userId);
      }
      const isLimit = String(profileError.message || "").includes("PLAN_USER_LIMIT");
      return new Response(
        JSON.stringify({
          error: next === "keep"
            ? `The login may not have been finished: ${profileError.message || "the connection dropped"}. Check the users list before trying again.`
            : profileError.message,
          ...(isLimit ? { code: "PLAN-02" } : {}),
          ...(next === "keep" || undoError ? { orphan_auth_user: userId } : {}),
        }),
        { status: isLimit ? 409 : 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
      );
    }

    // The login is finished: drop the "made by us, unfinished" marker.
    // Failing to clear it is harmless (recovery also needs NO profile row),
    // so it is logged, not reported as a failure.
    const { error: markError } = await supabaseAdmin.auth.admin.updateUserById(userId, {
      app_metadata: { pending_login_tenant: null },
    });
    if (markError) console.error("Could not clear the pending-login marker:", userId, markError);

    return new Response(
      JSON.stringify({ id: userId, email, name, roles, permissions, tenant_id: targetTenantId }),
      { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );

  } catch (err: any) {
    return new Response(
      JSON.stringify({ error: err.message }),
      { status: 500, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});
