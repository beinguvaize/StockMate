#!/bin/sh
# 20270280 (staff_names) on a throwaway local Postgres 17, never on Supabase: what the view shows, to
# whom, that nobody can write through it, that it runs twice.
#
#   supabase/tests/staff_names_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54363}
M="$(cd "$(dirname "$0")/../migrations" && pwd)/20270280_staff_names.sql"
DIR=$(mktemp -d "${TMPDIR:-/tmp}/staffnames.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }
is() { [ "$2" = "$3" ] || die "$1: $2, not $3"; echo "ok $1"; }

$PSQL <<'SQL'
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN;
-- as on Supabase: a new table or view is open to the API roles until it is closed
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO anon, authenticated, service_role;
CREATE FUNCTION current_tenant_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULLIF(current_setting('test.shop', true), '')::uuid $$;
CREATE FUNCTION is_global_admin() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT COALESCE(current_setting('test.admin', true), '') = 'on' $$;
CREATE TABLE employees (id text PRIMARY KEY, tenant_id uuid, name text, position text, status text, user_id text, salary numeric, bank_account text, phone text, updated_at timestamptz DEFAULT now(), deleted_at timestamptz);
ALTER TABLE employees ENABLE ROW LEVEL SECURITY;
INSERT INTO employees (id, tenant_id, name, position, status, user_id, salary, bank_account, phone, deleted_at) VALUES
  ('e1', '00000000-0000-0000-0000-0000000000a1', 'One', 'Driver', 'ACTIVE', 'u1', 100, 'b', 'p', NULL),
  ('e2', '00000000-0000-0000-0000-0000000000a1', 'Two', NULL, 'ACTIVE', NULL, 100, 'b', 'p', now()),
  ('e3', '00000000-0000-0000-0000-0000000000a2', 'Three', 'Driver', 'ACTIVE', 'u3', 100, 'b', 'p', NULL);
SQL
$PSQL -1 -f "$M";  $PSQL -1 -f "$M"
as() { $PSQL -c "SET test.shop = '$2'" -c "SET test.admin = '$3'" -c "SET ROLE $1" -c "$4" 2>&1 || true; }
A=00000000-0000-0000-0000-0000000000a1
ALL="SELECT string_agg(id, ',' ORDER BY id) FROM staff_names"
is "a signed-in user sees the own shop's staff, removed ones marked" "$(as authenticated $A '' "SELECT string_agg(id || (deleted_at IS NOT NULL), ',' ORDER BY id) FROM staff_names")" "e1false,e2true"
is "no shop, no rows" "$(as authenticated '' '' "$ALL")" ""
is "a global admin sees every shop" "$(as authenticated '' on "$ALL")" "e1,e2,e3"
is "names only" "$(as authenticated $A '' "SELECT to_jsonb(s) - 'updated_at' FROM staff_names s WHERE id = 'e1'")" '{"id": "e1", "name": "One", "status": "ACTIVE", "user_id": "u1", "position": "Driver", "tenant_id": "00000000-0000-0000-0000-0000000000a1", "deleted_at": null}'
for q in "INSERT INTO staff_names (id) VALUES ('x')" "UPDATE staff_names SET name = 'x'" "DELETE FROM staff_names"; do
  as authenticated $A '' "$q" | grep -q 'permission denied' || die "$q went through"; done
echo "ok nobody writes through it"
as anon $A '' "$ALL" | grep -q 'permission denied' || die "it opens without signing in"
echo "ok closed without signing in"
$PSQL -c "DROP VIEW staff_names"
is "undone" "$($PSQL -c "SELECT count(*) FROM pg_views WHERE viewname = 'staff_names'")" 0
echo "ALL OK"
