// Asking Open Food Facts and its sister sites about ONE barcode. Never a search.
//
// Their rules, read 29 Dec 2026:
//   https://openfoodfacts.github.io/openfoodfacts-server/api/
//     v3 is current (v3.6), v2 is deprecated. GET /api/v3.6/product/<code>
//     15 product reads a minute per IP address; over it they answer 503.
//     A User-Agent of the form AppName/Version (ContactEmail) is asked for.
//   https://world.openfoodfacts.org/files/redocly/api-v3.redoc-static.html
//     200 found, 404 unknown, 302 to the sister site that has the product.
//   .../api/tutorials/scanning-cosmetics-pet-food-and-other-products
//     product_type=all lets one site answer for all of them. Not used: it also
//     covers pet food, and one site down would then hide the other two.
// Three sites for each of our 5 new barcodes a minute is their 15.
import { clean, cut, tidySize } from "./naming.ts";
import { categoryKey } from "./categories.ts";

export const SITES = [
  { source: "OFF_FOOD", host: "world.openfoodfacts.org", label: "Open Food Facts" },
  { source: "OFF_BEAUTY", host: "world.openbeautyfacts.org", label: "Open Beauty Facts" },
  { source: "OFF_PRODUCTS", host: "world.openproductsfacts.org", label: "Open Products Facts" },
] as const;
type Site = typeof SITES[number];

const FIELDS = "code,product_name,product_name_en,brands,quantity,categories_tags,image_front_url,last_modified_t";
export const SITE_MS = 4000;
export const TOTAL_MS = 9000;
const MAX_BYTES = 200_000;

export type CatalogItem = {
  source: string;
  name: string;
  brand: string | null;
  pack_size: string | null;
  category_key: string | null;
  source_categories: string[];
  image_source_url: string | null;
  source_url: string;
  licence: string;
  source_modified_at: string | null;
};
export type Asked =
  | { outcome: "FOUND"; item: CatalogItem }
  | { outcome: "MISS" }
  | { outcome: "ERROR"; error: string };

/** One header value whatever the secret holds. */
export const userAgent = (contact: string): string =>
  `bookledger/1.0 (${contact.replace(/[^\x20-\x7e]|[()]/g, "").trim()})`;

async function readCapped(res: Response): Promise<string> {
  const reader = res.body?.getReader();
  if (!reader) return "";
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.length;
    if (size > MAX_BYTES) {
      await reader.cancel();
      throw new Error("reply too big");
    }
    chunks.push(value);
  }
  const all = new Uint8Array(size);
  let at = 0;
  for (const c of chunks) { all.set(c, at); at += c.length; }
  return new TextDecoder().decode(all);
}

/** brands is "A, B" or, since v3.2, may be a list. The first one is the maker. */
const firstBrand = (v: unknown): string | null => {
  const text = Array.isArray(v) ? v[0] : typeof v === "string" ? v.split(",")[0] : "";
  return cut(clean(text), 120) || null;
};

function toItem(site: Site, code: string, p: Record<string, unknown>): CatalogItem | null {
  // No usable name is no answer: the name is what we came for.
  const name = [clean(p.product_name_en), clean(p.product_name)].find((n) => /\p{L}/u.test(n));
  if (!name) return null;
  const tags = Array.isArray(p.categories_tags)
    ? p.categories_tags.filter((t): t is string => typeof t === "string" && t.length <= 100 && t !== "" && clean(t) === t).slice(0, 60)
    : [];
  const image = typeof p.image_front_url === "string" && /^https:\/\/[\x21-\x7e]+$/.test(p.image_front_url) && p.image_front_url.length <= 500
    ? p.image_front_url : null;
  const changed = Number(p.last_modified_t);
  return {
    source: site.source,
    name: cut(name, 300),
    brand: firstBrand(p.brands),
    pack_size: tidySize(p.quantity) || null,
    category_key: categoryKey(tags),
    source_categories: tags,
    image_source_url: image,
    source_url: `https://${site.host}/product/${code}`,
    licence: "ODbL",
    source_modified_at: changed > 0 && changed < 1e11 ? new Date(changed * 1000).toISOString() : null,
  };
}

