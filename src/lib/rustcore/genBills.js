/**
 * Tests only (imported by *.test.js, never by the app): the seeded bill
 * generator from sameAnswer.test.js (stage 1 and stage 2 shapes), shared with
 * the stage 3a drive tests so both run over the same kinds of bills.
 */
export function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
export const pick = (r, xs) => xs[Math.floor(r() * xs.length)];
export const int = (r, lo, hi) => lo + Math.floor(r() * (hi - lo + 1));

export const RATES = [0, 5, 12, 18, 28];
export const MODES = ['INCLUSIVE', 'EXCLUSIVE', 'NONE'];

export function genPrice(r) {
  switch (int(r, 0, 9)) {
    case 0: return int(r, 1, 9) / 100;
    case 1: return int(r, 1, 99999) / 1000;
    case 2: return int(r, 1, 999999) / 10000;
    case 3: return int(r, 1, 999) + 0.005 * pick(r, [1, 3, 9, 99]);
    case 4: return int(r, 1000, 9999999) / 100;
    default: return int(r, 100, 99999) / 100;
  }
}
export function genQty(r) {
  switch (int(r, 0, 5)) {
    case 0: return int(r, 1, 999) / 1000;
    case 1: return int(r, 1, 9999) / 1000;
    case 2: return int(r, 1, 99) / 10;
    default: return int(r, 1, 24);
  }
}
export function genDiscount(r, cart) {
  const goods = cart.reduce((a, i) => a + i.price * i.quantity, 0);
  switch (int(r, 0, 7)) {
    case 0: case 1: return '';
    case 2: return String(int(r, 1, 99) / 100);
    case 3: return String(int(r, 1, 50000) / 100);
    case 4: return (goods * (int(r, 1, 99) / 100)).toFixed(2);
    case 5: return String(Math.round(goods * 100 + int(r, 0, 500)) / 100);
    case 6: return String(int(r, 1, 9999) / 1000);
    default: return String(int(r, 1, 999));
  }
}
export function genBill(r) {
  const n = pick(r, [1, 1, 2, 2, 3, 4, 5, 8]);
  const cart = Array.from({ length: n }, () => ({ price: genPrice(r), quantity: genQty(r), taxRate: pick(r, RATES) }));
  return { cart, taxMode: pick(r, MODES), discount: genDiscount(r, cart) };
}
export function genStage2(r) {
  const n = pick(r, [1, 2, 3, 5]);
  const cart = Array.from({ length: n }, () => {
    if (r() < 0.6) {
      const conv = pick(r, [2, 3, 6, 7, 9, 12, 24, 30]);
      const packPrice = pick(r, [int(r, 10, 9999), int(r, 1000, 99999) / 100]);
      return { price: packPrice / conv, quantity: int(r, 1, 5) * conv, taxRate: pick(r, RATES) };
    }
    return { price: genPrice(r), quantity: genQty(r), taxRate: pick(r, RATES) };
  });
  const deliveryFee = pick(r, [0, 0, int(r, 10, 99), int(r, 100, 9999) / 100]);
  const serviceChargePct = pick(r, [0, 0, 5, 7.5, 10, 12.5]);
  return { cart, taxMode: pick(r, MODES), discount: genDiscount(r, cart), deliveryFee, serviceChargePct };
}
