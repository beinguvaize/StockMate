#!/bin/sh
# 20270308 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh deletion_requests_local.sh [port]
#   1. deletion_requests_test.sql   2. two connections: two owners ask for the shop at once, two owners
#   ask for their own login at once, eight codes at once   3. the undo refuses while a request waits,
#   waits for one being made, gives up soon on a busy tenants table, gives back what was there, and the migration applies again
set -eu
unset PGHOSTADDR PGSERVICE PGSERVICEFILE PGOPTIONS
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54373}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/deletion.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > /dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
M="$HERE/../migrations/20270308_deletion_requests.sql"; U="$HERE/deletion_requests_undo.sql"; out="$RULES_DB_DIR/out"

# the local copy has no vault and no pg_net: stand-ins, for the job's key and the job itself
q -c "CREATE SCHEMA vault" -c "CREATE TABLE vault.decrypted_secrets (name text, decrypted_secret text)" -c "CREATE SCHEMA net" \
  -c "CREATE TABLE net.calls (url text, headers jsonb, body jsonb)" \
  -c "CREATE FUNCTION net.http_post(url text, headers jsonb, body jsonb, timeout_milliseconds int) RETURNS bigint LANGUAGE sql AS 'INSERT INTO net.calls VALUES (\$1, \$2, \$3) RETURNING 1::bigint'"

q -f "$HERE/deletion_requests_test.sql" > "$out" 2>&1 || true
grep -q 'ALL OK 7 parts' "$out" || die "$(grep -m2 'ERROR' "$out")"
echo "ok 1  $(grep -m1 -o 'ALL OK.*' "$out")"

T=00000000-0000-4000-8000-0000000000a1; A=00000000-0000-4000-8000-0000000000b1; B=00000000-0000-4000-8000-0000000000b2
q -c "INSERT INTO public.tenants (id, name) VALUES ('$T', 'Two owners')" \
  -c "INSERT INTO public.users (id, name, roles, status, tenant_id) VALUES ('$A', 'A', '{OWNER}', 'ACTIVE', '$T'), ('$B', 'B', '{OWNER}', 'ACTIVE', '$T')"
# $1 login  $2 kind  $3 what to print
ask() { q -c "BEGIN" -c "SELECT public._deletion_ask('$1', '$2', 'Two owners', gen_random_uuid(), 'APP')$3" -c "SELECT pg_sleep($4)" -c "COMMIT"; }
ask "$A" SHOP "->'request'->>'id'" 2 > "$RULES_DB_DIR/a" & one=$!
sleep 1; ask "$B" SHOP "->'request'->>'id'" 0 > "$RULES_DB_DIR/b"; wait $one
[ "$(head -1 "$RULES_DB_DIR/a")" = "$(head -1 "$RULES_DB_DIR/b")" ] || die "two shop requests"
ask "$A" LOGIN "->>'ok'" 2 > "$RULES_DB_DIR/a" & one=$!
sleep 1; ask "$B" LOGIN "->>'code'" 0 > "$RULES_DB_DIR/b"; wait $one
[ "$(head -1 "$RULES_DB_DIR/a") $(head -1 "$RULES_DB_DIR/b")" = "true LAST_OWNER" ] || die "both owners may go: $(cat "$RULES_DB_DIR/a" "$RULES_DB_DIR/b")"
pids=''; for i in 1 2 3 4 5 6 7 8; do q -c "SELECT public.deletion_code_start('a@example.test', 'h', 'ip', 'c')->>'status'" > "$RULES_DB_DIR/c$i" & pids="$pids $!"; done
for p in $pids; do wait "$p"; done
[ "$(cat "$RULES_DB_DIR"/c[1-8] | sort | uniq -c | tr -s ' ' | tr '\n' ',')" = " 7 minute, 1 ok," ] || die "eight codes at once"
# the mail job: nothing without the address in the vault, then one call with the key while a mail waits
sed -n '/\$job\$/,/\$job\$/p' "$M" | sed 's/.*\$job\$.*//' > "$RULES_DB_DIR/job.sql"
key=$(printf 'k%.0s' $(seq 1 40))
q -f "$RULES_DB_DIR/job.sql"; n0=$(q -c "SELECT count(*) FROM net.calls")
q -c "INSERT INTO vault.decrypted_secrets VALUES ('account_deletion_url', 'http://127.0.0.1/x'), ('account_deletion_cron_secret', '$key')"
q -f "$RULES_DB_DIR/job.sql" > /dev/null; n1=$(q -c "SELECT count(*) || (max(headers->>'x-cron-secret') = '$key')::text FROM net.calls")
q -c "SELECT count(*) FROM (SELECT public.deletion_mails_due(50)) x" > /dev/null
q -f "$RULES_DB_DIR/job.sql" > /dev/null; n2=$(q -c "SELECT count(*) FROM net.calls")
[ "$n0 $n1 $n2" = "0 1true 1" ] || die "the mail job: $n0 $n1 $n2"
[ "$(q -c "SELECT public.deletion_cron_secret_ok('$key'), public.deletion_cron_secret_ok('wrong$key'), public.deletion_cron_secret_ok(NULL)")" = "t|f|f" ] || die "the job's key"
# take back against the two jobs, 40 times each: nobody is thrown out by a deadlock
for job in "SELECT public.deletion_mails_due(50)" "SELECT public.deletion_housekeeping()"; do for i in $(seq 1 40); do
  q -c "DELETE FROM public.deletion_requests" -c "SELECT public._deletion_ask('$A', 'SHOP', 'Two owners', gen_random_uuid(), 'APP')" \
    -c "UPDATE public.deletion_mails SET created_at = now() - interval '8 days'" > /dev/null
  q -c "SELECT public.deletion_take_back_by_link(id) FROM public.deletion_requests" > "$RULES_DB_DIR/a" 2>&1 & one=$!
  q -c "$job" > "$RULES_DB_DIR/b" 2>&1 || true; wait $one || true
  if grep -q ERROR "$RULES_DB_DIR/a" "$RULES_DB_DIR/b"; then die "$job: $(cat "$RULES_DB_DIR/a" "$RULES_DB_DIR/b")"; fi
