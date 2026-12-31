#!/bin/sh
# 20270312 (what kind of business a shop is) on a throwaway copy of production's functions,
# built by scripts/rules-db/replay.sh. Never on Supabase.
#
#   1. applied: no shop changes
#   2. the preview says what shows, hides and stays, and writes nothing
#   3. applied for real: the owner's switches and the shop's data stay
#   4. refused, each with its code: not the owner, another shop, unknown, not ready
#   5. one switch: on, off, the same as the default, back to the default, not in the plan
#   6. two changes at the same moment: both are kept
#   7. rights, run twice, the check file, undone
#
#   supabase/tests/business_kinds_local.sh [port, default 54379]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); ROOT=$(cd "$HERE/../.." && pwd)
PORT=${1:-54379}
DIR=$(mktemp -d "${TMPDIR:-/tmp}/kinds.XXXXXX"); export RULES_DB_DIR="$DIR/db"
cleanup() { sh "$ROOT/scripts/rules-db/replay.sh" stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
sh "$ROOT/scripts/rules-db/replay.sh" "$PORT" >/dev/null
q() { /Applications/Postgres.app/Contents/Versions/17/bin/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d rules "$@"; }
die() { echo "FAIL $*" >&2; exit 1; }
M="$ROOT/supabase/migrations/20270312_business_kinds.sql"; UNDO="$HERE/business_kinds_undo.sql"; CHECK="$HERE/business_kinds_check.sql"
q -1 -f "$UNDO" 2>/dev/null; q -c "ALTER TABLE public.tenants DROP COLUMN IF EXISTS sells"   # the copy has it already; back to the day before
# how plans rank, which the copy does not have
sed -n '/^CREATE OR REPLACE FUNCTION public\.plan_rank/,/^\$\$;/p' "$ROOT/supabase/migrations/20260904_plan_gate_knows_current_plans.sql" > "$DIR/rank.sql"
[ -s "$DIR/rank.sql" ] || die "plan_rank not found in 20260904"
q -f "$DIR/rank.sql"

q <<'SQL'
SET client_min_messages = warning;
CREATE TABLE IF NOT EXISTS public.payroll (tenant_id uuid, created_at timestamptz);  -- the plan rule reads them; not in the copy
CREATE TABLE IF NOT EXISTS public.attendance (tenant_id uuid, created_at timestamptz);
CREATE SCHEMA t;  GRANT USAGE ON SCHEMA t TO authenticated;
CREATE FUNCTION t.id(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT md5('shop ' || n)::uuid $$;
CREATE FUNCTION t.want(what text, got text, expected text) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  IF got IS DISTINCT FROM expected THEN RAISE EXCEPTION E'FAIL %\ngot:      %\nexpected: %', what, got, expected; END IF; END $$;
CREATE FUNCTION t.shop(n text, kind text, own jsonb, plan text DEFAULT 'PRO') RETURNS void LANGUAGE sql AS $$
  INSERT INTO public.tenants (id, name, plan, status, business_type, modules) VALUES (t.id(n), n, plan, 'ACTIVE', kind, own);
  INSERT INTO public.users (id, tenant_id, roles) VALUES (t.id('owner ' || n)::text, t.id(n), '{OWNER}'), (t.id('staff ' || n)::text, t.id(n), '{STAFF}'); $$;
-- one call as that person, with the rights an app has: the answer, or the code and the words
CREATE FUNCTION t.call(who text, sql text) RETURNS text LANGUAGE plpgsql AS $$ DECLARE r text; h text; BEGIN
  PERFORM set_config('request.jwt.claim.sub', t.id(who)::text, true), set_config('request.jwt.claims', jsonb_build_object('sub', t.id(who), 'role', 'authenticated')::text, true);
  SET LOCAL ROLE authenticated;
  EXECUTE 'SELECT public.' || sql INTO r;
  RESET ROLE;  RETURN r;
EXCEPTION WHEN OTHERS THEN GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT;  RETURN concat_ws(' ', SQLSTATE, h, SQLERRM); END $$;
CREATE FUNCTION t.row(n text) RETURNS text LANGUAGE sql AS $$ SELECT concat_ws(' ', business_type, COALESCE(to_jsonb(x) ->> 'sells', '-'), modules) FROM public.tenants x WHERE id = t.id(n) $$;
CREATE FUNCTION t.lists(j text) RETURNS text LANGUAGE sql AS $$ SELECT CASE WHEN j NOT LIKE '{%' THEN j ELSE concat_ws(' | ', 'show ' || (j::jsonb ->> 'show'), 'hide ' || (j::jsonb ->> 'hide'), 'stay ' || (j::jsonb ->> 'stay'), 'own ' || (j::jsonb ->> 'set_by_owner'), 'plan ' || (j::jsonb ->> 'needs_plan')) END $$;
SELECT t.shop('shop', 'RETAIL', '{}');
SELECT t.shop('own', 'RETAIL', '{"vehicles": true, "payroll": false, "pos": false}');
SELECT t.shop('free', 'RETAIL', '{}', 'FREE');
SELECT t.shop('salon', 'SERVICES', '{"supermarket": true}');
INSERT INTO public.vehicles (id, tenant_id, name) VALUES ('V1', t.id('shop'), 'Van');
SQL
ROWS="SELECT md5(string_agg((to_jsonb(x) - 'sells')::text, '' ORDER BY id)) FROM public.tenants x"
R0=$(q -c "$ROWS"); C0=$(q -f "$CHECK")
q -1 -f "$M" 2>/dev/null
[ "$(q -c "$ROWS")" = "$R0" ] || die "1. a shop changed"
[ "$(q -c "SELECT count(*) FROM public.tenants WHERE sells IS NOT NULL")" = 0 ] || die "1. sells"
echo "ok 1  applied: no shop changes"

q <<'SQL'
SELECT t.want('2. to grocery', t.lists(t.call('owner shop', $$change_business_type('RETAIL', 'grocery')$$)),
  'show ["supermarket"] | hide ["manufacturing", "vehicles"] | stay ["inventory", "payroll"] | own [] | plan []');
SELECT t.want('2. to wholesale', t.lists(t.call('owner shop', $$change_business_type('wholesale')$$)),
  'show [] | hide [] | stay ["inventory", "manufacturing", "payroll", "vehicles"] | own [] | plan []');
SELECT t.want('2. the owner set vehicles by hand', t.lists(t.call('owner own', $$change_business_type('RETAIL', 'grocery')$$)),
  'show ["supermarket"] | hide ["manufacturing"] | stay ["inventory", "vehicles"] | own ["payroll", "vehicles"] | plan []');
SELECT t.want('2. what the plan leaves out is said', ((t.call('owner free', $$change_business_type('WHOLESALE')$$)::jsonb -> 'needs_plan') ? 'vehicles')::text, 'true');
SELECT t.want('2. nothing written', concat_ws(' / ', t.row('shop'), t.row('own')), 'RETAIL - {} / RETAIL - {"pos": false, "payroll": false, "vehicles": true}');

SELECT t.want('3. applied', t.call('owner own', $$change_business_type('RETAIL', 'grocery', true)$$)::jsonb ->> 'applied', 'true');
SELECT t.want('3. the row', t.row('own'), 'RETAIL grocery {"pos": false, "payroll": false, "vehicles": true}');
SELECT t.want('3. van / wholesale has no sells', t.call('owner shop', $$change_business_type('WHOLESALE', 'grocery', true)$$)::jsonb ->> 'type', 'WHOLESALE');
SELECT t.want('3. the row', t.row('shop'), 'WHOLESALE - {}');
SELECT t.want('3. to a grocery: the van stays in the data', t.call('owner shop', $$change_business_type('RETAIL', 'grocery', true)$$)::jsonb ->> 'hide' || (SELECT name FROM public.vehicles WHERE id = 'V1' AND deleted_at IS NULL), '["manufacturing", "vehicles"]Van');
SELECT t.want('3. services stays services', t.call('owner salon', $$change_business_type('SERVICES', NULL, true)$$)::jsonb ->> 'type', 'SERVICES');
SELECT t.want('3. services to a shop', t.lists(t.call('owner salon', $$change_business_type('RETAIL', 'other', true)$$)),
  'show ["manufacturing", "vehicles"] | hide ["appointments"] | stay ["inventory", "payroll", "supermarket"] | own ["supermarket"] | plan []');

SELECT t.want('4. and not back', t.call('owner salon', $$change_business_type('SERVICES', NULL, true)$$), '22023 KIND_NOT_READY Services is coming soon. Choose Shop or Van / wholesale for now.');
SELECT t.want('4. restaurant', t.call('owner shop', $$change_business_type('RESTAURANT')$$), '22023 KIND_NOT_READY Restaurant is coming soon. Choose Shop or Van / wholesale for now.');
SELECT t.want('4. unknown ' || a, t.call('owner shop', 'change_business_type(' || a || ')'), '22023 KIND_UNKNOWN This kind of business is not known. Update the app and choose again.')
  FROM unnest(ARRAY['''JEWELS''', 'NULL', '''''', '''RETAIL'', ''jewels''']) a;
SELECT t.want('4. ' || who || ' ' || f, t.call(who, f), '42501 NOT_OWNER Only the owner of the shop can change this.')
  FROM unnest(ARRAY['staff shop', 'nobody']) who, unnest(ARRAY['change_business_type(''RETAIL'', NULL, true)', 'set_shop_switch(''vehicles'', true)']) f;
SELECT t.want('4. unknown switch ' || a, t.call('owner shop', 'set_shop_switch(' || a || ', true)'), '22023 SWITCH_UNKNOWN This switch is not known. Update the app and try again.')
  FROM unnest(ARRAY['''pos''', '''tables''', '''x''', 'NULL']) a;
SELECT t.want('4. nothing changed', concat_ws(' / ', t.row('shop'), t.row('salon')), 'RETAIL grocery {} / RETAIL other {"supermarket": true}');

SELECT t.want('5. on', t.call('owner shop', $$set_shop_switch('vehicles', true)$$), '{"on": true, "key": "vehicles", "modules": {"vehicles": true}, "needs_plan": [], "set_by_owner": true}');
SELECT t.want('5. the same as the default is kept too', t.call('owner shop', $$set_shop_switch('supermarket', true)$$)::jsonb ->> 'modules', '{"vehicles": true, "supermarket": true}');
SELECT t.want('5. so it stays when the type changes', t.lists(t.call('owner shop', $$change_business_type('RETAIL', 'hardware')$$)),
  'show [] | hide [] | stay ["inventory", "payroll", "supermarket", "vehicles"] | own ["supermarket", "vehicles"] | plan []');
SELECT t.want('5. off', t.call('owner shop', $$set_shop_switch('vehicles', false)$$)::jsonb ->> 'modules', '{"vehicles": false, "supermarket": true}');
SELECT t.want('5. the default again', t.call('owner shop', $$set_shop_switch('vehicles', NULL)$$), '{"on": false, "key": "vehicles", "modules": {"supermarket": true}, "needs_plan": [], "set_by_owner": false}');
SELECT t.want('5. on, but not in the plan', t.call('owner free', $$set_shop_switch('vehicles', true)$$), '{"on": true, "key": "vehicles", "modules": {"vehicles": true}, "needs_plan": ["vehicles"], "set_by_owner": true}');
SELECT t.want('5. an older dead switch is left alone', t.call('owner own', $$set_shop_switch('payroll', NULL)$$)::jsonb ->> 'modules' || t.row('own'), '{"vehicles": true}RETAIL grocery {"pos": false, "vehicles": true}');
SQL
echo "ok 2  the preview: show, hide, stay, the owner's own, not in the plan; nothing written"
echo "ok 3  applied: the owner's switches and the shop's data stay"
echo "ok 4  refused: not the owner, no shop, unknown, not ready"
echo "ok 5  one switch: on, off, as the default, the default again, not in the plan"

q -c "BEGIN; SELECT t.call('owner own', \$\$set_shop_switch('payroll', false)\$\$); SELECT pg_sleep(2); COMMIT;" >/dev/null & A=$!
sleep 1
q -c "SELECT t.call('owner own', \$\$change_business_type('WHOLESALE', NULL, true)\$\$)" >/dev/null
q -c "SELECT t.call('owner own', \$\$set_shop_switch('inventory', true)\$\$)" >/dev/null
wait $A
W=$(q -c "SELECT t.row('own')"); [ "$W" = 'WHOLESALE - {"pos": false, "payroll": false, "vehicles": true, "inventory": true}' ] || die "6. $W"
echo "ok 6  two changes at the same moment: both kept"

R1=$(q -c "SELECT md5(string_agg(x::text, '' ORDER BY id)) FROM public.tenants x"); q -1 -f "$M" 2>/dev/null
[ "$(q -c "SELECT md5(string_agg(x::text, '' ORDER BY id)) FROM public.tenants x")" = "$R1" ] || die "7. a second run changed a shop"
C1=$(q -f "$CHECK"); MD=$(echo "$C1" | cut -d'|' -f3)
grep -q "$MD" "$CHECK" || die "7. the check file does not say $MD"
case "$C1" in *WHOLESALE*"|$MD|change_business_type,set_shop_switch|f|"*) ;; *) die "7. check after: $C1";; esac
case "$C0" in *WHOLESALE*) die "7. check before: $C0";; *"||||f|4|RETAIL 3, SERVICES 1|2|"*) ;; *) die "7. check before: $C0";; esac
[ "$(q -c "SELECT count(*) FROM pg_proc WHERE proname IN ('change_business_type','set_shop_switch','shop_of_owner','switches_beyond_plan','shop_switches_by_hand','shop_switch_defaults') AND has_function_privilege('anon', oid, 'EXECUTE')")" = 0 ] || die "7. anon"
q -1 -f "$UNDO" 2>&1 | grep -q "1 shops went from WHOLESALE to RETAIL" || die "7. the undo does not say what it did"
W=$(q -c "SELECT t.row('own')"); [ "$W" = 'RETAIL - {"pos": false, "payroll": false, "vehicles": true, "inventory": true}' ] || die "7. undone: $W"
q -c "UPDATE public.tenants SET business_type = 'WHOLESALE'" 2>/dev/null && die "7. the older rule is not back"
[ "$(q -c "SELECT t.row('shop')")" = 'RETAIL grocery {"supermarket": true}' ] || die "7. the undo dropped what a shop sells"
echo "ok 7  rights, run twice, check file, undone"
echo "ALL OK"
