#!/bin/sh
# 20270271 on a throwaway local Postgres 17. A few seconds.
#   1 production's copy, built from its own catalogue (prod_bodies_20270271): the
#     migration, run twice, leaves every body, setting, grant, column, constraint,
#     index, policy and view as it was, and the tables untouched
#   2 this repo's older functions and no advance tables: becomes the same as 1, and
#     an advance taken back or a stock write-off no longer goes to the bank
#   3 anything it does not know is refused, and nothing is written
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54365).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54365}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations/20270271_record_expense_payroll_and_staff_advances.sql"
FIX="$HERE/prod_bodies_20270271"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
DIR=$(mktemp -d "${TMPDIR:-/tmp}/recadv.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start >/dev/null
sql() { d=$1; shift; "$BIN/psql" -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d "$d" "$@"; }
die() { echo "FAIL $*" >&2; exit 1; }
sql postgres -c "CREATE ROLE anon; CREATE ROLE authenticated; CREATE ROLE service_role"

# What the advance objects lean on, cut to what is used here.
cat > "$DIR/base.sql" <<'SQL'
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
CREATE TABLE tenants (id uuid PRIMARY KEY);
CREATE TABLE employees (id text PRIMARY KEY);
CREATE TABLE payroll (id text PRIMARY KEY, tenant_id uuid, period text, processed_at text, deleted_at timestamptz);
CREATE TABLE expenses (id text PRIMARY KEY, tenant_id uuid, category text, amount numeric, note text, date text, payment_method text, deleted_at timestamptz);
CREATE TABLE accounts (id text PRIMARY KEY, tenant_id uuid, type text, is_default boolean DEFAULT false, linked_bank_account_id text, created_at timestamptz DEFAULT now(), deleted_at timestamptz);
CREATE TABLE account_transactions (id text PRIMARY KEY, tenant_id uuid, account_id text, date date, direction text, amount numeric, mode text, ref_type text, ref_id text, note text);
CREATE FUNCTION current_tenant_id() RETURNS uuid LANGUAGE sql STABLE AS 'SELECT NULL::uuid';
CREATE FUNCTION has_module_access(text) RETURNS boolean LANGUAGE sql STABLE AS 'SELECT true';
CREATE FUNCTION is_restoring() RETURNS boolean LANGUAGE sql STABLE AS 'SELECT false';
SQL

# Production's copy, made from its catalogue; and the older functions, from the repo's own files.
python3 - "$FIX" "$HERE/../migrations" "$DIR" <<'PY'
import glob, hashlib, json, re, sys
fix, mig, out = sys.argv[1:]
fns = json.load(open(fix + '/functions.json')); rel = {r['name']: r for r in json.load(open(fix + '/relations.json'))}
q = lambda s: "'" + s.replace("'", "''") + "'"
def acls(kind, name, acl):
    s = f"REVOKE ALL ON {kind} {name} FROM PUBLIC, anon, authenticated, service_role;\n"
    for a in acl:
        who, what = a.split('=')
        if who != 'postgres': s += f"GRANT {'SELECT' if what.startswith('r/') else 'EXECUTE' if what.startswith('X/') else 'ALL'} ON {kind} {name} TO {who};\n"
    return s
funcs = ''.join(f['def'].rstrip() + ';\n' + acls('FUNCTION', f['sig'], f['proacl'].strip('{}').split(',')) for f in fns)
t = ''
for n in ('staff_advances', 'staff_advance_entries'):
    r = rel[n]
    parts = [f"{c['name']} {c['type']}" + (' NOT NULL' if c['not_null'] else '') + (f" DEFAULT {c['default']}" if c['default'] else '') for c in r['columns']]
    parts += [f"CONSTRAINT {k['name']} {k['def']}" for k in r['constraints']]
    t += f"CREATE TABLE {n} ({', '.join(parts)});\nALTER TABLE {n} ENABLE ROW LEVEL SECURITY;\n"
    t += ''.join(i + ';\n' for i in r['indexes'] if '_pkey' not in i)
    t += ''.join(f"CREATE POLICY {p['name']} ON {n} FOR SELECT TO authenticated USING {p['using']};\n" for p in r['policies'])
    t += f"COMMENT ON TABLE {n} IS {q(r['comment'])};\n" + acls('TABLE', n, r['acl'])
for n in ('staff_advance_status', 'staff_advance_balances', 'staff_advance_history'):
    r = rel[n]
    t += f"CREATE VIEW {n} WITH ({r['options'][0]}) AS {r['view_def']}\n" + acls('TABLE', n, r['acl'])
    if r['comment']: t += f"COMMENT ON VIEW {n} IS {q(r['comment'])};\n"
    t += ''.join(f"COMMENT ON COLUMN {n}.{c['name']} IS {q(c['comment'])};\n" for c in r['columns'] if c['comment'])
open(out + '/prod.sql', 'w').write(t + funcs)

def body(prefix, name):
    s = open(glob.glob(f'{mig}/{prefix}*.sql')[0]).read()
    i = [m.start() for m in re.finditer(r'CREATE (OR REPLACE )?FUNCTION (public\.)?' + name + r'\(', s)][-1]
    m = re.search(r'AS\s+(\$\w*\$)', s[i:]); a = i + m.end()
    return s[i:s.index(m.group(1), a)] + m.group(1) + ';\n'
guard = "\n  -- A restore puts back exactly what was saved. This trigger would\n  -- re-post, re-derive or rewrite it, so it stands aside while one runs.\n  IF public.is_restoring() THEN\n    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;\n    RETURN NEW;\n  END IF;\n"
def guarded(s):   # as 20261022 does it
    m = re.search(r'\bBEGIN\b', s[s.index('$'):]); i = s.index('$') + m.end()
    return s[:i] + guard + s[i:]
open(out + '/older.sql', 'w').write('SET check_function_bodies = off;\n'
  + guarded(body('20261007_the_triggers_that_post_money', 'post_expense_to_ledger')) + guarded(body('20260922_gl_journals_carry_the_transaction_date', 'gl_post_expenses'))
  + body('20261126_payroll_sick_leave_and_atomic_run', 'process_payroll_run') + body('20260417_gl01_schema', 'seed_tenant_chart_of_accounts').rstrip(';\n') + ' LANGUAGE plpgsql SECURITY DEFINER;\n')
PY

# Everything about the four functions and the five relations, one line each.
SHAPE=$(sed -n '/AS \$shape\$/,/^\$shape\$;/p' "$MIG" | sed '1d;$d')
cat > "$DIR/look.sql" <<SQL
SET search_path TO public;
SELECT p.oid::regprocedure || ' ' || md5(pg_get_functiondef(p.oid)) || ' ' || md5(prosrc) || provolatile::text || prosecdef || proconfig::text || pg_get_userbyid(proowner)
    || (SELECT array_agg(x::text ORDER BY x::text COLLATE "C")::text FROM unnest(proacl) x)
  FROM pg_proc p WHERE proname IN ('post_expense_to_ledger', 'gl_post_expenses', 'seed_tenant_chart_of_accounts', 'process_payroll_run') ORDER BY 1;
SELECT n || ' ' || ($(printf '%s' "$SHAPE" | sed 's/p_name/n/')) FROM unnest(ARRAY['staff_advances','staff_advance_entries','staff_advance_status','staff_advance_balances','staff_advance_history']) n;
SQL
look() { sql "$1" -f "$DIR/look.sql"; }
tables() { sql "$1" -c "SELECT oid, relfilenode, xmin FROM pg_class WHERE relname LIKE '%staff_advance%' ORDER BY oid"; }

# ── 1 production's copy ──
sql postgres -c "CREATE DATABASE prod"; sql prod -f "$DIR/base.sql"; sql prod -f "$DIR/prod.sql"
python3 - "$FIX" > "$DIR/want" <<'PY'
import json, sys
for f in json.load(open(sys.argv[1] + '/functions.json')): print(f['md5'])
PY
while read -r m; do [ "$(sql prod -c "SELECT count(*) FROM pg_proc WHERE md5(prosrc) = '$m'")" = 1 ] || die "1. the copy lacks body $m"; done < "$DIR/want"
{ printf "SELECT md5(jsonb_set(r, '{indexes}', COALESCE((SELECT jsonb_agg(i ORDER BY i COLLATE \"C\") FROM jsonb_array_elements_text(NULLIF(r->'indexes', 'null')) i), 'null'))::text) FROM jsonb_array_elements(\$j\$"; cat "$FIX/relations.json"; printf "\$j\$::jsonb) r ORDER BY 1"; } > "$DIR/rel.sql"
sql prod -f "$DIR/rel.sql" > "$DIR/rel.want"
look prod > "$DIR/before"; tables prod > "$DIR/tables.before"
sed -n '5,9p' "$DIR/before" | cut -d' ' -f2- | while IFS= read -r l; do printf '%s' "$l" | md5 -q 2>/dev/null || printf '%s' "$l" | md5sum | cut -d' ' -f1; done | LC_ALL=C sort > "$DIR/rel.got"
cmp -s "$DIR/rel.want" "$DIR/rel.got" || die "1. the copy's tables and views are not production's"
if [ "${PRINT_SHAPES:-}" = 1 ]; then sed -n '5,9p' "$DIR/before" | while IFS= read -r l; do echo "${l%% *} $(printf '%s' "${l#* }" | md5 -q)"; done; exit 0; fi
sql prod -1 -f "$MIG"; sql prod -1 -f "$MIG"
look prod > "$DIR/after"; tables prod > "$DIR/tables.after"
cmp "$DIR/before" "$DIR/after" || die "1. something changed on production's copy"
cmp "$DIR/tables.before" "$DIR/tables.after" || die "1. a table or view was touched"
echo "ok 1  production's copy: run twice, all 4 functions, 2 tables and 3 views are as before"

# ── 2 a database from this repo ──
sql postgres -c "CREATE DATABASE repo"; sql repo -f "$DIR/base.sql"; sql repo -f "$DIR/older.sql"
cat > "$DIR/spend.sql" <<'SQL'
TRUNCATE expenses, account_transactions, accounts;
INSERT INTO accounts (id, type) VALUES ('CASH', 'CASH'), ('BANK', 'BANK');
UPDATE accounts SET tenant_id = '11111111-1111-4111-8111-111111111111';
INSERT INTO expenses (id, tenant_id, amount, date, payment_method)
SELECT m, '11111111-1111-4111-8111-111111111111', 100, '2026-12-01', m FROM unnest(ARRAY['CASH', 'CARD', 'ADVANCE', 'ADJUSTMENT']) m;
SELECT string_agg(ref_id || '>' || account_id, ' ' ORDER BY ref_id) FROM account_transactions;
SQL
sql repo -c "CREATE TRIGGER t AFTER INSERT ON expenses FOR EACH ROW EXECUTE FUNCTION post_expense_to_ledger()"
[ "$(sql repo -f "$DIR/spend.sql")" = "ADJUSTMENT>BANK ADVANCE>BANK CARD>BANK CASH>CASH" ] || die "2. the older function posts otherwise"
sql repo -1 -f "$MIG"; look repo > "$DIR/repo.after"
cmp "$DIR/before" "$DIR/repo.after" || die "2. not the same as production"
[ "$(sql repo -f "$DIR/spend.sql")" = "CARD>BANK CASH>CASH" ] || die "2. an advance or a write-off still moves money"
echo "ok 2  the repo's older database: now equals production; before, an advance and a write-off went to the bank"

# ── 3 unknown things are refused ──
refused() { # name, change, words
  sql postgres -c "CREATE DATABASE $1 TEMPLATE prod"; sql "$1" -c "$2"; look "$1" > "$DIR/$1.before"
  sql "$1" -1 -f "$MIG" > "$DIR/$1.out" 2>&1 && die "3. $1 was accepted"
  grep -q "$3" "$DIR/$1.out" || { cat "$DIR/$1.out"; die "3. $1: other words"; }
  look "$1" > "$DIR/$1.after"; cmp "$DIR/$1.before" "$DIR/$1.after" || die "3. $1: something was written"
}
refused body "CREATE OR REPLACE FUNCTION gl_post_expenses() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END'" "re-record it"
refused two "CREATE FUNCTION process_payroll_run(int) RETURNS int LANGUAGE sql AS 'SELECT 1'" "more than one signature"
refused col "ALTER TABLE staff_advances ADD extra int" "staff_advances: columns"
refused pol "DROP POLICY staff_advances_select ON staff_advances" "staff_advances: columns"
refused view "DROP VIEW staff_advance_balances" "some are not"
refused inv "ALTER VIEW staff_advance_status SET (security_invoker = false)" "staff_advance_status: columns"
echo "ok 3  another body, a second signature, another column, policy, view or view right: refused, nothing written"
echo "ALL OK"
