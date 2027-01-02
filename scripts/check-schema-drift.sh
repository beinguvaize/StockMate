#!/usr/bin/env bash
#
# check-schema-drift.sh
#
# Fails if the dev and prod public schemas differ: tables, columns (type,
# nullability, default), constraints, indexes, triggers, RLS policies,
# functions (by signature AND body hash, volatility, SECURITY DEFINER,
# search_path, owner, grants), views, realtime publication, extensions.
# Catches the class of bug where a migration was applied to one environment
# but not the other -- e.g. the `deleted_at` column that was present on prod
# but missing on dev and broke checkout, or a dev function left on an older
# body so a test on dev proved nothing about prod.
#
# Calls schema_signature() (v2, supabase/migrations/20270130_*) on both
# projects over the REST API, pages through the whole result, checks the row
# count the function reports about itself, and diffs the two lists.
#
# Differences that belong to an OPEN pull request whose migration is on dev
# but not yet on prod are allowed by scripts/schema-drift-allowlist.txt. An
# allow-list entry stops counting -- the difference is drift again -- as soon
# as its migration file is in supabase/migrations/ (the PR merged, or this is
# the PR's own run: apply it to prod before merging), or, when GH_TOKEN is
# set, as soon as the PR is no longer open.
#
# Usage:
#   DEV_SUPABASE_URL=https://<dev>.supabase.co \
#   DEV_SERVICE_ROLE_KEY=<dev_jwt> \
#   PROD_SUPABASE_URL=https://<prod>.supabase.co \
#   PROD_SERVICE_ROLE_KEY=<prod_jwt> \
#   scripts/check-schema-drift.sh
#
# Offline (tests, or lists saved from SQL):
#   DEV_SIGNATURE_FILE=dev.txt PROD_SIGNATURE_FILE=prod.txt scripts/check-schema-drift.sh
#   (one schema_signature() entry per line, "meta:count" line included)
#
# Exit 0 = identical apart from allowed entries. 1 = drift. 2 = could not check.

set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ALLOWLIST="${SCHEMA_DRIFT_ALLOWLIST:-$SCRIPT_DIR/schema-drift-allowlist.txt}"
MIGRATIONS_DIR="${SCHEMA_DRIFT_MIGRATIONS_DIR:-$REPO_DIR/supabase/migrations}"

# shellcheck source=scripts/lib/supabase_rpc.sh
. "$SCRIPT_DIR/lib/supabase_rpc.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Writes the entries (meta line removed, sorted) to $2. Refuses a short read.
fetch() {
  local side="$1" out="$2" raw="$tmp/$1.raw" file url key
  if [ "$side" = dev ]; then file="${DEV_SIGNATURE_FILE:-}"; else file="${PROD_SIGNATURE_FILE:-}"; fi
  if [ -n "$file" ]; then
    cp "$file" "$raw"
  else
    if [ "$side" = dev ]; then
      url="${DEV_SUPABASE_URL:?}"; key="${DEV_SERVICE_ROLE_KEY:?}"
    else
      url="${PROD_SUPABASE_URL:?}"; key="${PROD_SERVICE_ROLE_KEY:?}"
    fi
    # One call where the project has schema_signature_all (20270245): each page
    # of schema_signature works out the whole list again. Pages otherwise. The
    # count check below holds for both.
    if rpc_array "$url" "$key" schema_signature_all > "$tmp/$side.all" 2> "$tmp/$side.err"; then
      jq -r '.[].entry' < "$tmp/$side.all" > "$raw" || return 1
    else
      echo "$side: schema_signature_all not usable ($(grep -m1 -o 'HTTP [0-9]*' "$tmp/$side.err" || echo 'no answer')); reading schema_signature in pages." >&2
      rpc_array_all "$url" "$key" schema_signature entry | jq -r '.[].entry' > "$raw" || return 1
    fi
  fi

  # An empty signature is never legitimate, and two empty ones diff clean -- the
  # shape of the false pass this guard is meant to prevent.
  if [ ! -s "$raw" ]; then
    echo "::error::$side: schema_signature returned no entries -- refusing to call that a match." >&2
    return 1
  fi

  # v2 reports its own size. A list that is shorter than that was truncated
  # (the 1,000-row cap that hid every function from v1). A list with no count
  # at all comes from v1: the two projects are on different guard versions.
  local claimed got
  claimed=$(grep -m1 '^meta:count ' "$raw" | awk '{print $2}' || true)
  if [ -z "$claimed" ]; then
    echo "::error::$side: schema_signature has no 'meta:count' line -- that project still runs v1." >&2
    echo "  Apply supabase/migrations/20270130_schema_signature_covers_rules.sql to it." >&2
    return 1
  fi
  grep -v '^meta:' "$raw" | sort > "$out"
  got=$(wc -l < "$out" | tr -d ' ')
  if [ "$got" != "$claimed" ]; then
    echo "::error::$side: received $got of $claimed signature rows -- a partial list cannot be compared." >&2
    return 1
  fi
}

