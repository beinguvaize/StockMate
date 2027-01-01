#!/bin/sh
# 20270220 on a throwaway local Postgres 17 (no Supabase, no shop data):
#   1. the fault as the web wrote it: 1,000 with 100 interest takes 1,100
#   2. the migration leaves that old payment, its interest and journals as they were
#   3. pay_loan_emi: 1,000 once; 20 pairs of the same press at the same moment pay once each
#   4. pay_loan_emi_test.sql (c1 to c12), pay_loan_emi_interest_test.sql, the check, the undo
# Usage: supabase/tests/pay_loan_emi_local.sh [port]     READY=1: the copy already runs there
set -eu
ROOT=$(cd "$(dirname "$0")/../.." && pwd); T="$ROOT/supabase/tests"; PORT=${1:-54371}
BIN=/Applications/Postgres.app/Contents/Versions/17/bin; DB=pay_loan_emi_t
RULES_DB_DIR=${RULES_DB_DIR:-${TMPDIR:-/tmp}/pay-loan-emi-db}; export RULES_DB_DIR
C="-h 127.0.0.1 -p $PORT -U postgres"
OUT=$(mktemp -d)
end() { "$BIN/dropdb" --if-exists --force $C $DB >/dev/null 2>&1 || true
  [ -n "${READY:-}" ] || sh "$ROOT/scripts/rules-db/replay.sh" stop; rm -rf "${OUT:?}"; }
trap end EXIT
[ -n "${READY:-}" ] || sh "$ROOT/scripts/rules-db/replay.sh" "$PORT" >/dev/null
"$BIN/createdb" $C -T rules $DB
q() { "$BIN/psql" -X -q -At -v ON_ERROR_STOP=1 $C -d $DB "$@"; }
is() { [ "$2" = "$3" ] || { echo "FAIL $1: got [$2] want [$3]" >&2; exit 1; }; echo "ok   $1"; }

q -f "$T/pay_loan_emi_local_prep.sql"
# backup_status (20261203; what this copy cannot take of that file does not matter
# here), then the change 20270186 makes to it, which checks the body first
M="$ROOT/supabase/migrations"
"$BIN/psql" -X -q -At $C -d $DB -f "$M/20261203_shop_backup_records.sql" >/dev/null 2>&1 || true
sed -n '/^-- backup_status: the same rule/,/^END \$patch\$;/p' "$M/20270186_client_refunds_table.sql" > "$OUT/bs.sql"
q -f "$OUT/bs.sql"
BODIES="SELECT string_agg(left(md5(prosrc), 8), ' ' ORDER BY proname) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
  AND proname IN ('_restore_optional_tables', 'gl_post_expenses', 'post_expense_to_ledger', 'seed_tenant_chart_of_accounts')"
is "the bodies are production's" "$(q -c "$BODIES")" "5da4ea3e 9b263a96 b93b80d3 e17dcad3"

SHOP=00000000-0000-0000-0000-0000000000d1; ME=00000000-0000-0000-0000-0000000000e1
AS="SELECT set_config('request.jwt.claims', '{\"sub\":\"$ME\",\"role\":\"authenticated\"}', false), set_config('request.jwt.claim.sub', '$ME', false)"
q >/dev/null <<SQL
INSERT INTO tenants (id, name, plan, status) VALUES ('$SHOP', 'S', 'PRO', 'ACTIVE');
INSERT INTO users (id, tenant_id, roles, status) VALUES ('$ME', '$SHOP', '{OWNER}', 'ACTIVE');
DELETE FROM accounts WHERE tenant_id = '$SHOP';
INSERT INTO accounts (id, tenant_id, name, type, is_default, created_at) VALUES
  ('B1', '$SHOP', 'Bank one', 'BANK', true, '2025-01-01'), ('B2', '$SHOP', 'Bank two', 'BANK', false, '2025-01-02');
INSERT INTO accounts (id, tenant_id, name, type, loan_principal, loan_rate, loan_tenure_months, loan_emi) VALUES
  ('L1', '$SHOP', 'Van', 'LOAN', 10000, 12, 12, 1000), ('L2', '$SHOP', 'Shop', 'LOAN', 10000, 12, 12, 1000);
