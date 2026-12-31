// The name we suggest: brand + name + pack size, each once ("Milma Ghee 200 ml").
// The apps put it in the shop's own text style.

const ENTITIES: Record<string, string> = { amp: "&", lt: "<", gt: ">", quot: '"', apos: "'", nbsp: " " };

/** Cut to a length without leaving half an emoji: Postgres refuses the half. */
export const cut = (text: string, max: number): string => text.slice(0, max).replace(/\p{Cs}/gu, "").trim();

/** Plain one-line text the database can store: no HTML, no control or
 *  direction characters, no half of a two-part character ("&#55357;"). */
export function clean(value: unknown): string {
  if (typeof value !== "string") return "";
  return value.slice(0, 2000)
    .replace(/&#(\d{1,6});/g, (_, n) => Number(n) < 0x110000 ? String.fromCodePoint(Number(n)) : " ")
    .replace(/&(amp|lt|gt|quot|apos|nbsp);/gi, (_, n) => ENTITIES[n.toLowerCase()])
    .replace(/<[^<>]*>/g, " ")
    .replace(/[<>]/g, " ")
    // Not the joiners (200C, 200D): Malayalam needs them.
    .replace(/[\p{Cc}\p{Cs}\uFFFD\u00AD\u200B\u200E\u200F\u202A-\u202E\u2060-\u2069\uFEFF\u212E]/gu, " ")
    .replace(/\s+/g, " ")
    .trim();
}

const UNIT = "kgs?|gms?|g|mg|ml|ltrs?|litres?|liters?|cl|l";
const AMOUNT = new RegExp(`(?<![\\d.,\\p{L}])(\\d+(?:[.,]\\d+)?)\\s*(${UNIT})(?![\\p{L}\\d])`, "giu");
const BASE: Record<string, [string, number]> = {
  mg: ["g", 0.001], g: ["g", 1], gm: ["g", 1], gms: ["g", 1], kg: ["g", 1000], kgs: ["g", 1000],
  ml: ["ml", 1], cl: ["ml", 10], l: ["ml", 1000], ltr: ["ml", 1000], ltrs: ["ml", 1000],
  litre: ["ml", 1000], litres: ["ml", 1000], liter: ["ml", 1000], liters: ["ml", 1000],
};
/** "1 kg" and "1000g" are the same amount. */
const amounts = (text: string): string[] =>
  [...text.matchAll(AMOUNT)].map((m) => {
    const [unit, times] = BASE[m[2].toLowerCase()];
    return `${Number((Number(m[1].replace(",", ".")) * times).toFixed(3))}${unit}`;
  });

/** "200ML" -> "200 ml". Text without an amount we know stays as it is. */
export const tidySize = (value: unknown): string =>
  cut(clean(value).replace(AMOUNT, (_, n, u) => `${n} ${u.toLowerCase()}`), 60);

const words = (text: string): string[] =>
  text.normalize("NFKD").replace(/[\u0300-\u036f'’]/g, "").toLowerCase().split(/[^\p{L}\p{M}\p{N}]+/u).filter(Boolean);

/** The brand is in the name: all of it ("Parle-G" in "Parle G Biscuit"), or
 *  its first word opens the name ("Britannia Industries", "Britannia Marie"). */
function hasBrand(name: string, brand: string): boolean {
  const n = words(name);
  const b = words(brand);
  if (b.length === 0) return true;
  const whole = b.join("");
  for (let from = 0; from < n.length; from++) {
    let run = "";
    for (let i = from; i < n.length && run.length < whole.length; i++) run += n[i];
    if (run === whole) return true;
  }
  return b[0].length >= 4 && n[0] === b[0];
}

/** The size is in the name, in the same words or as the same amount. "6 x 50 g"
 *  is not in "Biscuit 50 g", and "200 ml" is not in "1200 ml". */
function hasSize(name: string, size: string): boolean {
  const n = name.toLowerCase();
  const s = size.toLowerCase();
  for (let at = n.indexOf(s); at >= 0; at = n.indexOf(s, at + 1)) {
    if (!/[\d.,]/.test(n[at - 1] ?? "") && !/[\p{L}\d]/u.test(n[at + s.length] ?? "")) return true;
  }
  const single = size.replace(AMOUNT, "") === "" ? amounts(size) : [];
  return single.length === 1 && amounts(name).includes(single[0]);
}

/** "MILMA GHEE" -> "Milma Ghee". Done here, part by part: next to a small "ml"
 *  the capitals would look typed on purpose, and the shop's style keeps those.
 *  A brand of three letters or fewer ("MTR") stays as it is. */
const uncap = (text: string, keepUpTo: number): string =>
  /\p{Ll}/u.test(text.replace(AMOUNT, "")) ? text : text.replace(/\p{Lu}[\p{L}\p{M}'’]*/gu, (w, at) =>
    w.length <= keepUpTo || /\d/.test(text[at - 1] ?? "") ? w : w[0] + w.slice(1).toLowerCase());

export const NAME_MAX = 120;

/** brand + name + size, leaving out a part the name already says. When it is
 *  too long the name gives way, never the size. */
export function displayName(item: { name: string; brand?: string | null; pack_size?: string | null }): string {
  let name = uncap(clean(item.name), 1);
  const brand = uncap(clean(item.brand), 3);
  const size = tidySize(item.pack_size);
  if (brand && !hasBrand(name, brand)) name = `${brand} ${name}`;
  const tail = !size || hasSize(name, size) ? "" : ` ${size}`;
  const room = NAME_MAX - tail.length;
  if (name.length > room) {
    const at = name.slice(0, room + 1).lastIndexOf(" ");
    name = cut(name, at > room / 2 ? at : room);
  }
  return name + tail;
}
