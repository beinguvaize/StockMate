import { serve } from "https://deno.land/std@0.177.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2";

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

    // Get the caller's identity
    const authHeader = req.headers.get("Authorization")!;
    const { data: { user }, error: authError } = await supabaseAdmin.auth.getUser(
      authHeader.replace("Bearer ", "")
    );

    if (authError || !user) {
      throw new Error("Unauthorized");
    }

    const {
      businessName,
      // STARTER was the default here long after it stopped being a plan we
      // sell, which is how the one legacy STARTER tenant got written. FREE is
      // the bottom of the current ladder.
      plan = "FREE",
      businessType = "RETAIL",
      // What a shop sells (20270312). An older setup screen does not send it.
      sells = null,
      phone = "",
      address = "",
      // The five parts setup asked for (line1, area, landmark, city, pin).
      // Stored beside the joined line when the database has the columns
      // (20261206); the database derives `address` from them.
      addressParts = null,
      state = "",
      stateCode = "",
    } = await req.json();

    if (!businessName) {
      throw new Error("Business name is required");
    }

    // Both are printed on every GST invoice, so they are captured at signup
    // rather than left to a Settings page most tenants never open: of the
    // first twelve, three had an address and three had a phone.
    //
    // Deliberately NOT normalised through toE164: that rejects anything but a
    // mobile, and a shop's landline is a perfectly good number to print on an
    // invoice. Store what they typed, minus obvious padding.
    const bizPhone = String(phone || "").trim().slice(0, 20);
    const bizAddress = String(address || "").trim().slice(0, 500);

    // The state decides CGST+SGST versus IGST, and calculateGST falls back to
    // intra-state whenever the seller's state is blank — so a missing state
    // silently taxes every interstate sale as if it were local. The client
    // sends the name it showed and the code it derived; the code is kept to
    // two digits and never invented here.
    const bizState = String(state || "").trim().slice(0, 60);
    const bizStateCode = /^\d{2}$/.test(String(stateCode || "").trim())
      ? String(stateCode).trim()
      : null;

    // Parts: strings only, each capped. An empty part is no part. Nothing is
    // invented here; the database checks them and derives the line.
    const part = (v: unknown, max: number) => {
      const t = String(v ?? "").replace(/\s+/g, " ").trim().slice(0, max);
      return t || null;
    };
    const parts = addressParts && typeof addressParts === "object"
      ? {
          address_line1: part((addressParts as Record<string, unknown>).line1, 200),
          address_area: part((addressParts as Record<string, unknown>).area, 120),
          address_landmark: part((addressParts as Record<string, unknown>).landmark, 120),
          address_city: part((addressParts as Record<string, unknown>).city, 80),
          address_pin: part(String((addressParts as Record<string, unknown>).pin ?? "").replace(/\s/g, ""), 12),
        }
      : null;
    const hasParts = !!parts && Object.values(parts).some(Boolean);

    // Kind of business (20270312). Restaurant and Services are not open to new
    // shops yet: refused here, before anything is written. A missing or
    // unknown type is a shop, as before.
    const askedType = String(businessType ?? "").trim().toUpperCase();
    if (askedType === "RESTAURANT" || askedType === "SERVICES") {
      const name = askedType === "RESTAURANT" ? "Restaurant" : "Services";
      throw new Error(`${name} is coming soon. Choose Shop or Van / wholesale for now.`);
    }
    const business_type = askedType === "WHOLESALE" ? "WHOLESALE" : "RETAIL";
    // What a shop sells. Not sent or not known: not chosen.
    const SELLS = ["grocery", "hardware", "stationery", "bakery", "vegetables_fish", "mobile", "parts", "other"];
    const askedSells = String(sells ?? "").trim().toLowerCase();
    const shopSells = business_type === "RETAIL" && SELLS.includes(askedSells) ? askedSells : null;

    // 1. Generate Slug
    let slug = businessName
      .toLowerCase()
      .trim()
      .replace(/[^\w\s-]/g, "")
      .replace(/[\s_-]+/g, "-")
      .replace(/^-+|-+$/g, "");

    // Check for slug uniqueness
    const { data: existingTenant } = await supabaseAdmin
      .from("tenants")
      .select("slug")
      .eq("slug", slug)
      .single();

    if (existingTenant) {
      slug = `${slug}-${Math.floor(1000 + Math.random() * 9000)}`;
    }

    // 2. Create Tenant
    const { data: tenant, error: tenantError } = await supabaseAdmin
      .from("tenants")
      .insert({
        name: businessName,
        slug: slug,
        plan: plan,
        business_type: business_type,
        // Named only when chosen, so a database without the column still works.
        ...(shopSells ? { sells: shopSells } : {}),
        status: 'TRIAL',
        // Must stay equal to TRIAL_DAYS in src/lib/tenancy.js: this line is
        // what actually grants the trial, and the constant only describes it
        // to the rest of the app.
        trial_end_date: new Date(Date.now() + 60 * 24 * 60 * 60 * 1000).toISOString(),
        owner_id: user.id,
      })
      .select()
      .single();

    // A database without 20270312: no "sells" column (PGRST204), or Van /
    // wholesale not in the rule (23514). Said in plain words; no shop was made.
    const kindMissing = shopSells ? tenantError?.code === "PGRST204" : business_type === "WHOLESALE" && tenantError?.code === "23514";
    if (kindMissing) {
      console.warn("[create-tenant] kind of business not stored:", tenantError?.code, tenantError?.message);
      throw new Error(shopSells
        ? "What you sell cannot be saved yet. Go back and press Skip. You can choose it later in Settings."
        : "Van / wholesale is not available yet. Choose Shop for now.");
    }
    if (tenantError) throw tenantError;

    // 3. Upsert User Profile with tenant_id
    // Use upsert so it works even when public.users row doesn't exist yet
    // (e.g. after a DB wipe that cleared public.users but kept auth.users)
    const { error: profileError } = await supabaseAdmin
      .from("users")
      .upsert({
        id: user.id,
        email: user.email,
        tenant_id: tenant.id,
        roles: ["OWNER", "STAFF"],
        name: user.user_metadata?.full_name || user.email?.split('@')[0] || 'Owner',
      }, { onConflict: 'id' });

    if (profileError) throw profileError;

    // 4. Initialize Business Profile
    const bizRow = {
      id: crypto.randomUUID(), // Assuming text ID for profiles in this project
      name: businessName,
      tenant_id: tenant.id,
      invoice_prefix: "INV",
      invoice_counter: 1,
      phone: bizPhone || null,
      address: bizAddress || null,
      state: bizState || null,
      state_code: bizStateCode,
      // New shops start on the new Modern invoice. Same value as
      // DEFAULT_INVOICE_TEMPLATE in src/lib/printSettings.js; existing shops
      // with no saved design keep LEGACY_INVOICE_TEMPLATE ('classic').
      print_settings: { invoiceTemplate: "model-modern" },
    };
    let { error: bizError } = await supabaseAdmin
      .from("business_profile")
      .insert(hasParts ? { ...bizRow, ...parts } : bizRow);

    // A database without the part columns (before 20261206) answers
    // PGRST204 "column not found"; one with them refuses parts it cannot
    // print (23514, e.g. a short PIN from an older setup screen). Either way
    // the joined line is already in bizRow, so the shop is created exactly as
    // before, without the parts, and Settings asks for them later. The reason
    // is logged, not swallowed.
    if (bizError && hasParts && (bizError.code === "PGRST204" || bizError.code === "23514")) {
      console.warn("[create-tenant] address parts not stored, line only:", bizError.code, bizError.message);
      ({ error: bizError } = await supabaseAdmin.from("business_profile").insert(bizRow));
    }

    if (bizError) throw bizError;

    // 5. Initialize Settings
    const { error: settingsError } = await supabaseAdmin
      .from("settings")
      .insert([
        { tenant_id: tenant.id, key: "theme", value: { mode: "dark" } },
        { tenant_id: tenant.id, key: "notifications", value: { email: true } }
      ]);

    if (settingsError) throw settingsError;


    return new Response(
      JSON.stringify(tenant),
      { status: 200, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );

  } catch (err) {
    return new Response(
      JSON.stringify({ error: (err as Error).message }),
      { status: 400, headers: { ...corsHeaders, "Content-Type": "application/json" } }
    );
  }
});
