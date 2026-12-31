/**
 * Which category picture a product gets when it has no photo.
 *
 * A wrong picture is worse than two letters, so matching is strict:
 *  - a typed category counts only when it is a goods category we know, whole;
 *  - the item name is read only when the category is empty, general or mixed,
 *    and only its HEAD word (the last one that is not a size) can match:
 *    "Water bottle" is a bottle, "Maggi masala noodles" are noodles;
 *  - and every word before it must be one we know: "cough mixture",
 *    "dog biscuit" and "Dell notebook" are not what their last word says;
 *  - words that also name other things ("oil", "masala", "apple", "water")
 *    need to stand alone or follow a word from their own list;
 *  - whole words only, in Malayalam too.
 * Anything else gives null, and the square shows two letters.
 */
const words = (text) => new Set(text.split(' '));

// Category names, whole. "Soaps & Detergents" is looked up part by part.
const CATEGORIES = {
  rice: 'rice, grains, atta, flour, flours, rice products, അരി',
  oil: 'oil, oils, edible oil, edible oils, cooking oil, cooking oils, ghee, എണ്ണ',
  sugar: 'sugar, salt, jaggery',
  pulses: 'pulse, pulses, dal, dals, lentil, lentils',
  spices: 'spice, spices, masala, masalas, spice powders, masala powders',
  tea: 'tea, teas, coffee, tea powder, coffee powder',
  soap: 'soap, soaps, detergent, detergents',
  care: 'personal care, cosmetics',
  snacks: 'snack, snacks, biscuit, biscuits, cookies, chocolate, chocolates',
  drinks: 'drinks, beverages, cool drink, cool drinks, cooldrinks, soft drinks, juice, juices',
  dairy: 'dairy, dairy products, milk, milk products, ice cream, ice creams',
  veg: 'vegetable, vegetables, പച്ചക്കറി, പച്ചക്കറികൾ',
  fruit: 'fruit, fruits, പഴങ്ങൾ',
  bakery: 'bakery, bakery items, bread',
  stationery: 'stationery',
  other: 'household, household items',
};

// Head words that mean one thing whatever comes before them.
const HEADS = {
  rice: 'rice matta basmati atta wheat maida rava flour oats ragi poha അരി കുത്തരി പച്ചരി അരിപ്പൊടി മട്ട ഗോതമ്പ് ആട്ട മൈദ റവ അവൽ',
  oil: 'ghee vanaspati വെളിച്ചെണ്ണ നല്ലെണ്ണ കടുകെണ്ണ നെയ്യ്',
  sugar: 'sugar jaggery പഞ്ചസാര ഉപ്പ് ശർക്കര',
  pulses: 'pulses dal dals dhal lentil lentils chana peas rajma ചെറുപയർ വൻപയർ പയർ കടല ഉഴുന്ന്',
  spices: 'turmeric coriander cumin mustard cardamom sambar മുളക് മുളകുപൊടി മഞ്ഞൾ മഞ്ഞൾപ്പൊടി മല്ലി മല്ലിപ്പൊടി കുരുമുളക് ജീരകം കടുക് ഏലക്ക',
  tea: 'tea coffee ചായ ചായപ്പൊടി കാപ്പി കാപ്പിപ്പൊടി തേയില',
  soap: 'soap soaps detergent detergents dishwash സോപ്പ് സോപ്പുപൊടി',
  care: 'shampoo toothpaste toothbrush talc ഷാംപൂ',
  snacks: 'biscuit biscuits cookies mixture murukku chocolate ബിസ്കറ്റ് ചിപ്സ് മിക്സ്ചർ മുറുക്ക്',
  drinks: 'juice cola squash ജ്യൂസ് വെള്ളം',
  dairy: 'curd paneer cheese പാൽ തൈര് വെണ്ണ മോര്',
  veg: 'vegetable vegetables ഉള്ളി സവാള തക്കാളി ഉരുളക്കിഴങ്ങ് തേങ്ങ ഇഞ്ചി പച്ചമുളക് പച്ചക്കറി',
  fruit: 'പഴം നേന്ത്രപ്പഴം പൂവൻപഴം ആപ്പിൾ മാങ്ങ മുന്തിരി ഓറഞ്ച്',
  bakery: 'bread bun cake rusk puffs ബ്രെഡ് ബൺ കേക്ക് റസ്ക്',
  stationery: 'pen pencil notebook eraser പേന പെൻസിൽ നോട്ട്ബുക്ക്',
};

