#!/usr/bin/env bash
#
# Tests for check-schema-drift.sh and rpc_array_all. No network, no secrets:
# signature lists come from files and curl is replaced by a function.
#
#   bash scripts/check-schema-drift.test.sh

set -uo pipefail
export LC_ALL=C
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
fails=0
TAB=$'\t'

ok()   { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; fails=$((fails + 1)); }

# expect <name> <exit-code> <grep-pattern-or-empty> -- env...
run() {
  local name="$1" want="$2" pat="$3"; shift 3
  local out code
  out=$(env "$@" bash "$DIR/check-schema-drift.sh" 2>&1); code=$?
  if [ "$code" != "$want" ]; then fail "$name (exit $code, wanted $want)"; echo "$out" | sed 's/^/     /'; return; fi
  if [ -n "$pat" ] && ! grep -q -- "$pat" <<<"$out"; then fail "$name (output lacks '$pat')"; echo "$out" | sed 's/^/     /'; return; fi
  ok "$name"
}

sig() { # sig <file> <entries...>  (adds the meta:count line)
  local f="$1"; shift
  { echo "meta:count $#"; printf '%s\n' "$@"; } > "$f"
}

mkdir -p "$T/mig"
: > "$T/allow"
base=(SCHEMA_DRIFT_ALLOWLIST="$T/allow" SCHEMA_DRIFT_MIGRATIONS_DIR="$T/mig" GH_TOKEN=)

sig "$T/a" "col:sales.id${TAB}text not-null" "fn:f(p_a text, p_b int)${TAB}body=aaa meta=m"
sig "$T/b" "col:sales.id${TAB}text not-null" "fn:f(p_a text, p_b int)${TAB}body=aaa meta=m"
run "identical lists pass" 0 "match" "${base[@]}" DEV_SIGNATURE_FILE="$T/a" PROD_SIGNATURE_FILE="$T/b"

sig "$T/c" "col:sales.id${TAB}text not-null" "fn:f(p_a text, p_b int)${TAB}body=OLD meta=m"
run "a different function body is drift" 1 "body=OLD" "${base[@]}" DEV_SIGNATURE_FILE="$T/c" PROD_SIGNATURE_FILE="$T/b"

# The old guard's blind spot: a list cut short must not be compared.
{ echo "meta:count 5"; echo "col:sales.id${TAB}text not-null"; } > "$T/short"
run "a truncated list is refused" 2 "received 1 of 5" "${base[@]}" DEV_SIGNATURE_FILE="$T/short" PROD_SIGNATURE_FILE="$T/b"

printf 'col:sales.id text\n' > "$T/v1"
run "a v1 list (no count) is refused" 2 "still runs v1" "${base[@]}" DEV_SIGNATURE_FILE="$T/v1" PROD_SIGNATURE_FILE="$T/b"

: > "$T/empty"
run "an empty list is refused" 2 "no entries" "${base[@]}" DEV_SIGNATURE_FILE="$T/empty" PROD_SIGNATURE_FILE="$T/b"

# Allow-list: a dev-only function from an open PR is allowed...
sig "$T/d" "col:sales.id${TAB}text not-null" "fn:f(p_a text, p_b int)${TAB}body=aaa meta=m" "fn:share_link(p_id text)${TAB}body=x meta=y"
echo "fn:share_link(*  PR-219  20261127_invoice_share_links.sql   # invoice share" > "$T/allow"
run "an allow-listed dev-only object passes" 0 "1 allowed" "${base[@]}" DEV_SIGNATURE_FILE="$T/d" PROD_SIGNATURE_FILE="$T/b"

# ...until its migration lands in supabase/migrations (merged, prod not migrated).
touch "$T/mig/20261127_invoice_share_links.sql"
run "the allowance ends once the migration is in the repo" 1 "fn:share_link" "${base[@]}" DEV_SIGNATURE_FILE="$T/d" PROD_SIGNATURE_FILE="$T/b"
rm "$T/mig/20261127_invoice_share_links.sql"

# A glob only covers what it names.
sig "$T/e" "col:sales.id${TAB}text not-null" "fn:f(p_a text, p_b int)${TAB}body=aaa meta=m" "fn:other(p_id text)${TAB}body=x meta=y"
run "an allow-list entry does not cover other objects" 1 "fn:other" "${base[@]}" DEV_SIGNATURE_FILE="$T/e" PROD_SIGNATURE_FILE="$T/b"

# A glob in the allow-list is matched against keys, never expanded against files.
echo "fn:share_link*  PR-219  20261127_invoice_share_links.sql" > "$T/allow"
touch "$T/fn:share_link_decoy"
pushd "$T" >/dev/null
run "an allow-list glob is not expanded against files" 0 "1 allowed" "${base[@]}" DEV_SIGNATURE_FILE="$T/d" PROD_SIGNATURE_FILE="$T/b"
popd >/dev/null

echo "fn:share_link(*  219  x.sql" > "$T/allow"
run "a malformed allow-list owner is an error" 2 "PR-<number>" "${base[@]}" DEV_SIGNATURE_FILE="$T/d" PROD_SIGNATURE_FILE="$T/b"

# rpc_array_all pages until a short page and returns every row.
(
  # shellcheck source=scripts/lib/supabase_rpc.sh
  . "$DIR/lib/supabase_rpc.sh"
  curl() { # fake PostgREST: 2,500 rows, honours limit/offset in the URL
    local url="" a
    for a in "$@"; do case "$a" in http*) url="$a" ;; esac; done
    local lim off
    lim=$(sed -E 's/.*limit=([0-9]+).*/\1/' <<<"$url"); off=$(sed -E 's/.*offset=([0-9]+).*/\1/' <<<"$url")
    jq -cn --argjson o "$off" --argjson l "$lim" '[range($o; [$o+$l, 2500] | min) | {entry: ("e" + tostring)}]'
    printf '\n200'
  }
  n=$(rpc_array_all "https://x.supabase.co" "k" schema_signature entry 1000 | jq length)
  [ "$n" = 2500 ] && echo "ok   - rpc_array_all returns all 2500 rows across 3 pages" || { echo "FAIL - rpc_array_all returned $n rows"; exit 1; }
) || fails=$((fails + 1))

# ...and still does when the pages are far larger than a command line may be
# (the real schema outgrew that: "jq: Argument list too long").
(
  # shellcheck source=scripts/lib/supabase_rpc.sh
  . "$DIR/lib/supabase_rpc.sh"
  curl() { # 2,500 rows of ~2 KB each: about 5 MB in all
    local url="" a
    for a in "$@"; do case "$a" in http*) url="$a" ;; esac; done
    local lim off
    lim=$(sed -E 's/.*limit=([0-9]+).*/\1/' <<<"$url"); off=$(sed -E 's/.*offset=([0-9]+).*/\1/' <<<"$url")
    jq -cn --argjson o "$off" --argjson l "$lim" '[range($o; [$o+$l, 2500] | min) | {entry: ("e" + tostring + ":" + ("x" * 2000))}]'
    printf '\n200'
  }
  n=$(rpc_array_all "https://x.supabase.co" "k" schema_signature entry 1000 | jq length)
  [ "$n" = 2500 ] && echo "ok   - rpc_array_all carries 5 MB of rows without an argument-size failure" || { echo "FAIL - large pages: rpc_array_all returned '$n' rows"; exit 1; }
) || fails=$((fails + 1))

if [ "$fails" -gt 0 ]; then echo "$fails test(s) failed"; exit 1; fi
echo "all tests passed"
