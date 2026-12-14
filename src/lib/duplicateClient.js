/**
 * Duplicate client warning (approved mockup duplicate-client-warning, Web 1
 * and Phone 2): before a NEW client is saved, find the live clients of this
 * shop that look like the same person.
 *
 *   name   equal after lower-casing, trimming and collapsing runs of spaces
 *          ("ramesh  traders" = "Ramesh Traders")
 *   phone  equal on the last 10 digits ("+91 98450 61182" = "9845061182"),
 *          only when the typed phone has at least 10 digits
 *
 * Deleted clients and other shops' clients never count. Pure: reads the list
 * the screen already holds, writes nothing, and never blocks a save.
 */

export const normName = (s) => String(s ?? '').toLowerCase().trim().replace(/\s+/g, ' ');

/** The last 10 digits of a phone, or null when it has fewer than 10. */
export const phoneKey = (p) => {
  const d = String(p ?? '').replace(/\D/g, '');
  return d.length >= 10 ? d.slice(-10) : null;
};

const isLive = (c) => c && !c.deleted_at && !c.is_deleted;

/**
 * @param {{name?: string, phone?: string}} draft  what is being added
 * @param {Array} clients                          the list the screen holds
 * @param {{tenantId?: string}} opts               only this shop's clients
 * @returns {Array<{client, sameName: boolean, samePhone: boolean}>}
 *          name-and-phone matches first, then same name, then same phone.
 */
export function findDuplicateClients(draft, clients, { tenantId } = {}) {
  const name = normName(draft?.name);
  const phone = phoneKey(draft?.phone);
  if (!name && !phone) return [];
  const out = [];
  const seen = new Set();
  for (const c of clients || []) {
    if (!isLive(c)) continue;
    if (tenantId && c.tenant_id && c.tenant_id !== tenantId) continue;
    if (c.id != null && seen.has(c.id)) continue;
    const sameName = !!name && normName(c.name) === name;
    const samePhone = !!phone && phoneKey(c.phone) === phone;
    if (!sameName && !samePhone) continue;
    if (c.id != null) seen.add(c.id);
    out.push({ client: c, sameName, samePhone });
  }
  const rank = (m) => (m.sameName && m.samePhone ? 0 : m.sameName ? 1 : 2);
  return out.sort((a, b) => rank(a) - rank(b));
}

/** The dialog's words, from the matches (Web 1 for one, Phone 2 for more). */
export function duplicateWords(matches, { action = 'open' } = {}) {
  const n = matches.length;
  if (n === 1) {
    const { client, sameName, samePhone } = matches[0];
    const what = sameName && samePhone ? 'Same name and phone number' : sameName ? 'Same name' : 'Same phone number';
    const verb = action === 'use' ? 'Use them on this bill instead' : 'Open them instead';
    return {
      title: `${client.name || 'This client'} is already in your clients`,
      sub: `${what} as the client you are adding. ${verb}, so all their bills stay in one account.`,
      fine: sameName ? 'Two different people can share a name. Add anyway keeps both.' : 'Two different people can share a phone. Add anyway keeps both.',
    };
  }
  const names = matches.filter((m) => m.sameName).length;
  const phones = matches.filter((m) => m.samePhone).length;
  const part = (k, what) => {
    if (!k) return null;
    if (k === n) return `${n === 2 ? 'both' : 'all'} have the same ${what}`;
    return `${k === 1 ? 'one has' : `${k} have`} the same ${what}`;
  };
  const parts = names === n && phones === n
    ? [`${n === 2 ? 'both' : 'all'} have the same name and phone number`]
    : [part(names, 'name'), part(phones, 'phone number')].filter(Boolean);
  const lead = parts.join(', ');
  const verb = action === 'use' ? 'Use the right one' : 'Open the right one';
  return {
    title: `${n} clients look like this one`,
    sub: `${lead.charAt(0).toUpperCase()}${lead.slice(1)}. ${verb}, or add a new client if ${n === 2 ? 'neither' : 'none'} is them.`,
    fine: 'Two different people can share a name or a phone.',
  };
}

/** The check as the screens call it: a throw is logged and never blocks the add. */
export function safeFindDuplicateClients(draft, clients, opts) {
  try {
    return findDuplicateClients(draft, clients, opts);
  } catch (err) {
    console.error('[duplicateClient] the duplicate check failed; adding without it:', err);
    return [];
  }
}
