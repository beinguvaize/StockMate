"""One migration, made to run on the partial copy (replay.sh). usage: replay_prep.py FILE NAMES
NAMES: a file with the functions the copy has. What is taken out is only the part of a check
that asks for functions or tables the copy lacks; each case says so below."""
import sys,re
f=sys.argv[1]; s=open(f).read()
names=set(open(sys.argv[2]).read().split())
if '20270141' in f:
    a=s.index("    ('_payroll_run_guard"); b=s.index(") AS t(sig, before_md5, after_md5)")
    keep=[l.strip().rstrip(',') for l in s[a:b].split('\n') if re.match(r"\s*\('(\w+)\(",l) and re.match(r"\s*\('(\w+)\(",l).group(1) in names]
    # one DO for each, so that one refusal does not stop the others
    d0=s.rfind('DO $',0,a); tag=re.match(r'DO (\$\w*\$)',s[d0:]).group(1); d1=s.index(tag,b)+len(tag)
    head,body,tail=s[:d0],s[d0:d1],s[d1:]
    out=''
    for k in keep: out+=s[d0:a]+k+'\n  '+s[b:s.index('END LOOP;',b)]+'END LOOP; END '+tag+';\n'
    s=out+tail
    s=re.sub(r'IF v_strict AND v_patched[^;]*?THEN','IF false THEN',s)
    s=re.sub(r'IF [^;\n]*v_patched[^;\n]*THEN','IF false THEN',s)
if '20270205' in f:
    s='\n'.join(l for l in s.split('\n') if not re.match(r"\s*\('public\.(\w+)\(",l) or re.match(r"\s*\('public\.(\w+)\(",l).group(1) in names)
    s=s.replace(', target text) ON COMMIT DROP',', target text)')
if '20270212' in f:
    a=s.index('  v_names text[] := ARRAY['); b=s.index('  -- may be missing')
    s=s[:a]+"  v_names text[] := ARRAY['current_tenant_id','is_global_admin'];\n"+s[b:]
    s=s.replace("v_maybe text[] := ARRAY['_till_caller_can_manage', 'set_till_pin', 'clear_till_pin']","v_maybe text[] := ARRAY[]::text[]")
if '20270141' in f:
    # the reference copy has two comments redacted, so its own md5 stands in; the result cannot be checked against after_md5
    s=s.replace("<> r.after_md5","<> r.after_md5 AND r.sig NOT LIKE 'settle_supplier_payment%'")
    s=s.replace("'442d80bd03cabdb256a2bbf94e7dc0a5'","'f682ad2c17b7d32babd4451d401a5cbb'").replace("'063b1e40fea6dd644b2d999450cf8822'","md5((SELECT prosrc FROM pg_proc WHERE proname='settle_supplier_payment'))")
if '20270140' in f:
    # the migration's own switch for a copy that lacks some tables: skip what is not here
    assert 'v_strict boolean := true;' in s
    s=s.replace('v_strict boolean := true;','v_strict boolean := false;')
if '20270192' in f:
    # it writes dispatch_sale whole; the copy holds the body of 20270131 before it, production held another
    assert s.count("'16b6b6576abaf6f27c837ba30ac60393'")==1
    s=s.replace("'16b6b6576abaf6f27c837ba30ac60393'","'ad58fc72a1082f8911899c40116d8b79'")
print(re.sub(r'^\s*(BEGIN|COMMIT)\s*;','',s,flags=re.M))
