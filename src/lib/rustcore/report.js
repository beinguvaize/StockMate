/**
 * The Rust core shadow's record, summed up for the diagnostics page
 * (/sync-diagnostics/rust-core) and its "Copy report" text.
 *
 * Numbers only: the record holds no shop, customer or product names (the
 * shadow keeps quantities, prices, GST rates and figures in paise), and this
 * text adds none.
 */
import { CLASSES, WHERE } from './shadow';
import { FALLBACK_REASONS } from './drive';

const sum = (o) => Object.values(o || {}).reduce((a, n) => a + (Number(n) || 0), 0);

/** One row per place (every known place, then any other), and the totals. */
export function summarise(stats, diffs = []) {
  const where = stats?.where || {};
  const places = [...WHERE, ...Object.keys(where).filter((w) => !WHERE.includes(w))];
  const rows = places.map((w) => {
    const c = where[w] || {};
    return {
      where: w,
      compared: c.compared || 0,
      same: c.same || 0,
      different: c.different || 0,
      skipped: sum(c.skipped),
      coreError: c.coreError || 0,
      failed: c.failed || 0,
      skipReasons: Object.entries(c.skipped || {}).sort((a, b) => b[1] - a[1]),
      classes: Object.entries(c.classes || {}).sort((a, b) => b[1] - a[1]),
    };
  });
  // Differences by cause, over every place; known first.
  const byClass = {};
  for (const r of rows) {
    for (const [cls, n] of r.classes) {
      const e = byClass[cls] || (byClass[cls] = { cls, n: 0, where: {}, known: !!CLASSES[cls]?.known, label: CLASSES[cls]?.label || cls });
      e.n += n;
      e.where[r.where] = (e.where[r.where] || 0) + n;
    }
  }
  // Stage 3a: the POS screen driven by the core (stats.drive).
  const dv = stats?.drive || {};
  const drive = {
    driven: dv.driven || 0,
    fellBack: dv.fellBack || 0,
    reasons: Object.entries(dv.reasons || {}).sort((a, b) => b[1] - a[1])
      .map(([k, n]) => ({ reason: k, n, label: FALLBACK_REASONS[k] || k })),
  };
  const classes = Object.values(byClass).sort((a, b) => (a.known === b.known ? b.n - a.n : a.known ? -1 : 1));
  return {
    since: stats?.since || null,
    rows,
    drive,
    classes,
    unknownDifferences: classes.filter((c) => !c.known).reduce((a, c) => a + c.n, 0),
    recent: (Array.isArray(diffs) ? diffs : []).slice().reverse(),
  };
}

const pad = (v, n) => String(v).padEnd(n);
const padL = (v, n) => String(v).padStart(n);
const rupees = (p) => (Number.isFinite(p) ? (p / 100).toFixed(2) : '?');

/** The plain-text report the page copies. */
export function reportText(stats, diffs, { appVersion = 'dev', switchOn = false, now = new Date().toISOString(), recent = 10 } = {}) {
  const s = summarise(stats, diffs);
  const out = [];
  out.push('bookledger: Rust core second opinion (shadow) report');
  out.push(`Made ${now}. App version ${appVersion}. Counting since ${s.since || 'nothing counted yet'}.`);
  out.push(`Switch on in this browser: ${switchOn ? 'yes' : 'no'}.`);
  out.push('');
  out.push(`${pad('Place', 12)}${padL('compared', 9)}${padL('same', 7)}${padL('different', 10)}${padL('skipped', 9)}${padL('core err', 9)}${padL('failed', 7)}`);
  for (const r of s.rows) {
    out.push(`${pad(r.where, 12)}${padL(r.compared, 9)}${padL(r.same, 7)}${padL(r.different, 10)}${padL(r.skipped, 9)}${padL(r.coreError, 9)}${padL(r.failed, 7)}`);
  }
  out.push('');
  out.push(`Drive (stage 3a, POS screen): driven by core ${s.drive.driven}, fell back to web ${s.drive.fellBack}.`);
  for (const r of s.drive.reasons) out.push(`  fell back: ${r.reason} ${r.n}. ${r.label}`);
  out.push('');
  out.push('Differences by cause:');
  if (!s.classes.length) out.push('  none');
  for (const c of s.classes) {
    const where = Object.entries(c.where).map(([w, n]) => `${w} ${n}`).join(', ');
    out.push(`  ${c.known ? '[known]    ' : '[NOT KNOWN]'} ${c.cls}: ${c.n} (${where}). ${c.label}`);
  }
  out.push('');
  out.push('Skipped, by reason:');
  const skips = s.rows.flatMap((r) => r.skipReasons.map(([k, n]) => `  ${r.where}: ${k} ${n}`));
  out.push(...(skips.length ? skips : ['  none']));
  out.push('');
  const last = s.recent.slice(0, recent);
  out.push(`Last ${last.length} difference${last.length === 1 ? '' : 's'} (newest first; figures in rupees, page vs core):`);
  if (!last.length) out.push('  none');
  for (const d of last) {
    const f = (d.fields || []).map((k) => `${k} ${rupees(d.web?.[k])} vs ${rupees(d.core?.[k])}`).join('; ');
    out.push(`  ${d.at || '?'} ${d.where || 'pos-screen'} ${d.cls || 'unclassified'}${d.known ? ' (known)' : ''}: ${f}`);
  }
  return out.join('\n');
}