// "Neem cake" is manure, "mineral mixture" cattle feed, "hair bun" and "floor
// shampoo" are not food or hair care: these heads name the thing only alone or
// after a word that is known to go with them.
const CAKE = words('plum fruit sweet butter milk cream chocolate choco vanilla strawberry mango orange pineapple apple banana egg fresh special britannia');
const MIXTURE = words('kerala special sweet salted roasted masala banana potato tapioca');
const BUN = words('butter sweet fruit cream milk coconut chocolate masala egg fresh special');
const SHAMPOO = words('hair baby herbal natural amla almond aloe neem');

// Head words that need to stand alone or follow one of these.
const EDIBLE_OIL = words('coconut sunflower mustard gingelly sesame groundnut palm olive cooking refined vegetable soya soyabean soybean edible');
const PRODUCE = words('big small red green fresh organic country nadan ooty dry tender sambar');
const FRUIT = words('fresh red green ripe organic country small big nendran poovan robusta kerala kashmiri shimla');
const ONLY_AFTER = [
  ['cake', CAKE, 'bakery'],
  ['mixture', MIXTURE, 'snacks'],
  ['bun', BUN, 'bakery'],
  ['shampoo', SHAMPOO, 'care'],
  ['oil', EDIBLE_OIL, 'oil'],
  ['എണ്ണ', words('നല്ല കടുക് തേങ്ങ'), 'oil'],
  ['masala', words('garam sambar chicken meat fish rasam biriyani biryani chana bhaji egg kitchen'), 'spices'],
  ['മസാല', words('മീൻ ഇറച്ചി ചിക്കൻ സാമ്പാർ ഗരം'), 'spices'],
  ['പരിപ്പ്', words('ഉഴുന്ന് തുവര മസൂർ ചെറുപയർ കടല'), 'pulses'],
  ['gram', words('bengal green black horse red'), 'pulses'],
  ['pepper', words('black white'), 'spices'],
  ['chilli', words('red dry kashmiri'), 'spices'],
  ['water', words('mineral drinking packaged coconut'), 'drinks'],
  ...'onion tomato potato carrot cabbage ginger garlic coconut'.split(' ').map((w) => [w, PRODUCE, 'veg']),
  ...'banana apple orange grapes mango papaya lemon'.split(' ').map((w) => [w, FRUIT, 'fruit']),
];

// Head words that mean something else after these.
const NOT_AFTER = [
  ['salt', words('bath epsom'), 'sugar'],
  ['milk', words('coconut body cleansing'), 'dairy'],
  ['butter', words('body peanut shea cocoa'), 'dairy'],
  ['soda', words('baking caustic washing cooking bicarb'), 'drinks'],
  ['സോഡ', words('കാരം അപ്പക്കാരം'), 'drinks'],
  ['beans', words('coffee cocoa vanilla'), 'veg'],
  ['chips', words('wood paint'), 'snacks'],
  ['drink', words('energy health'), 'drinks'],
  ['drinks', words('energy health'), 'drinks'],
];

// Two-word heads.
const PAIRS = {
  dairy: 'ice cream, fresh cream, milk powder',
  soap: 'washing powder, floor cleaner',
  tea: 'tea powder, coffee powder, tea bag, tea bags',
  spices: 'chilli powder, turmeric powder, coriander powder, pepper powder, cumin powder, masala powder, sambar powder',
  care: 'hair oil, talcum powder, tooth paste, tooth brush, ടൂത്ത് പേസ്റ്റ്',
  oil: 'bran oil',
  veg: 'green chilli',
};

// Words that may stand before a head word without changing what the thing is.
// Anything not here (and not a size) means letters.
const QUALIFIERS = words(
  // what kind, how it comes
  'fresh pure premium special quality organic natural herbal original new classic regular instant loose nadan country kerala kashmiri shimla ooty ' +
  'big small long short whole broken raw boiled parboiled double single triple sortex dry tender ripe sweet salted roasted crystal powdered iodised rock ' +
  'red green yellow white black brown ' +
  // rice, pulses, flours
  'matta basmati jaya kuruva ponni jeera jeerakasala kaima biryani biriyani sona masoori puttu appam idli dosa rice wheat ragi corn ' +
  'toor urad moong masoor chana bengal horse ' +
  // oils and spices
  'coconut sunflower mustard gingelly sesame groundnut palm olive refined vegetable soya soyabean soybean edible cooking virgin cold pressed ' +
  'garam sambar chicken meat fish rasam bhaji egg kitchen oil ' +
  // food and drink flavours
  'milk cream butter ghee chocolate choco vanilla strawberry mango orange lemon apple pine grape grapes mixed fruit banana tapioca potato ginger ' +
  'masala tea coffee cardamom marie glucose plum cow toned skimmed full mineral drinking packaged soft dust leaf filter ' +
  // soap and care
  'bath baby neem rose sandal aloe almond amla hair washing laundry floor dish liquid ' +
  // grocery brands
  'tata lux parachute amul milma aashirvaad nirapara eastern brahmins lifebuoy dettol britannia parle sunfeast ' +
  'നാടൻ നല്ല കടുക് തേങ്ങ മീൻ ഇറച്ചി ചിക്കൻ സാമ്പാർ ഗരം ഉഴുന്ന് തുവര മസൂർ ചെറുപയർ കടല മട്ട ചുവന്ന വെള്ള ചെറിയ വലിയ',
);

