# For the local scripts: ref NAME... prints the recorded bodies of those functions
# (supabase/reference/prod-functions) as SQL to load, and after each one whose body was
# compared with production ("prosrc_checked" in MANIFEST.json) a check that stops the
# script when what was loaded is another body.
#
#   REF="$HERE/../reference"; . "$HERE/reference.sh"
#   { echo 'SET check_function_bodies = off;'; ref process_sale void_sale; } | $PSQL
live_md5() { awk -v n="\"name\": \"$1\"," 'index($0, n) { on = 1 } on && /"prosrc_md5"/ { gsub(/[" ,]/, ""); m = substr($0, 12) } on && /"prosrc_checked": true/ { ok = 1 } on && /^    }/ { exit } END { if (ok) print m }' "$REF/prod-functions/MANIFEST.json"; }
ref() {
  for f in "$@"; do
    [ -f "$REF/prod-functions/$f.sql" ] || { echo "DO \$ref\$ BEGIN RAISE EXCEPTION 'supabase/reference has no $f'; END \$ref\$;"; continue; }
    cat "$REF/prod-functions/$f.sql"; echo ';'
    m=$(live_md5 "$f")
    [ -z "$m" ] || echo "DO \$ref\$ BEGIN IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = '$f' AND md5(prosrc) = '$m') THEN RAISE EXCEPTION 'supabase/reference: $f is not the body production has ($m)'; END IF; END \$ref\$;"
  done
}
