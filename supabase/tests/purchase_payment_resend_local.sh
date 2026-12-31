#!/bin/sh
# 20270302 on a throwaway local Postgres 17 with every migration of the repo (scripts/rules-db/replay.sh).
# Never on Supabase. usage: sh purchase_payment_resend_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54371}
RULES_DB_DIR=$(mktemp -d "${TMPDIR:-/tmp}/payresend.XXXXXX"); export RULES_DB_DIR
trap 'sh "$HERE/../../scripts/rules-db/replay.sh" stop; rm -rf "$RULES_DB_DIR"' EXIT INT TERM
# supabase/reference gets the new body after the apply; until then the replay ends on that one line, with the database up
sh "$HERE/../../scripts/rules-db/replay.sh" "$PORT" > "$RULES_DB_DIR/replay.log" 2>&1 \
  || [ "$(cat "$RULES_DB_DIR/replay.log")" = 'not the body in supabase/reference: settle_purchase_payment' ] || { cat "$RULES_DB_DIR/replay.log"; exit 1; }
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAILED: $*"; exit 1; }
defs() { q -c "SELECT oid::regprocedure || ' ' || md5(prosrc) || ' ' || proowner::regrole || ' ' || COALESCE(proacl::text, '') || ' ' || COALESCE(proconfig::text, '') || ' ' || provolatile::text || prosecdef::text FROM pg_proc WHERE pronamespace = 'public'::regnamespace ORDER BY 1"; }
M="$HERE/../migrations/20270302_purchase_payment_resend.sql"; U="$HERE/purchase_payment_resend_undo.sql"; T="$HERE/purchase_payment_resend_test.sql"
out="$RULES_DB_DIR/out"

defs > "$RULES_DB_DIR/with"
q -f "$M" > "$out" 2>&1 && die "it ran twice"
grep -q 'is not a body this was written for' "$out" || die "$(cat "$out")"
q -f "$U"; defs > "$RULES_DB_DIR/without"
[ "$(diff "$RULES_DB_DIR/with" "$RULES_DB_DIR/without" | grep -c '^<')" = 1 ] || die "more than one function differs"
q -f "$T" > "$out" 2>&1 || true
grep -q 'FAIL 2: 23505' "$out" || die "without the migration the test should fail: $(grep -m1 ERROR "$out")"
q -f "$M"; defs | cmp -s - "$RULES_DB_DIR/with" || die "applied after the undo it is not the same"
q -f "$T" > "$out" 2>&1 || true
grep -q 'ALL OK purchase_payment_resend' "$out" || die "$(grep -m1 ERROR "$out")"

# the same payment twice at once: the second waits for the first, then answers the same
SHOP=00000000-0000-0000-0000-0000000000aa
q <<SQL
INSERT INTO public.tenants (id, name, plan, status) VALUES ('$SHOP', 'at once', 'PRO', 'ACTIVE');
INSERT INTO public.gl_accounts (tenant_id, code, name, type, category, normal_balance)
SELECT '$SHOP', v.c, v.c, v.y, v.y, v.n FROM (VALUES ('1000', 'ASSET', 'DEBIT'), ('1200', 'ASSET', 'DEBIT'), ('1250', 'ASSET', 'DEBIT'), ('2000', 'LIABILITY', 'CREDIT')) v(c, y, n)
 WHERE NOT EXISTS (SELECT 1 FROM public.gl_accounts WHERE tenant_id = '$SHOP' AND code = v.c);
INSERT INTO public.users (id, name, tenant_id, roles) VALUES ('$SHOP', 'owner', '$SHOP', ARRAY['OWNER']);
INSERT INTO public.accounts (id, tenant_id, name, type, opening_balance, is_default) VALUES ('PPA-CASH', '$SHOP', 'Cash', 'CASH', 0, true);
INSERT INTO public.suppliers (id, tenant_id, name, balance) VALUES ('PPA-S', '$SHOP', 'One', 500);
INSERT INTO public.purchases (id, tenant_id, supplier_id, supplier_name, date, payment_type, total_amount, paid_amount) VALUES ('PPA-B', '$SHOP', 'PPA-S', 'One', '2026-12-01', 'CREDIT', 500, 0);
UPDATE public.suppliers SET balance = 500 WHERE id = 'PPA-S';
SQL
pay="SET request.jwt.claims = '{\"sub\":\"$SHOP\",\"role\":\"authenticated\"}'; SET request.jwt.claim.sub = '$SHOP'; BEGIN; SELECT public.settle_purchase_payment('PPA-1', '$SHOP', 'PPA-S', 'PPA-B', 500, 'CASH', '2026-12-05');"
q -c "$pay SELECT pg_sleep(1.5); COMMIT;" > "$RULES_DB_DIR/a" 2>&1 & A=$!
sleep 0.6
q -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'" | grep -qx 1 || die "at once: the first is not holding the supplier: $(cat "$RULES_DB_DIR/a")"
q -c "$pay COMMIT;" > "$RULES_DB_DIR/b" 2>&1 || die "at once: the second was refused: $(cat "$RULES_DB_DIR/b")"
wait "$A" || die "at once: $(cat "$RULES_DB_DIR/a")"
got=$(q -c "SELECT (SELECT paid_amount::int FROM public.purchases WHERE id = 'PPA-B') || ' ' || (SELECT balance::int FROM public.suppliers WHERE id = 'PPA-S') || ' ' || (SELECT count(*) FROM public.supplier_payments WHERE tenant_id = '$SHOP') || ' ' || (SELECT count(*) FROM public.account_transactions WHERE tenant_id = '$SHOP')")
[ "$got" = '500 0 1 1' ] || die "at once: $got"
echo "ALL OK: fails without it, passes with it, two at once are one payment, undone exactly, one function changed"
