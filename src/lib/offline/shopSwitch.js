/**
 * Shop switch and sign-out, without losing unsent work.
 * ==========================================================================
 *
 * One computer can be used by several shops: one signs out, another signs
 * in. The outbox holds bills and other changes that exist nowhere else yet.
 *
 * It used to be wiped, with no check, whenever a different shop signed in.
 * The previous shop's unsent bills were deleted silently.
 *
 * Now:
 *   - Sign-in to a different shop: the previous shop's ops are KEPT. They are
 *     tagged with their shop and the sync engine never sends them under the
 *     new login; they go out when that shop signs in again. The old shop's
 *     cached READ data is still cleared, as before. One notice says how many
 *     were kept.
 *   - The outbox cannot be read at that moment: NOTHING is cleared, and the
 *     switch is retried at the next sign-in (cacheTenantId is not moved).
 *   - Sign-out with unsent ops of the current shop: a confirm with the count.
 *     Nothing is deleted either way.
 */

const plural = (n, one, many) => `${n} ${n === 1 ? one : many}`;

/** "3 bills", "1 bill and 2 other changes", "2 changes". */
export function itemsPhrase(bills, total) {
  const other = Math.max(0, total - bills);
  if (!bills) return plural(other, 'change', 'changes');
  if (!other) return plural(bills, 'bill', 'bills');
  return `${plural(bills, 'bill', 'bills')} and ${plural(other, 'other change', 'other changes')}`;
}

/**
 * The one notice shown when a different shop signs in while the previous one
 * still has unsent work on this computer. null when there is nothing kept.
 */
export function shopSwitchNotice(keptTotal, keptBills) {
  if (!keptTotal) return null;
  const one = keptTotal === 1;
  return `${itemsPhrase(keptBills, keptTotal)} from the previous shop on this computer `
    + `${one ? 'has' : 'have'} not been sent. ${one ? 'It is' : 'They are'} kept and will be sent `
    + 'when that shop signs in again.';
}

/**
 * Run on every sign-in, before the app shows the new shop.
 *
 * @param {object} a
 * @param {string|null} a.tenantId   the new shop's tenant id
 * @param {string|null} a.ownerKey   ownerKeyFor(profile): what ops are tagged with
 * @param {boolean} a.clearCache     clear the old shop's cached read data on a switch
 * @param {object} a.deps            { getMeta, setMeta, clearAll, readAllOpsStrict,
 *                                     adoptUntaggedOps, setActiveOwner, opBelongsTo, isBillOp }
 * @returns {Promise<{ ok: boolean, switched: boolean, cleared: boolean,
 *                     keptTotal: number, keptBills: number, notice: string|null, error?: any }>}
 */
export async function handleShopSignIn({ tenantId, ownerKey, clearCache = true, deps }) {
  const d = deps;
  const prevTenant = await d.getMeta('cacheTenantId');
  const switched = !!(prevTenant && tenantId && prevTenant !== tenantId);

  let ops;
  try {
    // Entries from before tagging belong to the shop whose cache is here.
    // Tag them BEFORE cacheTenantId moves, or that knowledge is gone.
    await d.adoptUntaggedOps(prevTenant || null);
    ops = await d.readAllOpsStrict();
  } catch (error) {
    // Could not look, so nothing is cleared and the switch is not recorded:
    // the next sign-in tries again. Ops stay tagged as they were, and the
    // sync engine only sends the ones tagged with this shop.
    console.error('[shopSwitch] could not read the outbox at sign-in; nothing cleared:', error);
    d.setActiveOwner(ownerKey);
    return { ok: false, switched, cleared: false, keptTotal: 0, keptBills: 0, notice: null, error };
  }

  const kept = ops.filter((op) => !d.opBelongsTo(op, ownerKey));
  const keptBills = kept.filter((op) => d.isBillOp(op)).length;

  let cleared = false;
  if (switched && clearCache) {
    console.info('[shopSwitch] shop switch: clearing cached read data; %d unsent item(s) of another shop kept', kept.length);
    await d.clearAll(); // records + meta; the outbox is NOT touched
    cleared = true;
  }
  if (tenantId) await d.setMeta('cacheTenantId', tenantId);
  d.setActiveOwner(ownerKey);

  return {
    ok: true,
    switched,
    cleared,
    keptTotal: kept.length,
    keptBills,
    notice: switched ? shopSwitchNotice(kept.length, keptBills) : null,
  };
}

/**
 * What signing out should ask, from outboxSummary() (null when unreadable).
 * @returns {{ kind: 'none'|'confirm', message?: string }}
 */
export function signOutPlan(summary) {
  if (!summary || typeof summary.mine !== 'number') {
    return {
      kind: 'confirm',
      message: 'This computer could not check whether it holds bills that have not been sent. '
        + 'Signing out does not delete them. Sign out anyway?',
    };
  }
  if (!summary.mine) return { kind: 'none' };
  const one = summary.mine === 1;
  return {
    kind: 'confirm',
    message: `${itemsPhrase(summary.mineBills || 0, summary.mine)} on this computer ${one ? 'has' : 'have'} not been sent yet. `
      + `Signing out keeps ${one ? 'it' : 'them'}, but ${one ? 'it is' : 'they are'} sent only when this shop signs in again. `
      + 'To send now, cancel, connect and press Sync Now. Sign out anyway?',
  };
}

/**
 * Ask before signing out when the current shop has unsent work.
 * Deletes nothing in any case.
 *
 * @param {object} a
 * @param {() => Promise<object>} a.readSummary   outboxSummary (throws when unreadable)
 * @param {(msg: string) => boolean} a.confirm
 * @returns {Promise<{ proceed: boolean, plan: object }>}
 */
export async function confirmSignOut({ readSummary, confirm }) {
  let summary = null;
  try {
    summary = await readSummary();
  } catch (err) {
    console.error('[shopSwitch] could not read the outbox before sign-out:', err);
  }
  const plan = signOutPlan(summary);
  if (plan.kind === 'none') return { proceed: true, plan };
  return { proceed: !!confirm(plan.message), plan };
}
