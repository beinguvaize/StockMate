// catalog-lookup: a barcode in, what Open Food Facts calls it out.
//
//   POST { "barcode": "..." }
//   200 { status, code, item? }
//     found         item: display_name, name, brand, pack_size, category_key,
//                   category_label, source_label, source_url
//     not_found     all three sites said they do not know it
//     not_eligible  not a code to look up (our own, a scale label, a book...)
//     try_later     being asked by another shop, or the sites failed
//     limit         enough new barcodes for now
//     off           switched off, or no contact address set
//   400 / 401 / 403 / 405 / 500 { error }
//
// The log says what happened to a barcode, never which shop asked.
import { lookupCode } from "./gtin.ts";
import { askOff, type CatalogItem, SITES } from "./off.ts";
import { displayName } from "./naming.ts";
import { CATEGORY_LABELS } from "./categories.ts";

type Reply<T> = Promise<{ data: T | null; error: { message: string } | null }>;
export type Begin = { status: "hit" | "miss" | "fetch" | "busy" | "limit"; item?: CatalogItem | null; reason?: string };
export type Deps = {
  contact: string | undefined; // CATALOG_CONTACT
  on: string | undefined; // CATALOG_LOOKUP_ON
  signedIn: (jwt: string) => Promise<boolean>;
  shopOf: (jwt: string) => Reply<string>;
  begin: (code: string, tenantId: string) => Reply<Begin>;
  finish: (code: string, outcome: string, item: CatalogItem | null, error: string | null) => Reply<boolean>;
  fetch: typeof fetch;
  siteMs?: number;
  totalMs?: number;
  log: (event: string, fields?: Record<string, unknown>) => void;
  logError: (event: string, fields?: Record<string, unknown>) => void;
};

export const cors = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...cors, "Content-Type": "application/json" } });

const SWITCHED_OFF = /^(off|false|0|no)$/i;

const forApp = (i: CatalogItem) => ({
  display_name: displayName(i),
  name: i.name,
  brand: i.brand,
  pack_size: i.pack_size,
  category_key: i.category_key,
  category_label: (i.category_key && CATEGORY_LABELS[i.category_key]) || null,
  source_label: SITES.find((s) => s.source === i.source)?.label ?? "Open Food Facts",
  source_url: i.source_url,
});

export async function handle(req: Request, deps: Deps): Promise<Response> {
  if (req.method === "OPTIONS") return new Response("ok", { headers: cors });
  if (req.method !== "POST") return json({ error: "method_not_allowed" }, 405);
  try {
    // The platform's own check lets the public anon key through too.
    const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
    if (!jwt || !(await deps.signedIn(jwt))) return json({ error: "not_signed_in" }, 401);
    const shop = await deps.shopOf(jwt);
    if (shop.error) {
      deps.logError("shop_check_failed", { message: shop.error.message });
      return json({ error: "shop_check_failed" }, 500);
    }
    if (!shop.data) return json({ error: "no_active_shop" }, 403);

    const body = await req.json().catch(() => null);
    if (typeof body?.barcode !== "string") return json({ error: "barcode required" }, 400);

    const contact = (deps.contact ?? "").trim();
    if (!contact || SWITCHED_OFF.test((deps.on ?? "").trim())) return json({ status: "off", code: null });

    const code = lookupCode(body.barcode);
    if (!code) return json({ status: "not_eligible", code: null });

    const { data: begun, error } = await deps.begin(code, shop.data);
    if (error || !begun) {
      deps.logError("begin_failed", { code, message: error?.message ?? "no answer" });
      return json({ error: "lookup_failed" }, 500);
    }
    if (begun.status === "hit" && begun.item) return json({ status: "found", code, item: forApp(begun.item) });
    if (begun.status === "miss") return json({ status: "not_found", code });
    if (begun.status !== "fetch") {
      deps.log("not_asked", { code, status: begun.status, reason: begun.reason });
      return json({ status: begun.status === "limit" ? "limit" : "try_later", code });
    }

    const asked = await askOff(code, { fetch: deps.fetch, contact, siteMs: deps.siteMs, totalMs: deps.totalMs });
    const item = asked.outcome === "FOUND" ? asked.item : null;
    const why = asked.outcome === "ERROR" ? asked.error : null;
    deps.log("asked", { code, outcome: asked.outcome, source: item?.source, error: why });

    // A failed write costs the next shop a second look, not this shop its answer.
    const kept = await deps.finish(code, asked.outcome, item, why);
    if (kept.error) deps.logError("finish_failed", { code, outcome: asked.outcome, message: kept.error.message });

    const show = item ?? begun.item; // the old answer when a refresh came to nothing
    if (show) return json({ status: "found", code, item: forApp(show) });
    return json({ status: asked.outcome === "MISS" ? "not_found" : "try_later", code });
  } catch (e) {
    deps.logError("failed", { message: (e as Error)?.message ?? String(e) });
    return json({ error: "lookup_failed" }, 500);
  }
}
