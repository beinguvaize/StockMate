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

// First path segment of every route inside the shop layout.
const shopRoutes = [...app.matchAll(/<Route path="([\w-]+)(?:\/[^"]*)?" element=\{<ProtectedRoute>/g)].map((m) => m[1]);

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
