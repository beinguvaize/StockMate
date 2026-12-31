// npm run reference:stale: which bodies of supabase/reference/prod-functions, marked as compared
// with production, lack a migration of this branch? Run it on main after every apply night (README
// of supabase/reference). Exit 1 when there is one.
//
// Each marked body lists in `covers` the migration files it already has in it. Files are compared
// by name, not by number: a lower number is often applied after a higher one.
//
// A migration counts when it creates, drops or renames the function, or patches live bodies and
// names it. One that names it while it patches another function is printed too: look, then add it
// to `covers`. What it cannot see is in the README.
import { readdirSync, readFileSync } from 'node:fs';

const root = new URL('../supabase/', import.meta.url);
const { functions } = JSON.parse(readFileSync(new URL('reference/prod-functions/MANIFEST.json', root), 'utf8'));
const migrations = readdirSync(new URL('migrations/', root)).filter((f) => f.endsWith('.sql')).sort()
  .map((file) => ({ file, sql: readFileSync(new URL(`migrations/${file}`, root), 'utf8') }));

const patches = (sql) => /pg_get_functiondef/i.test(sql) || (/\bprosrc\b/i.test(sql) && /\bEXECUTE\b/i.test(sql));
const changes = (name, sql) =>
  new RegExp(`(CREATE(\\s+OR\\s+REPLACE)?|DROP)\\s+FUNCTION\\s+(IF\\s+EXISTS\\s+)?(public\\.)?"?${name}"?\\s*[(;]`, 'i').test(sql)
  || new RegExp(`ALTER\\s+FUNCTION\\s+(public\\.)?"?${name}"?\\s*(\\([^;]*\\))?\\s*RENAME\\s+TO`, 'i').test(sql)
  || (patches(sql) && new RegExp(`'(public\\.)?${name}['(]`).test(sql));

const marked = functions.filter((f) => f.prosrc_checked);
let stale = 0;
for (const f of marked) {
  const missing = migrations.filter((m) => !(f.covers ?? []).includes(m.file) && changes(f.name, m.sql));
  if (!missing.length) continue;
  stale += 1;
  console.log(`${f.name}: not in the copy yet: ${missing.map((m) => m.file).join(', ')}`);
}
console.log(stale ? `${stale} of ${marked.length} marked bodies are stale: put in the new body, or take the mark off.` : `All ${marked.length} marked bodies are up to date.`);
process.exitCode = stale ? 1 : 0;