done; done
q -c "DELETE FROM public.deletion_requests" -c "SELECT public._deletion_ask('$A', 'SHOP', 'Two owners', gen_random_uuid(), 'APP')" > /dev/null
echo "ok 2  two owners at once: one request; both leaving at once: one may; eight codes at once: one; the mail job calls only when it should; take back and the jobs at once: no deadlock"

q -f "$U" > "$out" 2>&1 && die "the undo ran over a waiting request"
grep -q 'not taken back; nothing changed' "$out" || die "$(cat "$out")"
q -c "DELETE FROM public.deletion_requests" -c "DELETE FROM public.deletion_codes"
# a request being made as the undo starts: it waits for it, and then refuses
q -c "BEGIN" -c "SELECT public._deletion_ask('$A', 'SHOP', 'Two owners', gen_random_uuid(), 'APP')" -c "SELECT pg_sleep(1.5)" -c "COMMIT" > /dev/null & one=$!
sleep 0.5; q -f "$U" > "$out" 2>&1 && die "the undo dropped a request made as it started"
grep -q 'not taken back; nothing changed' "$out" || die "$(cat "$out")"
wait $one; q -c "DELETE FROM public.deletion_requests"
# a busy tenants table: the undo gives up soon and does not hold the shop's reads up
q -c "BEGIN" -c "SELECT count(*) FROM public.tenants" -c "SELECT pg_sleep(6)" -c "COMMIT" > /dev/null & one=$!
sleep 1; q -f "$U" > "$out" 2>&1 && die "the undo did not give up"
grep -q 'lock timeout' "$out" || die "undo on a busy table: $(cat "$out")"
kill -0 $one 2>/dev/null || die "the undo waited as long as the reader"
wait $one
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || COALESCE(proacl::text, '') FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1" \
            -c "SELECT relname, relacl FROM pg_class WHERE relnamespace = 'public'::regnamespace ORDER BY 1"; }
defs > "$RULES_DB_DIR/with"; q -f "$U"; defs > "$RULES_DB_DIR/without"
left=$(grep deletion "$RULES_DB_DIR/without" | grep -v "^sync_deletions" || true); [ -z "$left" ] || die "the undo left: $left"
q -c "SELECT public.shop_backup_excluded()" | grep -q deletion && die "the undo left the backup list"
q -c "BEGIN" -f "$M" -c "COMMIT" 2>/dev/null; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
echo "ok 3  the undo refuses over a waiting request; undone, and applied again the same"
echo "ALL OK"