/** Is their answer about the code we asked for? Leading zeros aside: they pad. */
const sameCode = (asked: string, body: Record<string, any>): boolean => {
  const bare = (c: unknown) => String(c).replace(/^0+/, "");
  const said = [body?.code, body?.product?.code].filter((c) => c !== undefined && c !== null && c !== "");
  return said.length > 0 && said.every((c) => bare(c) === bare(asked));
};

// Why a site gave no answer: "<source>: <reason>", the reason one of timeout,
// refused, redirected, bad_status_NNN, bad_body, wrong_code. Never the text of
// a caught error: that can quote our own headers, and the contact is in one.
type Net = { fetch: typeof fetch; contact: string; siteMs?: number; totalMs?: number };

async function askSite(site: Site, code: string, net: Net, signal: AbortSignal): Promise<Asked> {
  let at: Site = site;
  let url = `https://${site.host}/api/v3.6/product/${code}?fields=${FIELDS}`;
  for (let hop = 0; hop < 2; hop++) {
    const res = await net.fetch(url, {
      headers: { "User-Agent": userAgent(net.contact), Accept: "application/json" },
      redirect: "manual",
      signal,
    });
    if (res.status >= 300 && res.status < 400) {
      await res.body?.cancel();
      const location = res.headers.get("Location") ?? "";
      const to = URL.canParse(location, url) ? new URL(location, url) : null;
      const next = SITES.find((s) => s.host === to?.host);
      if (!to || !next || to.protocol !== "https:" || !to.pathname.startsWith("/api/")) {
        return { outcome: "ERROR", error: `${site.source}: redirected` };
      }
      at = next;
      url = to.href;
      continue;
    }
    if (res.status !== 200 && res.status !== 404) {
      await res.body?.cancel();
      return { outcome: "ERROR", error: `${at.source}: bad_status_${res.status}` };
    }
    let body: Record<string, any>;
    try {
      body = JSON.parse(await readCapped(res));
    } catch (e) {
      if (signal.aborted) throw e;
      return { outcome: "ERROR", error: `${at.source}: bad_body` };
    }
    // Their own words for unknown. Any other 404 (a proxy, a moved address) is a fault.
    if (body?.result?.id === "product_not_found") {
      return body.code && !sameCode(code, body) ? { outcome: "ERROR", error: `${at.source}: wrong_code` } : { outcome: "MISS" };
    }
    if (res.status === 200 && body?.product && typeof body.product === "object") {
      if (!sameCode(code, body)) return { outcome: "ERROR", error: `${at.source}: wrong_code` };
      const item = toItem(at, code, body.product);
      return item ? { outcome: "FOUND", item } : { outcome: "MISS" };
    }
    return { outcome: "ERROR", error: `${at.source}: ${res.status === 200 ? "bad_body" : `bad_status_${res.status}`}` };
  }
  return { outcome: "ERROR", error: `${site.source}: redirected` };
}

/** Food, then Beauty, then Products; the first that knows it. MISS only when
 *  all three said they do not. */
export async function askOff(code: string, net: Net): Promise<Asked> {
  const errors: string[] = [];
  let unknown = 0;
  const total = new AbortController();
  const totalTimer = setTimeout(() => total.abort(), net.totalMs ?? TOTAL_MS);
  try {
    for (const site of SITES) {
      const own = new AbortController();
      const stop = () => own.abort();
      total.signal.addEventListener("abort", stop);
      const timer = setTimeout(stop, net.siteMs ?? SITE_MS);
      let asked: Asked;
      try {
        asked = await askSite(site, code, net, own.signal);
      } catch {
        asked = { outcome: "ERROR", error: `${site.source}: ${own.signal.aborted ? "timeout" : "refused"}` };
      } finally {
        clearTimeout(timer);
        total.signal.removeEventListener("abort", stop);
      }
      if (asked.outcome === "FOUND") return asked;
      if (asked.outcome === "MISS") unknown++;
      else {
        errors.push(asked.error);
        // Over their limit: the sister sites are the same servers. Leave them alone.
        if (/bad_status_(429|503)$/.test(asked.error)) break;
      }
      if (total.signal.aborted) break;
    }
  } finally {
    clearTimeout(totalTimer);
  }
  if (unknown === SITES.length) return { outcome: "MISS" };
  return { outcome: "ERROR", error: errors.join("; ") || "timeout" };
}
