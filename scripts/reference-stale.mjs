// npm run reference:stale: which bodies of supabase/reference/prod-functions, marked as compared
// with production, are older than the migrations on this branch? Run it on main after every apply
// night (README of supabase/reference). Exit 1 when there is one.
//
// A migration counts when it creates the function, or patches live bodies and names it. One that
// names it while it patches another function is printed too: look, then move checked_through on.
import { readdirSync, readFileSync } from 'node:fs';

const root = new URL('../supabase/', import.meta.url);
const { functions } = JSON.parse(readFileSync(new URL('reference/prod-functions/MANIFEST.json', root), 'utf8'));
const migrations = readdirSync(new URL('migrations/', root)).filter((f) => f.endsWith('.sql')).sort()
  .map((file) => ({ file, sql: readFileSync(new URL(`migrations/${file}`, root), 'utf8') }));

const changes = (name, sql) =>
  new RegExp(`CREATE\\s+(OR\\s+REPLACE\\s+)?FUNCTION\\s+(public\\.)?"?${name}"?\\s*\\(`, 'i').test(sql)
  || (sql.includes('pg_get_functiondef') && new RegExp(`'(public\\.)?${name}['(]`).test(sql));

const marked = functions.filter((f) => f.prosrc_checked);
let stale = 0;
for (const f of marked) {
  const later = migrations.filter((m) => m.file.split('_')[0] > (f.checked_through ?? '') && changes(f.name, m.sql));
  if (!later.length) continue;
  stale += 1;
  console.log(`${f.name}: compared up to ${f.checked_through ?? '(not said)'}, changed since by ${later.map((m) => m.file).join(', ')}`);
}
console.log(stale ? `${stale} of ${marked.length} marked bodies are stale: put in the new body, or take the mark off.` : `All ${marked.length} marked bodies are up to date.`);
process.exitCode = stale ? 1 : 0;