fetch dev  "$tmp/dev"  || exit 2
fetch prod "$tmp/prod" || exit 2

# ── allow-list ───────────────────────────────────────────────────────────
# Line format (whitespace separated, '#' starts a comment):
#   <key-glob>  PR-<number>  <migration file basename>
# <key-glob> is matched against the entry's key: everything before the TAB,
# e.g. "fn:invoice_share_resolve(p_token_hash text, ...)" or "col:sales.bill_no".
# A glob cannot contain spaces; write '?' (or '*') where the key has one.
active="$tmp/allow.active"; : > "$active"
void=0
if [ -f "$ALLOWLIST" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    # Split on whitespace only: -f keeps a glob like "rel:invoice_share_*" from
    # being expanded against files in the working directory.
    set -f
    # shellcheck disable=SC2086
    set -- $line
    set +f
    [ $# -eq 0 ] && continue
    if [ $# -lt 3 ]; then
      echo "::error::allow-list line needs <key-glob> PR-<n> <migration>: '$line'" >&2
      exit 2
    fi
    glob="$1" pr="$2" mig="$3"
    case "$pr" in
      PR-[0-9]*) ;;
      *) echo "::error::allow-list owner must be PR-<number>, got '$pr'" >&2; exit 2 ;;
    esac
    if [ -e "$MIGRATIONS_DIR/$mig" ]; then
      echo "::warning::allow-list entry '$glob' ($pr) no longer counts: $mig is in supabase/migrations, so production must have it." >&2
      void=$((void + 1)); continue
    fi
    if [ -n "${GH_TOKEN:-}" ] && command -v gh >/dev/null 2>&1; then
      state=$(gh pr view "${pr#PR-}" --json state -q .state 2>/dev/null || echo UNKNOWN)
      if [ "$state" != OPEN ]; then
        echo "::warning::allow-list entry '$glob' ($pr) no longer counts: the PR is $state." >&2
        void=$((void + 1)); continue
      fi
    fi
    printf '%s\t%s\n' "$glob" "$pr" >> "$active"
  done < "$ALLOWLIST"
fi

# Prints the PR that allows this key, or nothing.
allowed_by() {
  local key="$1" glob pr
  while IFS=$'\t' read -r glob pr; do
    # shellcheck disable=SC2053
    [[ "$key" == $glob ]] && { printf '%s' "$pr"; return 0; }
  done < "$active"
  return 1
}

comm -23 "$tmp/dev" "$tmp/prod" > "$tmp/only_dev"
comm -13 "$tmp/dev" "$tmp/prod" > "$tmp/only_prod"

drift="$tmp/drift"; : > "$drift"
allowed=0
while IFS= read -r e; do
  [ -z "$e" ] && continue
  key="${e%%$'\t'*}"
  if pr=$(allowed_by "$key"); then allowed=$((allowed + 1)); continue; fi
  printf '< dev   %s\n' "$e" >> "$drift"
done < "$tmp/only_dev"
while IFS= read -r e; do
  [ -z "$e" ] && continue
  key="${e%%$'\t'*}"
  if pr=$(allowed_by "$key"); then allowed=$((allowed + 1)); continue; fi
  printf '> prod  %s\n' "$e" >> "$drift"
done < "$tmp/only_prod"

total=$(wc -l < "$tmp/prod" | tr -d ' ')
if [ ! -s "$drift" ]; then
  echo "✓ Dev and prod schemas match ($total entries; $allowed allowed for open PRs)."
  exit 0
fi

echo "::error::Dev and prod schemas have drifted ($(wc -l < "$drift" | tr -d ' ') lines; $allowed allowed for open PRs; $void allow-list entries no longer count)."
# Same key on both sides = the object exists on both but differs.
sort -k3,3 -s "$drift"
exit 1
