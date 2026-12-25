// @vitest-environment node
import { createHash } from 'node:crypto';
import { readdirSync, readFileSync } from 'node:fs';
import { describe, expect, it } from 'vitest';

// The local SQL scripts test against these recorded bodies. One that is not what
// MANIFEST.json says makes them prove something about a function nobody runs.
const DIR = new URL('../../supabase/reference/', import.meta.url);
const text = (file) => readFileSync(new URL(file, DIR), 'utf8');
const md5 = (s) => createHash('md5').update(s).digest('hex');
const { functions } = JSON.parse(text('prod-functions/MANIFEST.json'));

/** What Postgres keeps as prosrc: everything between the dollar quotes. */
function body(sql) {
  const tag = /\nAS (\$\w*\$)/.exec(sql)[1];
  const from = sql.indexOf(`\nAS ${tag}`) + 4 + tag.length;
  return sql.slice(from, sql.lastIndexOf(tag));
}

describe('supabase/reference/prod-functions', () => {
  it('has one file for each function of the manifest, and no other', () => {
    const files = readdirSync(new URL('prod-functions/', DIR)).filter((f) => f.endsWith('.sql'));
    expect(files.sort()).toEqual(functions.map((f) => `${f.name}.sql`).sort());
  });

  it.each(functions.map((f) => [f.name, f]))('%s is the recorded text', (name, f) => {
    const sql = text(f.file);
    expect(md5(sql)).toBe(f.md5_of_this_file ?? f.md5);
    if (f.prosrc_checked) expect(f.prosrc_md5).toMatch(/^[0-9a-f]{32}$/);
    if (f.prosrc_md5) expect(md5(body(sql))).toBe(f.prosrc_md5);
  });

  // A file that makes the function new, or patches its live body, after the last one the mark
  // covers: compare the body with production again (or take the mark off) and move checked_through.
  // A file that only names the function while it patches another one asks for the same look.
  const dir = new URL('../../supabase/migrations/', import.meta.url);
  const migrations = readdirSync(dir).filter((f) => f.endsWith('.sql')).sort()
    .map((f) => ({ version: f.split('_')[0], sql: readFileSync(new URL(f, dir), 'utf8') }));
  const changedBy = (name) => migrations.filter(({ sql }) =>
    new RegExp(`CREATE\\s+(OR\\s+REPLACE\\s+)?FUNCTION\\s+(public\\.)?"?${name}"?\\s*\\(`, 'i').test(sql)
    || (sql.includes('pg_get_functiondef') && new RegExp(`'(public\\.)?${name}['(]`).test(sql))).at(-1)?.version;

  it.each(functions.filter((f) => f.prosrc_checked).map((f) => [f.name, f]))('%s: no later migration changes the body marked as compared', (name, f) => {
    expect(changedBy(name)).toBe(f.checked_through);
  });
});
