import React from 'react';
import { initials, avatarTone } from '../../../../lib/inventoryView';
import { categoryPicture } from '../../../../lib/categoryPicture';
import { CATEGORY_DRAWING_URI } from '../../../../lib/categoryDrawings';

/**
 * The small square beside an item on the POS list: the product photo, else a
 * category picture, else two letters. One element and no component or state of
 * its own, because the list renders it for thousands of rows; what a product
 * looks like is worked out once and remembered.
 */
const TONES = [
  ['#F4EADC', '#8A5A1F'], ['#E7EFE6', '#3F6B3A'], ['#E8EDF5', '#3E5A86'],
  ['#F3E6E6', '#8A3B3B'], ['#EFEAF4', '#5E4A80'], ['#F1EFE7', '#6B6447'],
];
const TONE_CLASS = [
  'bg-[#F4EADC] text-[#8A5A1F]', 'bg-[#E7EFE6] text-[#3F6B3A]', 'bg-[#E8EDF5] text-[#3E5A86]',
  'bg-[#F3E6E6] text-[#8A3B3B]', 'bg-[#EFEAF4] text-[#5E4A80]', 'bg-[#F1EFE7] text-[#6B6447]',
];
const SIZES = {
  row: 'h-7 w-7 -mb-7 shrink-0 rounded-[7px] text-[10.5px]',
  card: 'h-8 w-8 shrink-0 rounded-lg text-[11.5px]',
};

const looks = new Map();

function lookOf(p) {
  const key = `${p.id}\u0000${p.name}\u0000${p.category}`;
  let look = looks.get(key);
  if (!look) {
    const kind = categoryPicture(p.category, p.name);
    const tone = avatarTone(p.name) - 1;
    look = { kind, tone, letters: kind ? null : initials(p.name) };
    if (looks.size > 20000) looks.clear();
    looks.set(key, look);
  }
  return look;
}

/** What a photo that will not load is replaced with: the same picture or letters, as an image. */
function fallbackSrc({ kind, tone, letters }) {
  if (kind) return CATEGORY_DRAWING_URI[kind];
  const [ground, ink] = TONES[tone];
  const text = letters.replace(/&/g, '&amp;').replace(/</g, '&lt;');
  return `data:image/svg+xml,${encodeURIComponent(`<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 28 28"><rect width="28" height="28" fill="${ground}"/><text x="14" y="18" text-anchor="middle" font-family="sans-serif" font-size="10.5" font-weight="600" fill="${ink}">${text}</text></svg>`)}`;
}

export function itemSquare(p, size, dim = false) {
  const look = lookOf(p);
  // Plain string joins: this runs for every row on every keystroke.
  const picture = look.kind ? ` bg-[#F4F2EE] bg-cover bl-pic-${look.kind}` : '';
  const box = dim ? `${SIZES[size]} opacity-45` : SIZES[size];
  if (p.image) {
    return (
      <img src={p.image} alt="" aria-hidden="true" loading="lazy" decoding="async" data-picture={look.kind || undefined}
        className={`${box} object-cover${picture}`}
        // Once loaded it gets a white ground, so a see-through photo does not show the drawing behind it.
        onLoad={(e) => { if (e.currentTarget.getAttribute('src') === p.image) e.currentTarget.style.background = '#fff'; }}
        // Offline or a deleted file: never a broken picture, and only one retry.
        onError={(e) => { const el = e.currentTarget; if (el.getAttribute('src') === p.image) el.setAttribute('src', fallbackSrc(look)); }} />
    );
  }
  return (
    <span aria-hidden="true" data-picture={look.kind || undefined}
      className={picture ? box + picture : `${box} grid place-items-center font-tight font-semibold tracking-[0.02em] ${TONE_CLASS[look.tone]}`}>
      {look.letters}
    </span>
  );
}
