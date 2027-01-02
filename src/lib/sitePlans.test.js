import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';

vi.mock('./supabase', () => ({ supabase: {} }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({}) }));

import { PLANS, TRIAL_DAYS, hasFeature } from './tenancy';

// bookledger.in must show the prices and limits in PLANS. If this fails, change
// landing-src/site/pages/*.html (and the offers in build.py), then run
//   python3 landing-src/site/build.py
const root = join(dirname(fileURLToPath(import.meta.url)), '../../public/landing');
const page = (f) => readFileSync(join(root, f), 'utf8');
const text = (html) => html.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ').trim();

const ORDER = ['FREE', 'GROWTH', 'PRO', 'ENTERPRISE'];
const price = (plan) => PLANS[plan].price.replace('/yr', '');
const count = (n) => (n < 0 ? 'Unlimited' : String(n));

describe('the website shows the plans in PLANS', () => {
  const pricing = page('pricing.html');

  it('compare table: prices, users, bills and offline days', () => {
    const row = (label) => {
      const m = pricing.match(new RegExp(`<tr><th scope="row">${label}.*?</tr>`, 's'));
      return [...(m?.[0] ?? '').matchAll(/<td[^>]*>(.*?)<\/td>/g)].map((c) => c[1]);
    };
    const head = pricing.match(/<thead>.*?<\/thead>/s)[0];
    expect([...head.matchAll(/<span>(.*?)<\/span>/g)].map((c) => c[1])).toEqual(ORDER.map(price));
    expect(row('Users')).toEqual(ORDER.map((p) => count(PLANS[p].maxUsers)));
    expect(row('Bills a month')).toEqual(ORDER.map((p) => count(PLANS[p].maxInvoices)));
    expect(row('Keeps billing offline for')).toEqual(
      ORDER.map((p) => (hasFeature(p, 'offline_30_days') ? '30 days' : '7 days')));
  });

  it.each(['pricing.html', 'index.html'])('%s: plan cards', (file) => {
    const cards = page(file).split('<div class="n">').slice(1, 5).map((c) => text(c.split('</ul>')[0]));
    expect(cards).toHaveLength(4);
    ORDER.forEach((plan, i) => {
      const { label, maxUsers, maxInvoices } = PLANS[plan];
      expect(cards[i].startsWith(label), plan).toBe(true);
      expect(cards[i]).toContain(`${price(plan)} `);
      if (maxUsers < 0) expect(cards[i]).toContain('Unlimited users and bills');
      else {
        expect(cards[i]).toMatch(new RegExp(`\\b${maxUsers} user${maxUsers === 1 ? '\\b(?!s)' : 's\\b'}`));
        expect(cards[i]).toContain(maxInvoices < 0 ? 'unlimited bills' : `${maxInvoices} bills a month`);
      }
    });
  });

  it('structured data offers and the trial length', () => {
    const offers = [...pricing.matchAll(/"@type": "Offer", "name": "(\w+)", "price": "(\d+)"/g)].map((m) => [m[1], m[2]]);
    expect(offers).toEqual(ORDER.map((p) => [PLANS[p].label, price(p).replace(/\D/g, '')]));
    for (const f of ['pricing.html', 'index.html']) {
      const days = [...text(page(f)).matchAll(/(\d+)[- ]day trial/g)].map((m) => Number(m[1]));
      expect(days.length, f).toBeGreaterThan(0);
      expect(new Set(days), f).toEqual(new Set([TRIAL_DAYS]));
    }
  });
});
