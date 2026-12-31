#!/bin/sh
# 20270293 on a throwaway local Postgres 17 holding only _till_num and till_bill_totals, as
# 20270184 makes them. Never on Supabase. usage: sh till_discount_cap_local.sh [port]
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); PORT=${1:-54372}
B=${PGBIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
W=$(mktemp -d "${TMPDIR:-/tmp}/tillcap.XXXXXX")
trap '"$B/pg_ctl" -D "$W/data" -m immediate stop >/dev/null 2>&1 || true; rm -rf "$W"' EXIT INT TERM
"$B/initdb" -D "$W/data" -U postgres -A trust -E UTF8 --no-locale >/dev/null
"$B/pg_ctl" -D "$W/data" -l "$W/log" -w -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start >/dev/null
q() { "$B/psql" -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$PORT" -U postgres -d postgres "$@"; }
die() { echo "FAILED: $*"; exit 1; }
awk '/^CREATE (OR REPLACE )?FUNCTION public\.(_till_num|till_bill_totals)\(/ {on = 1} on {print} on && /^\$(function)?\$;/ {on = 0}' \
  "$HERE/../migrations/20270184_till_sales.sql" > "$W/fn.sql"
q -f "$W/fn.sql"
M="$HERE/../migrations/20270293_till_discount_cap.sql"; U="$HERE/till_discount_cap_undo.sql"
ONE='[{"qty": 1, "unit_price": 2.675, "gst_rate": 18}]'
L='{"qty": 1, "unit_price": 10.005, "gst_rate": 28}'
FIVE="[$L, $L, $L, $L, {\"qty\": 1, \"unit_price\": 10, \"gst_rate\": 0}]"
# goods of 4.444868 (4.44 in paise): 1.234 kg at 3.602, 28%
OVER='[{"qty": 1.234, "unit_price": 3.602, "gst_rate": 28}]'
# mode, lines, discount given -> total and GST
bill() { q -c "SELECT (r ->> 'total') || ' ' || (r ->> 'gst') FROM public.till_bill_totals('$2', $3, '$1') r"; }
# 20,000 made-up bills, every figure of each; ALL = the discount given is the goods rounded to paise, or more
bills() { q -c "SELECT setseed(0.4)" -c "
  WITH l AS (SELECT b, jsonb_agg(jsonb_build_object('qty', (1 + floor(random() * 9000)) / 1000, 'unit_price', floor(random() * 100000) / 100,
                                                    'gst_rate', (ARRAY[0, 5, 12, 18, 28])[1 + floor(random() * 5)::int]) ORDER BY i) AS lines
               FROM generate_series(1, 20000) b, generate_series(1, 1 + b % 6) i GROUP BY b),
       x AS (SELECT b, lines, (SELECT sum((e ->> 'qty')::numeric * (e ->> 'unit_price')::numeric) FROM jsonb_array_elements(lines) e) AS goods FROM l),
       y AS (SELECT b, lines, goods, CASE b % 4 WHEN 0 THEN 0 WHEN 1 THEN CASE WHEN b % 8 = 1 THEN round(goods, 2) - 0.01 ELSE round(goods * (b % 100) / 100, 2) END WHEN 2 THEN round(goods, 2) ELSE round(goods, 2) + 1 END AS d FROM x)
  SELECT b, CASE WHEN d > 0 AND d >= least(goods, round(goods, 2)) THEN 'ALL' ELSE 'part' END, r ->> 'total', r ->> 'gst', r
    FROM y, LATERAL public.till_bill_totals(lines, d, (ARRAY['EXCLUSIVE', 'INCLUSIVE', 'NONE'])[1 + (b / 4) % 3]) r ORDER BY b"; }

for m in EXCLUSIVE INCLUSIVE; do case $(bill $m "$ONE" 2.68) in "-0.01 "*) ;; *) die "before: $m 2.675 no longer gives -0.01" ;; esac; done
case $(bill EXCLUSIVE "$FIVE" 50.02) in "-0.01 -0.01") ;; *) die "before: the five lines no longer give -0.01" ;; esac
[ "$(bill EXCLUSIVE "$OVER" 4.44)" = "0.01 0.00" ] || die "before: 4.444868 with 4.44 no longer gives 0.01"
PAISA="$(bill EXCLUSIVE "$OVER" 4.43) / $(bill INCLUSIVE "$OVER" 4.43)"
echo "ok 1  before: 2.675 all discounted is -0.01 with GST; so are the five lines, exclusive; 4.444868 with 4.44 is 0.01"
bills > "$W/before"; q -1 -f "$M"; bills > "$W/after"
for m in EXCLUSIVE INCLUSIVE NONE; do
  for d in 2.68 99; do case $(bill $m "$ONE" $d) in "0.00 0.00" | "0.00 0") ;; *) die "after: $m 2.675 with $d: $(bill $m "$ONE" $d)" ;; esac; done
  for d in 50.02 99; do case $(bill $m "$FIVE" $d) in "0.00 0.00" | "0.00 0") ;; *) die "after: $m five lines with $d: $(bill $m "$FIVE" $d)" ;; esac; done
done
# goods a fraction over the discount: 0.00 in all; one paisa less is still the small total it was
for m in EXCLUSIVE INCLUSIVE NONE; do case $(bill $m "$OVER" 4.44) in "0.00 0.00" | "0.00 0") ;; *) die "after: $m 4.444868 with 4.44: $(bill $m "$OVER" 4.44)" ;; esac; done
[ "$(bill EXCLUSIVE "$OVER" 4.43) / $(bill INCLUSIVE "$OVER" 4.43)" = "$PAISA" ] || die "after: 4.444868 with 4.43 changed"
echo "ok 2  after: total 0 and GST 0 for these, in all three tax modes; a discount one paisa less as before: $PAISA"
grep '|part|' "$W/before" > "$W/b"; grep '|part|' "$W/after" > "$W/a"
[ "$(wc -l < "$W/b")" -gt 9000 ] && cmp -s "$W/b" "$W/a" || die "a bill discounted by less than its goods changed"
echo "ok 3  $(wc -l < "$W/b" | tr -d ' ') bills discounted by less than their goods: every figure as before"
bad() { awk -F'|' '$2 == "ALL" && ($3 != 0 || $4 != 0)' "$1" | wc -l | tr -d ' '; }
[ "$(bad "$W/before")" -gt 0 ] || die "none of the made-up bills showed the fault"
[ "$(bad "$W/after")" = 0 ] || die "$(bad "$W/after") bills discounted by all their goods are not 0"
echo "ok 4  $(grep -c '|ALL|' "$W/after") bills discounted by all their goods: total 0 and GST 0; before, $(bad "$W/before") were not"
q -1 -f "$M" > "$W/out" 2>&1 && die "it ran twice"
q -1 -f "$U"; bills | cmp -s - "$W/before" || die "the undo differs"
[ "$(q -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'till_bill_totals'")" = 928e5a8057951939a253b69a0c80a367 ] || die "the undo leaves another body"
echo "ok 5  a second run is refused; undone exactly"
echo "ALL OK"