// A category that says nothing about the item.
const GENERAL = words('grocery groceries general misc miscellaneous other others provision provisions kirana food foods item items goods loose fmcg all uncategorized uncategorised പലചരക്ക്');

// Sizes and packing words after the head: "Matta rice 5 kg pkt".
const SIZE = /^\d+(kg|g|gm|gms|gram|grams|ml|l|ltr|litre|pc|pcs|x)?$/;
const PACKING = words('kg g gm gms ml l ltr litre liter pc pcs pkt pkts packet pack pouch sachet loose mrp rs no nos x');

// Older Malayalam keyboards type a chillu as consonant + virama + joiner.
const CHILLU = { 'ന': 'ൻ', 'ണ': 'ൺ', 'ര': 'ർ', 'ല': 'ൽ', 'ള': 'ൾ' };

const clean = (text) => String(text || '')
  .normalize('NFC')
  .replace(/([നണരലള])\u0D4D\u200D/g, (_, c) => CHILLU[c])
  .toLowerCase();
const tokens = (text) => clean(text).replace(/[^\p{L}\p{M}\p{N}]+/gu, ' ').trim().split(' ').filter(Boolean);

const table = (lists, separator) => {
  const map = new Map();
  for (const [kind, list] of Object.entries(lists)) {
    for (const entry of list.split(separator)) map.set(entry.normalize('NFC'), kind);
  }
  return map;
};
const CATEGORY = table(CATEGORIES, ', ');
const HEAD = table(HEADS, ' ');
const PAIR = table(PAIRS, ', ');
const AFTER = new Map(ONLY_AFTER.map(([w, list, kind]) => [w.normalize('NFC'), { list, kind }]));
const EXCEPT = new Map(NOT_AFTER.map(([w, list, kind]) => [w.normalize('NFC'), { list, kind }]));

/** The kind of the item a name is for, read from its head word, or null. */
export function matchName(name) {
  // Two things in one name ("Cream & Onion") is a flavour or a combo.
  if (/[&+]|\b(and|with)\b/i.test(String(name || ''))) return null;
  const t = tokens(name);
  while (t.length) {
    const last = t[t.length - 1];
    const weight = (last === 'gram' || last === 'grams') && /^\d+$/.test(t[t.length - 2] || '');
    if (!SIZE.test(last) && !PACKING.has(last) && !weight) break;
    t.pop();
  }
  const head = t[t.length - 1];
  const before = t[t.length - 2];
  if (!head) return null;
  const pair = PAIR.get(`${before} ${head}`);
  const known = t.slice(0, pair ? -2 : -1)
    .every((w) => QUALIFIERS.has(w) || SIZE.test(w) || PACKING.has(w));
  if (!known) return null;
  if (pair) return pair;
  const only = AFTER.get(head);
  if (only) return !before || only.list.has(before) ? only.kind : null;
  const except = EXCEPT.get(head);
  if (except) return except.list.has(before) ? null : except.kind;
  return HEAD.get(head) || null;
}

/** The kind a typed category names, or null when the item name has to be read, or false for letters. */
function matchCategory(category) {
  const whole = tokens(category).join(' ');
  if (!whole) return null;
  if (CATEGORY.has(whole)) return CATEGORY.get(whole);
  if (whole.split(' ').every((w) => GENERAL.has(w))) return null;
  const parts = clean(category).split(/&|,|\/|\band\b/).map((p) => tokens(p).join(' ')).filter(Boolean);
  if (!parts.every((p) => CATEGORY.has(p) || GENERAL.has(p))) return false;
  const kinds = new Set(parts.map((p) => CATEGORY.get(p)));
  return kinds.size === 1 ? [...kinds][0] || null : null;
}

const seen = new Map();

/** A picture key from categoryDrawings, or null for letters. Remembered, since the list re-renders on every keystroke. */
export function categoryPicture(category, name) {
  const key = `${category || ''}\u0000${name || ''}`;
  let kind = seen.get(key);
  if (kind === undefined) {
    const typed = matchCategory(category);
    kind = typed === false ? null : typed || matchName(name);
    if (seen.size > 20000) seen.clear();
    seen.set(key, kind);
  }
  return kind;
}
