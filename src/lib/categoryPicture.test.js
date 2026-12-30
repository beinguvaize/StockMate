import { describe, it, expect } from 'vitest';
import { categoryPicture } from './categoryPicture';
import { CATEGORY_CSS } from './categoryDrawings';

// [products.category, product name, picture]. null means two letters.
const SHEET = [
  ['', 'Matta rice 5 kg', 'rice'], ['', 'മട്ട അരി 10 kg', 'rice'], ['Grocery', 'Coconut oil 1 L', 'oil'], ['', 'വെളിച്ചെണ്ണ 500 ml', 'oil'],
  ['Grocery', 'Sugar loose', 'sugar'], ['', 'പഞ്ചസാര', 'sugar'], ['Pulses', 'Toor 1 kg', 'pulses'], ['', 'ചെറുപയർ 500 g', 'pulses'],
  ['', 'Chilli powder 100 g', 'spices'], ['', 'മഞ്ഞൾപ്പൊടി', 'spices'], ['', 'ചായപ്പൊടി 250 g', 'tea'], ['', 'Tea biscuit', 'snacks'],
  ['', 'Washing powder 1 kg', 'soap'], ['', 'സോപ്പ് 100 g', 'soap'], ['', 'Toothpaste 80 g', 'care'], ['', 'പാൽ 500 ml', 'dairy'],
  ['', 'സവാള', 'veg'], ['', 'നേന്ത്രപ്പഴം', 'fruit'], ['Bakery', 'Butter bun', 'bakery'], ['', 'LED bulb 9 W', null],
];

const KERALA = [
  ['', 'ഉഴുന്ന് പരിപ്പ് 1 kg', 'pulses'], ['', 'കുരുമുളക് 50 g', 'spices'], ['', 'പച്ചമുളക്', 'veg'], ['', 'അരിപ്പൊടി 1 kg', 'rice'],
  ['', 'നല്ലെണ്ണ', 'oil'], ['', 'ശർക്കര', 'sugar'], ['', 'പയര്‍', 'pulses'], ['', 'Ghee 200 ml', 'oil'],
  ['Provisions', 'Puttu flour 1 kg', 'rice'], ['', 'Hair oil 100 ml', 'care'], ['', 'Ice cream vanilla', 'dairy'], ['', 'Tea powder 250 gram', 'tea'],
  ['', 'Green gram 500 g', 'pulses'], ['', 'Coconut', 'veg'], ['', 'Lemon soda', 'drinks'], ['', 'Banana chips', 'snacks'],
  ['', 'Tomato sauce 200 g', null], ['', 'Rice cooker', null], ['', 'Coir door mat', null], ['', 'Matchbox', null],
  ['Electronics', 'Apple', null], ['Dairy', 'Amul 500 ml', 'dairy'], ['Household', 'Bucket', 'other'], ['General', 'Umbrella', null],
  ['', '', null], [undefined, undefined, null], ['Grocery', '', null],
];

describe('which picture a product gets', () => {
  it.each([...SHEET, ...KERALA])('%s / %s -> %s', (category, name, picture) => {
    expect(categoryPicture(category, name)).toBe(picture);
  });

  it('has a drawing for every picture it can name', () => {
    const kinds = new Set([...SHEET, ...KERALA].map((c) => c[2]).filter(Boolean));
    for (const k of kinds) expect(CATEGORY_CSS).toContain(`.bl-pic-${k}{background-image:url("data:image/svg+xml,`);
    expect(CATEGORY_CSS.split('\n')).toHaveLength(16);
  });
});
