// Open Food Facts categories -> the keys of our 16 category pictures
// (src/lib/categoryPicture.js). Names are from their taxonomies/*/categories.txt.
//
// The first rule with a tag on the product wins, so the narrow ones come first:
// a rusk is also "breads", a chocolate also "snacks". A product whose tags are
// in no rule gets no category: the shopkeeper picks it. "Fruits" alone is left
// out on purpose, since jam and dried fruit carry it too.

export const CATEGORY_LABELS: Record<string, string> = {
  rice: "Rice & Flour",
  oil: "Oil",
  sugar: "Sugar & Salt",
  pulses: "Pulses",
  spices: "Spices",
  tea: "Tea & Coffee",
  soap: "Soap & Cleaning",
  care: "Personal Care",
  snacks: "Snacks",
  drinks: "Drinks",
  dairy: "Dairy",
  veg: "Vegetables",
  fruit: "Fruits",
  bakery: "Bakery",
  stationery: "Stationery",
  other: "Household",
};

const RULES: [string, string][] = [
  // Ghee and butter are filed under fats there; a shop keeps them with the milk.
  ["dairy", "ghee clarified-butter butter-fat butters dairies milks milk-powders yogurts cheeses paneer creams ice-creams-and-sorbets ice-creams"],
  ["tea", "teas coffees"],
  ["snacks", "biscuits chocolates confectioneries candies"],
  ["bakery", "rusks breads cakes bakery-products"],
  ["snacks", "chips-and-fries crisps salty-snacks sweet-snacks snacks"],
  ["drinks", "beverages waters sodas juices-and-nectars carbonated-drinks"],
  ["oil", "vegetable-oils olive-oils"],
  ["sugar", "sugars salts jaggery"],
  ["spices", "spices spice-blends"],
  ["pulses", "pulses"],
  ["rice", "rices flours cereal-flours"],
  ["veg", "fresh-vegetables"],
  ["fruit", "fresh-fruits"],
  ["soap", "soaps bar-soap liquid-hand-soap laundry-supplies laundry-detergent dish-detergent-soap bleach household-cleaning-supplies household-cleaning-products"],
  ["care", "toothpastes mouthwash shampoos hair hair-care hair-conditioners shower-gels deodorants shaving razors razor-blades body body-creams face facial-creams suncare makeup perfumes hygiene cosmetics personal-care personal-care-products toothbrushes"],
  ["stationery", "office-supplies pens-pencils pens pencils erasers notebooks-notepads"],
  ["other", "household-supplies"],
];
const RULE_TAGS = RULES.map(([key, tags]) => [key, tags.split(" ").map((t) => `en:${t}`)] as const);

/** A key of CATEGORY_LABELS, or null when nothing fits. */
export function categoryKey(tags: unknown): string | null {
  if (!Array.isArray(tags)) return null;
  const have = new Set(tags);
  for (const [key, wanted] of RULE_TAGS) if (wanted.some((t) => have.has(t))) return key;
  return null;
}
