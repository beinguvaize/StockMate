#!/bin/sh
# 20270281 (one stock place per van) on a throwaway local Postgres 17, never on Supabase: two makers at
# once before and after, what the refused one is told, what still goes through, a restore, run twice.
#
#   supabase/tests/one_place_per_van_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54363}
M="$(cd "$(dirname "$0")/../migrations" && pwd)/20270281_one_place_per_van.sql"
DIR=$(mktemp -d "${TMPDIR:-/tmp}/vanplace.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -v VERBOSITY=verbose -h 127.0.0.1 -p $PORT -U postgres -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }
is() { [ "$2" = "$3" ] || die "$1: '$2', not '$3'"; echo "ok $1"; }

$PSQL <<'SQL'
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN;
ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
CREATE FUNCTION is_restoring() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT COALESCE(current_setting('app.restoring', true), '') = 'on' $$;
CREATE TABLE inventory_locations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text NOT NULL,
  type text NOT NULL CHECK (type IN ('WAREHOUSE', 'VEHICLE')), reference_id text, tenant_id uuid NOT NULL,
  created_at timestamptz DEFAULT now(), updated_at timestamptz NOT NULL DEFAULT now(), deleted_at timestamptz);
-- the login sees nothing by itself: the rule must not depend on what a login may read
ALTER TABLE inventory_locations ENABLE ROW LEVEL SECURITY;
CREATE POLICY put ON inventory_locations FOR INSERT TO authenticated WITH CHECK (true);
SQL
A=00000000-0000-0000-0000-0000000000a1;  B=00000000-0000-0000-0000-0000000000a2
put() { echo "INSERT INTO inventory_locations (tenant_id, type, reference_id, name) VALUES ('$1', '$2', $3, 'x');"; }
live() { $PSQL -c "SELECT count(*) FROM inventory_locations WHERE reference_id = '$1' AND deleted_at IS NULL"; }
# Two logins look, see no place, and both make one; the first is still open when the second starts.
both() {
  $PSQL -c "BEGIN; SET ROLE authenticated; $(put $A VEHICLE "'$1'") SELECT pg_sleep(1.5); COMMIT;" > /dev/null &
  one=$!;  sleep 0.5
  $PSQL -c "SET ROLE authenticated; $(put $A VEHICLE "'$1'")" 2> "$DIR/second" || true
  wait $one
}
both v0;  is "before: two at once make two places" "$(live v0)" 2
$PSQL -1 -f "$M" 2>/dev/null;  $PSQL -1 -f "$M" 2>/dev/null
both v1;  is "after: one place" "$(live v1)" 1
grep -q '23505: This van already has its stock place. Try again.' "$DIR/second" || die "the second was told: $(cat "$DIR/second")"
grep -q 'VAN_PLACE_EXISTS' "$DIR/second" || die "no hint"
echo "ok the second is refused in plain words, with the hint"
$PSQL -c "BEGIN; $(put $A VEHICLE "'v2'") SELECT pg_sleep(1); ROLLBACK;" > /dev/null & one=$!; sleep 0.4
$PSQL -c "$(put $A VEHICLE "'v2'")"; wait $one
is "the first one gave up: the second makes it" "$(live v2)" 1

refused() { $PSQL -c "$2" 2>&1 | grep -q VAN_PLACE_EXISTS || die "$1 went through"; echo "ok refused: $1"; }
goes() { $PSQL -c "$2" > /dev/null || die "$1"; echo "ok goes through: $1"; }
goes "the same van id in another shop" "$(put $B VEHICLE "'v1'")"
goes "warehouses, as many as wanted (a sale makes one)" "$(put $A WAREHOUSE NULL) $(put $A WAREHOUSE NULL) $(put $A WAREHOUSE "'v1'")"
goes "a place of no van" "$(put $A VEHICLE NULL) $(put $A VEHICLE NULL)"
goes "a rename, also of one of two old places" "UPDATE inventory_locations SET name = 'y', reference_id = reference_id"
goes "a deleted place, then a new one" "UPDATE inventory_locations SET deleted_at = now() WHERE reference_id = 'v2'; $(put $A VEHICLE "'v2'")"
refused "the deleted one brought back beside it" "UPDATE inventory_locations SET deleted_at = NULL WHERE reference_id = 'v2' AND deleted_at IS NOT NULL"
refused "a place given to a van that has one" "UPDATE inventory_locations SET reference_id = 'v2' WHERE reference_id = 'v1' AND tenant_id = '$A' AND type = 'VEHICLE'"
refused "two in one insert" "INSERT INTO inventory_locations (tenant_id, type, reference_id, name) SELECT '$A', 'VEHICLE', 'v3', 'x' FROM generate_series(1, 2)"
goes "a restore of a file with two places" "BEGIN; SET LOCAL app.restoring = 'on'; $(put $A VEHICLE "'v4'") $(put $A VEHICLE "'v4'") COMMIT;"
is "both are back" "$(live v4)" 2
is "no login may call the function" "$($PSQL -c "SELECT has_function_privilege('authenticated', '_one_place_per_van()', 'EXECUTE')")" f
$PSQL -c "DROP TRIGGER trg_one_place_per_van ON inventory_locations; DROP FUNCTION _one_place_per_van();"
both v5;  is "undone: as before" "$(live v5)" 2
echo "ALL OK"
