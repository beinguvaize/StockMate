#!/usr/bin/env python3
"""Run tests/fixtures/rules/**.json against the throwaway database.

Usage: run_fixtures.py <port> <socket_dir> [--mark] [fixture ...]
  --mark   set "verified_against_sql": true on fixtures that pass, and false
           on fixtures that fail (the file is otherwise left byte-identical
           apart from that field).

Refuses anything but a local socket / localhost.
"""
import glob
import json
import os
import subprocess
import sys
import time
from decimal import Decimal

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
PSQL = "/Applications/Postgres.app/Contents/Versions/17/bin/psql"


def psql(port, sock, sql):
    host = sock
    if not (host.startswith("/") or host in ("localhost", "127.0.0.1")):
        sys.exit(f"refusing non-local host {host!r}")
    r = subprocess.run([PSQL, "-X", "-q", "-At", "-v", "ON_ERROR_STOP=1", "-h", host, "-p", str(port),
                        "-U", "postgres", "-d", "rules"], input=sql, capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(r.stderr.strip())
    return r.stdout


def num(v):
    return Decimal(str(v)) if isinstance(v, (int, float, Decimal)) and not isinstance(v, bool) else None


def same(exp, got, compare=None):
    if isinstance(exp, dict) and "one_of" in exp:
        return any(same(e, got, compare) for e in exp["one_of"])
    if exp is None or got is None:
        return exp is None and got is None
    if compare and compare.startswith("float8"):
        return abs(float(exp) - float(got)) < 1e-9
    a, b = num(exp), num(got)
    if a is not None and b is not None:
        return a == b
    if isinstance(exp, str) and isinstance(got, str) and len(exp) == 10 and got.startswith(exp):
        return True  # a date compared with a timestamp's date part
    return exp == got


def derived(r, now=None):
    """Pseudo-columns a fixture may assert: deleted / voided = the timestamp is set;
    <column>_is_now = a timestamp column holds the transaction's clock (now()),
    i.e. a rule set it during the fixture, without asserting the value itself."""
    r = dict(r)
    if now is not None:
        for k in [k for k in r if k.endswith("_at")]:
            r[k + "_is_now"] = r[k] == now
    if "deleted_at" in r:
        r["deleted"] = r["deleted_at"] is not None
    if "voided_at" in r:
        r["voided"] = r["voided_at"] is not None
    return r


def same_tree(exp, got):
    """Expected JSON vs returned JSON: objects compare on the expected keys only
    (a generated id can be left out), lists element by element."""
    if isinstance(exp, dict) and "one_of" in exp:
        return any(same_tree(e, got) for e in exp["one_of"])
    if isinstance(exp, dict):
        return isinstance(got, dict) and all(same_tree(v, got.get(k)) for k, v in exp.items())
    if isinstance(exp, list):
        return isinstance(got, list) and len(exp) == len(got) and all(same_tree(a, b) for a, b in zip(exp, got))
    return same(exp, got)


def matches(row, m):
    return all(same(v, row.get(k)) for k, v in m.items())


def check(fx, res):
    problems = []
    then = fx["then"]
    want_err = then.get("error")
    got_err = res["error"]
    if want_err is None and got_err is not None:
        problems.append(f"unexpected error {got_err}")
    elif want_err is not None:
        if got_err is None:
            problems.append(f"expected error {want_err}, call succeeded")
        else:
            for k in ("sqlstate", "message"):
                if k in want_err and want_err[k] != got_err.get(k):
                    problems.append(f"error {k}: want {want_err[k]!r} got {got_err.get(k)!r}")
    if then.get("returns") is not None and not same_tree(then["returns"], res["returns"]):
        problems.append(f"returns: want {json.dumps(then['returns'], default=str)} got {json.dumps(res['returns'], default=str)}")
    for table, spec in then.get("rows", {}).items():
        after = [derived(r, res.get("now")) for r in res["after"].get(table, [])]
        before = res["before"].get(table, [])
        before_ids = {json.dumps(r.get("id"), sort_keys=True) for r in before} if before and "id" in before[0] else set()
        created = [r for r in after if json.dumps(r.get("id"), sort_keys=True) not in before_ids] if before_ids or not before else after[len(before):]
        if isinstance(spec, dict):
            if "count" in spec and len(created) != spec["count"]:
                problems.append(f"{table}: want {spec['count']} created row(s), got {len(created)}")
            entries, pool = spec.get("rows", []), created
        else:
            entries, pool = spec, after
        for e in entries:
            hit = [r for r in pool if matches(r, e["match"])]
            if e.get("absent"):
                if hit:
                    problems.append(f"{table} {e['match']}: expected no such row, found {len(hit)}")
                continue
            if len(hit) != 1:
                problems.append(f"{table} {e['match']}: {len(hit)} matching row(s)")
                continue
            r = hit[0]
            for k, v in e["expect"].items():
                if k == "compare":
                    continue
                if not same(v, r.get(k), e["expect"].get("compare")):
                    problems.append(f"{table} {e['match']}.{k}: want {v!r} got {r.get(k)!r}")
    return problems


# These folders test migrations after 20270117, which only the replay has.
NEEDS_TODAY = {"access", "edit-delete", "receipts"}


def not_here(fx, path, today, migrated):
    """Why a fixture does not run in this mode, or None. "runs_on": "captured" = production of
    6 Dec 2026 before the pending migrations; "migrated" = after them; "today" = the replay only;
    absent = all. "retired" = a fault fixed since, kept as history, never run."""
    on = fx.get("runs_on", "both")
    note = fx.get("superseded_note")
    if on == "retired":
        return f"retired. {note}"
    if today:
        if on == "captured":
            return "retired. " + (note or "It records a fault as production had it on 6 Dec 2026; later migrations closed it.")
        return f"retired. {note}" if note else None
    if on == "today" or os.path.basename(os.path.dirname(path)) in NEEDS_TODAY:
        return "needs later migrations: run.sh with no mode runs it"
    if on == ("captured" if migrated else "migrated"):
        return "the other mode of 6 Dec 2026"
    return None


def main():
    port, sock = sys.argv[1], sys.argv[2]
    mark = "--mark" in sys.argv
    today = "--today" in sys.argv
    migrated = "--migrated" in sys.argv or today
    paths = [a for a in sys.argv[3:] if a not in ("--mark", "--captured", "--migrated", "--today")] or sorted(glob.glob(os.path.join(ROOT, "tests/fixtures/rules/**/*.json"), recursive=True))
    failed = 0
    skipped = 0
    t0 = time.time()
    for p in paths:
        fx = json.load(open(p), parse_float=Decimal)
        why = not_here(fx, p, today, migrated)
        if why:
            print(f"SKIP {fx['id']}: {why}")
            skipped += 1
            continue
        payload = json.dumps(json.load(open(p)))
        tag = "$fx$"
        try:
            out = psql(port, sock, f"BEGIN;\nSELECT harness.run_fixture({tag}{payload}{tag}::jsonb);\nROLLBACK;\n")
            res = json.loads(out.strip().splitlines()[-1], parse_float=Decimal)
            problems = check(fx, res)
        except RuntimeError as e:  # an unexpected error in a call run without a savepoint
            res = {"error": {"message": str(e)}}
            problems = [f"call failed: {e}"]
        ok = not problems
        failed += 0 if ok else 1
        print(("PASS " if ok else "FAIL ") + fx["id"])
        for pr in problems:
            print("     " + pr)
        if not ok and res["error"]:
            print("     sql error: " + json.dumps(res["error"]))
        if mark:
            raw = open(p).read()
            want = f'"verified_against_sql": {"true" if ok else "false"}'
            new = raw.replace('"verified_against_sql": false', want).replace('"verified_against_sql": true', want)
            if new != raw:
                open(p, "w").write(new)
    ran = len(paths) - skipped
    print(f"{ran - failed}/{ran} passed ({skipped} not run, each named above with its reason) in {time.time() - t0:.2f}s"
          f" [{'every migration in the repo' if today else 'production of 6 Dec 2026' + (' + its pending migrations' if migrated else '')}]")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
