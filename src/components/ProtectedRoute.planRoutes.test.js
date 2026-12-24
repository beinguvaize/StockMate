// Every app page that belongs to a plan module is gated by THAT module.
// A route left out of ProtectedRoute's moduleMap (or mapped to another
// module) opens by URL on a plan that does not include it.
import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';
import { PLANS } from '../lib/tenancy';

const here = dirname(fileURLToPath(import.meta.url));
const app = readFileSync(join(here, '../App.jsx'), 'utf8');
const guard = readFileSync(join(here, 'ProtectedRoute.jsx'), 'utf8');

const moduleMapSrc = guard.slice(guard.indexOf('const moduleMap = {'), guard.indexOf('};', guard.indexOf('const moduleMap = {')));
const moduleMap = Object.fromEntries(
  [...moduleMapSrc.matchAll(/^\s*'([\w-]+)':\s*'([\w-]+)'/gm)].map((m) => [m[1], m[2]]),
);

// Where the <Route> opened at `start` closes, by depth: a nested
// <Route>…</Route> inside it cannot end the block early. A tag's end is the
// first '>' outside {…} (element={<X />} holds '>' of its own); '/>' is a
// self-closing route.
function routeEnd(src, start) {
  let depth = 0;
  let i = start;
  while (i < src.length) {
    if (src.startsWith('</Route>', i)) {
      depth -= 1;
      if (depth === 0) return i;
      i += 8;
    } else if (/^<Route\b/.test(src.slice(i, i + 7))) {
      let braces = 0;
      let j = i + 6;
      for (; j < src.length; j += 1) {
        const c = src[j];
        if (c === '{') braces += 1;
        else if (c === '}') braces -= 1;
        else if (c === '>' && braces === 0) break;
      }
      if (src[j - 1] !== '/') depth += 1;
      else if (depth === 0) return j + 1; // the start route itself was self-closing
      i = j + 1;
    } else {
      i += 1;
    }
  }
  return -1;
}

// The shop layout block: from the AppLayout route to its own closing </Route>.
const layoutStart = app.search(/<Route\s+element\s*=\s*\{\s*<TenantGate>\s*<AppLayout\s*\/>/);
const layoutEnd = routeEnd(app, layoutStart);
const shopBlock = app.slice(layoutStart, layoutEnd).replace(/\{\/\*[\s\S]*?\*\/\}/g, '');
// Every <Route> inside it (whitespace and attribute spacing tolerated).
const ROUTE_RE = /<Route\s+path\s*=\s*"([^"]+)"\s+element\s*=\s*\{\s*<(\w+)/g;
const shopRouteTags = [...shopBlock.matchAll(ROUTE_RE)].map((m) => ({ path: m[1], wrapper: m[2] }));
// First path segment of every route inside the shop layout.
const shopRoutes = shopRouteTags.map((r) => r.path.split('/')[0]);

// Shop routes deliberately NOT behind ProtectedRoute, each with its reason.
// Empty today: every shop page goes through the plan and permission gate.
const OPEN_SHOP_ROUTES = {};

const planModules = new Set(Object.values(PLANS).filter(Boolean).flatMap((p) => p.modules));

// Pages that are not a PLANS module, each with the reason it is open.
const NOT_A_MODULE = {
  'sync-diagnostics': 'support page, no shop data written',
  'bulk-add': 'inventory import (inventory is on every plan)',
  'data-tools': 'shop data tools, owner only',
  backup: 'Settings tab (self-service)',
};

describe('plan gate on every shop route', () => {
  it('finds the routes and the map', () => {
    expect(shopRoutes.length).toBeGreaterThan(20);
    expect(Object.keys(moduleMap).length).toBeGreaterThan(15);
  });

  it('parses every <Route> in the shop layout (nothing skipped by spacing)', () => {
    const all = (shopBlock.match(/<Route\b/g) || []).length - 1; // minus the layout route itself
    expect(shopRouteTags.length).toBe(all);
  });

  it('every shop route goes through ProtectedRoute, unless listed open with a reason', () => {
    const bare = shopRouteTags.filter((r) => r.wrapper !== 'ProtectedRoute' && !OPEN_SHOP_ROUTES[r.path]).map((r) => r.path);
    expect(bare).toEqual([]);
  });

  it('the layout block ends at its own </Route>, not a nested one', () => {
    expect(layoutStart).toBeGreaterThan(-1);
    expect(layoutEnd).toBeGreaterThan(layoutStart);
    const sample = '<Route element={<L />}>\n  <Route path="a" element={<A />} />\n  <Route path="b" element={<B />}>\n    <Route path="c" element={<C />} />\n  </Route>\n  <Route path="d" element={<D />} />\n</Route>\n<Route path="out" element={<O />} />';
    const end = routeEnd(sample, 0);
    const block = sample.slice(0, end);
    expect(block).toContain('path="d"');
    expect(block).not.toContain('path="out"');
    expect(sample.slice(end, end + 8)).toBe('</Route>');
  });

  it('the parser tolerates spacing and catches an unguarded route', () => {
    const sample = '<Route  path = "x/y"\n   element={ <ProtectedRoute ><X /></ProtectedRoute>} />\n<Route path="z" element={<Z />} />';
    const got = [...sample.matchAll(ROUTE_RE)].map((m) => [m[1], m[2]]);
    expect(got).toEqual([['x/y', 'ProtectedRoute'], ['z', 'Z']]);
  });

  it('a route named after a PLANS module is gated by that same module', () => {
    // A module on every plan (dashboard) needs no gate, but if mapped it must map to itself.
    const onEvery = (r) => PLANS.FREE.modules.includes(r) && !moduleMap[r];
    const wrong = [...new Set(shopRoutes)].filter((r) => planModules.has(r) && !onEvery(r) && moduleMap[r] !== r);
    expect(wrong).toEqual([]);
  });

  it('every other route is gated by some module, or listed as open with a reason', () => {
    const open = [...new Set(shopRoutes)].filter((r) => !moduleMap[r] && !NOT_A_MODULE[r] && !PLANS.FREE.modules.includes(r));
    expect(open).toEqual([]);
  });

  it('orders is Pro: not reachable on Free or Growth', () => {
    expect(moduleMap.orders).toBe('orders');
    expect(PLANS.FREE.modules).not.toContain('orders');
    expect(PLANS.GROWTH.modules).not.toContain('orders');
  });
});
