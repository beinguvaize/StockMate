/**
 * The 16 category pictures on the POS item list, drawn for bookledger.
 * One 32 unit grid, one ink line, one amber tone. They ship inside the bundle
 * as CSS backgrounds, so they cost one element a row and need no network.
 * The app's signed-in screens are light only, so the colours are fixed.
 */
const SHAPES = {
  rice: `<path fill="#fff" d="M9.5 11.5h13l3 13.2a2.4 2.4 0 0 1-2.4 2.8H8.900a2.400 2.400 0 0 1-2.400-2.800z"/><path fill='#F5B656' d="M10 4.500h12l-2 7h-8z"/><path d="M12.500 19.500l1.500-2.200M18 18.500l1.500-2.200M15 23.500l1.500-2.200M20 23.500l1.200-2"/>`,
  oil: `<path fill="#fff" d="M13 8.500h6l3.500 4.500v12.500a2 2 0 0 1-2 2h-9a2 2 0 0 1-2-2V13z"/><path fill='#F5B656' d="M9.500 17h13v8.500a2 2 0 0 1-2 2h-9a2 2 0 0 1-2-2z"/><path fill='#F5B656' d="M13 4.500h6v4h-6z"/>`,
  sugar: `<path fill='#F5B656' d="M11 5.500h10v9.500H11z"/><path fill="#fff" d="M5.500 16.500h10V27h-10zM16.500 16.500h10V27h-10z"/>`,
  pulses: `<g fill="#fff"><circle cx="11" cy="13" r="3"/><circle cx="21" cy="13" r="3"/><circle cx="16" cy="9" r="3"/><circle cx="16" cy="14" r="3"/></g><path fill='#F5B656' d="M4.500 16h23a11.500 11.500 0 0 1-23 0z"/>`,
  spices: `<path fill='#F5B656' d="M8 9.500c4-2 7.500 0 7.800 3.500.4 5.500 4 9.500 11.200 11-9 4.500-20-2.500-19-14.500z"/><path d="M11.500 8.500c0-2.500 1.300-4 3.500-4.500"/>`,
  tea: `<path fill='#F5B656' d="M6 13.500h16v7a6 6 0 0 1-6 6h-4a6 6 0 0 1-6-6z"/><path d="M22 15.500h2a3 3 0 0 1 0 6.500h-2.300M11 9.500c-1.200-1.800 1.200-2.700 0-4.500M17 9.500c-1.200-1.800 1.200-2.700 0-4.500"/>`,
  soap: `<rect fill='#F5B656' x="4.500" y="15" width="23" height="12" rx="4.500"/><rect fill="#fff" x="9" y="18.500" width="14" height="5" rx="2.500"/><circle fill="#fff" cx="12" cy="9" r="3"/><circle fill="#fff" cx="20" cy="7.500" r="2.200"/>`,
  care: `<path fill='#F5B656' d="M9 14.500h14V25a2.500 2.500 0 0 1-2.500 2.500h-9A2.500 2.500 0 0 1 9 25z"/><path fill="#fff" d="M12.500 10h7v4.500h-7zM12.500 19h7v4h-7z"/><path d="M16 10V5h-5.500v2"/>`,
  snacks: `<circle fill='#F5B656' cx="16" cy="16" r="11.500"/><path d="M11.500 11.500h.01M20.500 11.500h.01M16 16h.01M11.500 20.500h.01M20.500 20.500h.01M16 8.800h.01M16 23.200h.01" stroke-width="2.600"/>`,
  drinks: `<path fill="#fff" d="M8 10h16l-1.800 17.500H9.800z"/><path fill='#F5B656' d="M8.700 16h14.600l-1.200 11.500H9.900z"/><path d="M16 16l2-11.500h4"/>`,
  dairy: `<path fill="#fff" d="M12 5h8l3.500 7.500v15h-15v-15z"/><path fill='#F5B656' d="M8.500 17.500h15v5.500h-15z"/><path d="M8.500 12.500h15"/>`,
  veg: `<path fill='#F5B656' d="M9.500 14.500c2-4 6-4.500 8-2.500s1.500 6-2.500 8L5 27z"/><path fill="#fff" d="M17.500 12c-1.500-4 0-6.500 2.500-7.500 1 2.500 1 4-.3 6 2-1.400 4.300-1.500 6.800 0-1.500 2.500-4.800 4-9 1.500z"/><path d="M10 18.500l2 2"/>`,
  fruit: `<path fill='#F5B656' d="M16 11c-3-2.500-10-1.500-10 6 0 5.500 3.500 10.500 6.500 10.500 1.500 0 2-.8 3.500-.8s2 .8 3.500.8c3 0 6.500-5 6.500-10.500 0-7.500-7-8.500-10-6z"/><path d="M16 11c0-3 .8-5 3.500-6.500"/>`,
  bakery: `<path fill='#F5B656' d="M7 14.500c-4-1.500-2.500-8 3-8h12c5.500 0 7 6.500 3 8V25a1.500 1.500 0 0 1-1.500 1.500h-15A1.500 1.500 0 0 1 7 25z"/><path d="M13 13v5M19 13v5"/>`,
  stationery: `<path fill="#fff" d="M6.500 5h14v22.500h-14z"/><path d="M10 10.500h7M10 15h5"/><path fill='#F5B656' d="M25.500 9.500l3 2.200-9 12.300-4 2 .8-4.200z"/>`,
  other: `<path d="M10.500 13.500L14 5M21.500 13.500L18 5"/><path fill='#F5B656' d="M4.500 13.500h23L25 27H7z"/><path d="M12.500 18v4.500M19.500 18v4.500"/>`,
};

// The ground is the warm tile under every picture.
const svg = (shapes) => `<svg xmlns="http://www.w3.org/2000/svg" viewBox="-3 -3 38 38" fill="none" stroke="#2E343B" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">${shapes}</svg>`;

/** key -> the drawing as an image address. */
export const CATEGORY_DRAWING_URI = Object.fromEntries(
  Object.entries(SHAPES).map(([key, shapes]) => [key, `data:image/svg+xml,${encodeURIComponent(svg(shapes))}`]),
);

/** One rule per picture, so a long list carries a class per row and not the drawing itself. */
export const CATEGORY_CSS = Object.entries(CATEGORY_DRAWING_URI)
  .map(([key, uri]) => `.bl-pic-${key}{background-image:url("${uri}")}`)
  .join('\n');

if (typeof document !== 'undefined' && document.head) {
  const style = document.createElement('style');
  style.textContent = CATEGORY_CSS;
  document.head.appendChild(style);
}
