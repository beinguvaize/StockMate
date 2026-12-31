#!/bin/sh
# 20270313 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
#   [NIGHT=folder] sh supabase/tests/confirm_upi_sale_amount_local.sh [port, default 54378]
# The test, two sends of one confirm at the same moment, the lock order, the guard, the undo and applying it again.
# 20270313 goes in after 20270237 and 20270259. Until those are in supabase/migrations, NIGHT names a folder with
# them and what they need (20270227 to 20270259), as [NN-]2027NNNN_name.sql.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd); PORT=${1:-54378}; NIGHT=${NIGHT:-}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/confirm-upi.XXXXXX"); export RULES_DB_DIR; R="$RULES_DB_DIR/repo"
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
mkdir -p "$R/supabase" "$R/scripts" "$R/tests"
cp -R "$ROOT/scripts/rules-db" "$R/scripts/"; cp -R "$ROOT/tests/fixtures" "$R/tests/"
cp -R "$ROOT/supabase/migrations" "$ROOT/supabase/reference" "$R/supabase/"
if [ -n "$NIGHT" ]; then for f in "$NIGHT"/*.sql; do b=$(basename "$f"); cp "$f" "$R/supabase/migrations/2027${b#*2027}"; done; fi
for n in 20270237 20270259; do ls "$R/supabase/migrations/$n"_*.sql > /dev/null 2>&1 || { echo "$n is not here: see NIGHT above"; exit 2; }; done
# the reference is production of today, so bodies that wait to go in differ from it. Nothing about money may stop.
sh "$R/scripts/rules-db/replay.sh" "$PORT" > /dev/null 2> "$RULES_DB_DIR/replay" || true
if grep -E '^> 20270(2[23]|24[0-5]|25[59]|313)' "$RULES_DB_DIR/replay"; then exit 1; fi
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
M="$HERE/../migrations/20270313_confirm_upi_sale_amount.sql"; U="$HERE/confirm_upi_sale_amount_undo.sql"; out="$RULES_DB_DIR/out"
md5() { q -c "SELECT string_agg(oid::regprocedure || ' ' || md5(prosrc) || ' ' || coalesce(proacl::text, ''), ';') FROM pg_proc WHERE proname = 'confirm_upi_sale'"; }

q -c "SELECT 1/(to_regprocedure('public.confirm_upi_sale(text,numeric)') IS NOT NULL)::int" > /dev/null || die "20270313 is not there after the replay"
q -f "$HERE/confirm_upi_sale_amount_test.sql" > "$out" 2>&1 || true
grep -q 'ALL OK 13 parts' "$out" || die "$(cat "$out")"
echo "ok 1  $(grep -o 'ALL OK 13 parts.*' "$out")"

# one bill, confirmed twice at the same moment: booked once
T=00000000-0000-4000-8000-0000000000a1; O=00000000-0000-4000-8000-0000000000a2
as="SELECT set_config('request.jwt.claims', '{\"sub\":\"$O\",\"role\":\"authenticated\"}', false), set_config('request.jwt.claim.sub', '$O', false), set_config('request.jwt.claim.role', 'authenticated', false)"
q -c "SET session_replication_role = replica" -c "INSERT INTO public.tenants (id, name, plan, status) VALUES ('$T', 'x', 'PRO', 'ACTIVE')" \
  -c "INSERT INTO public.users (id, name, tenant_id, roles) VALUES ('$O', 'o', '$T', ARRAY['OWNER'])" \
  -c "INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('TWO-U', '$T', 'UPI', 'UPI', 0, true)" \
  -c "INSERT INTO public.sales (id, tenant_id, items, \"totalAmount\", \"paidAmount\", \"paymentMethod\", \"paymentStatus\", date) VALUES ('TWO-S', '$T', '[]', 100, 0, 'UPI', 'PENDING', '2026-12-10')"
q -c "ALTER TABLE public.sales DISABLE TRIGGER trg_gl_sales" -c "ALTER TABLE public.account_transactions DISABLE TRIGGER USER"
q -c "$as" -c "BEGIN" -c "SELECT public.confirm_upi_sale('TWO-S', 40)" -c "SELECT pg_sleep(2)" -c "COMMIT" > "$RULES_DB_DIR/a" 2>&1 & one=$!
sleep 1; q -c "$as" -c "SELECT public.confirm_upi_sale('TWO-S', 40)" > "$RULES_DB_DIR/b" 2>&1 || die "$(cat "$RULES_DB_DIR/b")"
wait $one || die "$(cat "$RULES_DB_DIR/a")"
grep -q '"changed": true' "$RULES_DB_DIR/a" && grep -q '"changed": false' "$RULES_DB_DIR/b" || die "two at once: $(cat "$RULES_DB_DIR/a" "$RULES_DB_DIR/b")"
[ "$(q -c "SELECT count(*) || ' ' || trim_scale(sum(amount)) FROM public.account_transactions WHERE ref_id = 'TWO-S'")" = "1 40" ] || die "two at once: $(q -c "SELECT count(*), sum(amount) FROM public.account_transactions WHERE ref_id = 'TWO-S'")"
echo "ok 2  one bill confirmed twice at once: one cash line"

# somebody holds the client and then wants the bill, as edit_sale does: the confirm waits outside, no deadlock
q -c "SET session_replication_role = replica" -c "INSERT INTO public.clients (id, tenant_id, name) VALUES ('TWO-C', '$T', 'c')" \
  -c "INSERT INTO public.sales (id, tenant_id, \"shopId\", items, \"totalAmount\", \"paidAmount\", \"paymentMethod\", \"paymentStatus\", date) VALUES ('TWO-L', '$T', 'TWO-C', '[]', 100, 0, 'UPI', 'PENDING', '2026-12-10')"
q -c "BEGIN" -c "SELECT public._lock_client('$T', 'TWO-C')" -c "SELECT pg_sleep(2)" -c "SELECT id FROM public.sales WHERE id = 'TWO-L' FOR UPDATE" -c "COMMIT" > "$RULES_DB_DIR/a" 2>&1 & one=$!
sleep 1; q -c "$as" -c "SELECT public.confirm_upi_sale('TWO-L', 40)" > "$RULES_DB_DIR/b" 2>&1 || die "lock order: $(cat "$RULES_DB_DIR/b")"
wait $one || die "lock order: $(cat "$RULES_DB_DIR/a")"
echo "ok 3  the client is locked before the bill: no deadlock"

now=$(md5)
q -f "$M" > "$out" 2>&1 && die "a second apply went through"
grep -q 'needs 20270226' "$out" || die "second apply: $(cat "$out")"
[ "$(md5)" = "$now" ] || die "the refused apply changed something"
q -f "$U" > /dev/null
case "$(md5)" in "confirm_upi_sale(text) 91b279bf1565f52a2e6a37955ba40899 "*) ;; *) die "undo: $(md5)";; esac
# without 20270237 it refuses, and the function that is there stays
q -c "BEGIN" -c "DO \$\$ BEGIN EXECUTE regexp_replace(pg_get_functiondef('public.confirm_upi_sale(text)'::regprocedure), '20270237', 'x', 'g'); END \$\$" -f "$M" > "$out" 2>&1 && die "applied without 20270237"
grep -q 'needs 20270237' "$out" || die "without 20270237: $(cat "$out")"
q -f "$M" > /dev/null
[ "$(md5)" = "$now" ] || die "applied again it is not the same"
echo "ok 4  a second apply is refused; the undo gives 20270237's function back exactly; refused without 20270237; applied again the same"
echo "ALL OK"
