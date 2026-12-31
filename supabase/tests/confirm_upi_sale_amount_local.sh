#!/bin/sh
# 20270313 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
#   sh supabase/tests/confirm_upi_sale_amount_local.sh [port, default 54378]
# The test, two sends of one confirm at the same moment, the guard, the undo and applying it again.
# Not in the local copy: the till's "may this login sell" check, so it says yes here to everyone.
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54378}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/confirm-upi.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
# the reference is production; until 20270225 is there, its two functions differ, and only those
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > /dev/null 2> "$RULES_DB_DIR/replay" ||
  [ "$(cat "$RULES_DB_DIR/replay")" = "not the body in supabase/reference: edit_sale, post_sale_to_ledger" ] ||
  { cat "$RULES_DB_DIR/replay"; exit 1; }
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
M="$HERE/../migrations/20270313_confirm_upi_sale_amount.sql"; U="$HERE/confirm_upi_sale_amount_undo.sql"; out="$RULES_DB_DIR/out"
md5() { q -c "SELECT string_agg(oid::regprocedure || ' ' || md5(prosrc) || ' ' || coalesce(proacl::text, ''), ';') FROM pg_proc WHERE proname = 'confirm_upi_sale'"; }

q -c "SELECT 1/(to_regprocedure('public.confirm_upi_sale(text,numeric)') IS NOT NULL)::int" > /dev/null || die "20270313 is not there after the replay"
if [ -z "$(q -c "SELECT to_regprocedure('public._till_user_can_sell(uuid,text)')")" ]; then
  q -c "CREATE FUNCTION public._till_user_can_sell(uuid, text) RETURNS boolean LANGUAGE sql AS 'SELECT true'"
fi
q -f "$HERE/confirm_upi_sale_amount_test.sql" > "$out" 2>&1 || true
grep -q 'ALL OK 8 parts' "$out" || die "$(cat "$out")"
echo "ok 1  $(grep -o 'ALL OK 8 parts.*' "$out")"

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

now=$(md5)
q -f "$M" > "$out" 2>&1 && die "a second apply went through"
grep -q 'needs 20270226' "$out" || die "second apply: $(cat "$out")"
[ "$(md5)" = "$now" ] || die "the refused apply changed something"
q -f "$U" > /dev/null
case "$(md5)" in "confirm_upi_sale(text) fe4aa48c5c5ded9d5bd6d134513f4b2c "*) ;; *) die "undo: $(md5)";; esac
q -1 -f "$M" > /dev/null
[ "$(md5)" = "$now" ] || die "applied again it is not the same"
echo "ok 3  a second apply is refused; the undo gives 20270226 back; applied again the same"
echo "ALL OK"