$AS;
INSERT INTO account_transactions (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
  VALUES ('ATX1', '$SHOP', 'B2', '2026-12-01', 'OUT', 1000, 'BANK', 'LOAN_EMI', 'L1', 'old');
INSERT INTO expenses (id, tenant_id, note, amount, category, date, payment_method)
  VALUES ('EXP1', '$SHOP', 'Loan interest', 100, 'Interest', '2026-12-01', 'BANK');
SQL
CASH="SELECT string_agg(account_id || ' ' || amount || ' ' || ref_type, ', ' ORDER BY account_id, ref_type) FROM account_transactions WHERE direction = 'OUT'"
GL="SELECT string_agg(code || ' ' || net, ', ' ORDER BY code) FROM (SELECT a.code, trim_scale(sum(l.debit - l.credit)) net FROM gl_lines l JOIN gl_accounts a ON a.id = l.account_id GROUP BY 1) x"
is "before: 1,000 with 100 interest takes 1,100, the interest from another bank" "$(q -c "$CASH")" "B1 100 EXPENSE, B2 1000 LOAN_EMI"
is "before: the ledger sees only the interest" "$(q -c "$GL")" "1000 -100, 5200 100"
ALL="SELECT md5((SELECT string_agg(t::text, '|' ORDER BY id) FROM account_transactions t) || (SELECT string_agg(e::text, '|' ORDER BY id) FROM expenses e)
  || (SELECT string_agg(l::text, '|' ORDER BY id) FROM gl_lines l))"
OLD=$(q -c "$ALL")
q -f "$ROOT/supabase/migrations/20270220_pay_loan_emi.sql"
is "old rows are the same after the migration" "$(q -c "$ALL")" "$OLD"
is "the check" "$(q -f "$T/pay_loan_emi_check.sql" | grep -vc '|t$' || true)" "0"

PAY="SELECT 'r ' || (r ->> 'amount') || ' ' || (r ->> 'interest') || ' ' || (r ->> 'replay') FROM pay_loan_emi('%s', 'L2', 'B2', 1000, '2026-12-10', 'BANK') r"
pay() { q -c "$AS" -c "$(printf "$PAY" "$1")" | sed -n 's/^r //p'; }
is "after: paid" "$(pay key-00000001)" "1000 100 false"
is "after: the same press again pays nothing" "$(pay key-00000001)" "1000 100 true"
is "after: cash goes down once, from the bank that was picked" \
  "$(q -c "SELECT string_agg(account_id || ' ' || amount || ' ' || ref_type, ', ') FROM account_transactions WHERE ref_id IN ('L2', 'EXP-EMI-key-00000001')")" "B2 1000 LOAN_EMI"
is "after: the profit report has the interest" "$(q -c "SELECT amount || ' ' || category FROM expenses WHERE id = 'EXP-EMI-key-00000001'")" "100 Interest"
is "after: the ledger has cash 1,000, loan 900, interest 100 more" "$(q -c "$GL")" "1000 -1100, 2300 900, 5200 200"
for sql in "UPDATE expenses SET amount = 5" "UPDATE expenses SET deleted_at = now()" "DELETE FROM expenses"; do
  q -c "$AS" -c "$sql WHERE id = 'EXP-EMI-key-00000001'" >/dev/null 2>"$OUT/err" && { echo "FAIL $sql went through" >&2; exit 1; }
  grep -q 'cannot be changed or deleted here' "$OUT/err" || { cat "$OUT/err" >&2; exit 1; }
done; echo "ok   the interest cannot be edited or deleted by itself"
q -c "$AS" -c "UPDATE expenses SET amount = 150 WHERE id = 'EXP1'" >/dev/null
is "an old interest expense still edits as before" "$(q -c "SELECT amount FROM account_transactions WHERE ref_id = 'EXP1'")" "150"
i=0; while [ $i -lt 20 ]; do i=$((i + 1)); q -c "UPDATE accounts SET loan_principal = 100000 WHERE id = 'L2'"
  pay "pair-0000$i" > "$OUT/a" & pay "pair-0000$i" > "$OUT/b"; wait $!
  is "two presses at once, pair $i" "$(cat "$OUT/a" "$OUT/b" | awk '{print $3}' | sort | tr '\n' ' ')" "false true "
done
is "20 pairs, 20 payments" "$(q -c "SELECT count(*) FROM account_transactions WHERE id LIKE 'ATX-EMI-pair-%'")" "20"
for t in pay_loan_emi_test pay_loan_emi_interest_test; do
  "$BIN/psql" -X -q -At $C -d $DB -f "$T/$t.sql" > "$OUT/t" 2>&1 || true
  grep -q 'ALL OK' "$OUT/t" || { cat "$OUT/t" >&2; exit 1; }; echo "ok   $t.sql"
done
# the undo refuses while payments of the new kind exist, and is exact without them
q -c "SET app.loan_emi = 'on'" -c "SET app.restoring = 'on'" -c "DELETE FROM account_transactions WHERE id LIKE 'ATX-EMI-%'" -c "DELETE FROM expenses WHERE id LIKE 'EXP-EMI-%'" \
  -c "DELETE FROM gl_lines WHERE journal_id IN (SELECT id FROM gl_journals WHERE reference_id LIKE '%-EMI-%')" -c "DELETE FROM gl_journals WHERE reference_id LIKE '%-EMI-%'"
q -f "$T/pay_loan_emi_undo.sql"
is "the undo gives the four bodies back" "$(q -c "$BODIES")" "5da4ea3e 9b263a96 b93b80d3 e17dcad3"
echo "ALL OK"
