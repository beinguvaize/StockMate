/**
 * Which category picture a product gets when it has no photo.
 *
 * products.category first. The item name is read only when the category is
 * empty or general ("Grocery"): a shop that typed "Electronics" must not get
 * a fruit for "Apple". The LAST known word wins ("Coconut oil" is oil,
 * "Tea biscuit" is a biscuit). No known word gives null, and the square then
 * shows two letters.
 */
const WORDS = {
  rice: 'rice matta basmati grain grains atta wheat maida rava flour oats ragi poha അരി കുത്തരി പച്ചരി അരിപ്പൊടി മട്ട ഗോതമ്പ് ആട്ട മൈദ റവ അവൽ',
  oil: 'oil oils ghee vanaspati എണ്ണ വെളിച്ചെണ്ണ നല്ലെണ്ണ കടുകെണ്ണ നെയ്യ്',
  sugar: 'sugar salt jaggery പഞ്ചസാര ഉപ്പ് ശർക്കര',
  pulses: 'pulse pulses dal dhal lentil gram chana peas rajma പരിപ്പ് പയർ കടല ഉഴുന്ന്',
  spices: 'spice spices masala chilli turmeric coriander pepper cumin mustard cardamom മുളക് മുളകുപൊടി മഞ്ഞൾ മഞ്ഞൾപ്പൊടി മല്ലി മല്ലിപ്പൊടി കുരുമുളക് ജീരകം കടുക് മസാല ഏലക്ക',
  tea: 'tea coffee ചായ ചായപ്പൊടി കാപ്പി കാപ്പിപ്പൊടി തേയില',
  soap: 'soap detergent dishwash bleach floor_cleaner washing_powder washing_soda cleaning സോപ്പ് സോപ്പുപൊടി',
  care: 'shampoo toothpaste toothbrush cream lotion talc razor hair_oil personal_care cosmetics ഷാംപൂ പേസ്റ്റ്',
  snacks: 'snack snacks biscuit biscuits cookies chips mixture murukku chocolate ബിസ്കറ്റ് ചിപ്സ് മിക്സ്ചർ മുറുക്ക്',
  drinks: 'drink drinks juice soda cola water beverage beverages squash ജ്യൂസ് സോഡ വെള്ളം',
  dairy: 'dairy milk curd butter paneer cheese ice_cream fresh_cream പാൽ തൈര് വെണ്ണ മോര്',
  veg: 'vegetable vegetables onion tomato potato carrot beans cabbage ginger garlic coconut green_chilli പച്ചക്കറി ഉള്ളി സവാള തക്കാളി ഉരുളക്കിഴങ്ങ് തേങ്ങ ഇഞ്ചി പച്ചമുളക്',
  fruit: 'fruit fruits apple banana orange grapes mango papaya lemon പഴം ആപ്പിൾ മാങ്ങ മുന്തിരി ഓറഞ്ച്',
  bakery: 'bakery bread bun cake rusk puffs ബ്രെഡ് ബൺ കേക്ക് റസ്ക്',
  stationery: 'stationery pen pencil notebook eraser പേന പെൻസിൽ നോട്ട്ബുക്ക്',
  other: 'household',
};

// The thing named is something else: "Tomato sauce" is not a vegetable,
// "Rice cooker" is not rice. When one of these comes last, show letters.
const NOT_THIS = new Set('sauce ketchup pickle jam cooker drive bulb charger cable cover mobile phone iphone'.split(' '));

// A category that says nothing about the item.
const GENERAL = new Set('grocery groceries general misc miscellaneous other others provision provisions kirana food foods item items goods loose fmcg all uncategorized uncategorised പലചരക്ക്'.split(' '));

// Older Malayalam keyboards type a chillu as consonant + virama + joiner.
const CHILLU = { 'ന': 'ൻ', 'ണ': 'ൺ', 'ര': 'ർ', 'ല': 'ൽ', 'ള': 'ൾ' };

const tokens = (text) => String(text || '')
  .normalize('NFC')
  .replace(/([നണരലള])\u0D4D\u200D/g, (_, c) => CHILLU[c])
  .toLowerCase()
  .replace(/[^\p{L}\p{M}\p{N}]+/gu, ' ')
  .trim()
  .split(' ')
  .filter(Boolean);

const LATIN = /^[a-z]/;
const ENGLISH = new Map();
const MALAYALAM = new Map();
for (const [kind, list] of Object.entries(WORDS)) {
  for (const word of list.split(' ')) {
    const w = word.replace('_', ' ').normalize('NFC');
    (LATIN.test(w) ? ENGLISH : MALAYALAM).set(w, kind);
  }
}

/** The kind named by the last known word in the text, or null. */
export function matchText(text) {
  const t = tokens(text);
  for (let i = t.length - 1; i >= 0; i -= 1) {
    const word = t[i];
    if (NOT_THIS.has(word)) return null;
    // "250 gram" is a weight, not Bengal gram.
    if (word === 'gram' && /^\d+$/.test(t[i - 1] || '')) continue;
    const pair = i > 0 ? ENGLISH.get(`${t[i - 1]} ${word}`) : undefined;
    if (pair) return pair;
    if (LATIN.test(word)) {
      if (ENGLISH.has(word)) return ENGLISH.get(word);
      continue;
    }
    // Malayalam words join, so read the longest known ending.
    for (let at = 0; at < word.length; at += 1) {
      const kind = MALAYALAM.get(word.slice(at));
      if (kind) return kind;
    }
  }
  return null;
}

const seen = new Map();

/** A key of CATEGORY_DRAWINGS, or null for letters. Remembered, since the list re-renders on every keystroke. */
export function categoryPicture(category, name) {
  const key = `${category || ''}\u0000${name || ''}`;
  let kind = seen.get(key);
  if (kind === undefined) {
    kind = matchText(category);
    if (!kind && tokens(category).every((w) => GENERAL.has(w))) kind = matchText(name);
    if (seen.size > 20000) seen.clear();
    seen.set(key, kind);
  }
  return kind;
}
