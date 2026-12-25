//! Proof that the till and the server (the local mock, `mock/`) agree, run by
//! `--selftest` (the linked-shop flow) and `--sync-chaos N` (the long crash test).
//!
//! `--sync-chaos N`: the parent starts the mock server with about 40% of writes going
//! wrong (more than half of them AFTER the server committed: answer dropped, 502, answer
//! cut off, answer too slow), poisons one product and takes a few bill numbers (so some
//! bills are REFUSED), then N times starts a child till process that bills, voids,
//! returns, adds customers and closes / opens shifts while its sync thread sends, and
//! kills it at a random moment (mid-save, mid-send, mid-token-renewal). Finally one child
//! runs with no kills until nothing is owed, and the parent checks the file against the
//! server: every bill there exactly once with the same number, in waiting-list order,
//! nothing lost, every refusal recorded with its code, nothing marked sent that the server
//! lacks, and no contract-order violation (void before bill, bill before shift ...).

use crate::bill::{Bill, Line, TaxMode, MILLI};
use crate::clock::{Clock, SystemClock};
use crate::config::Config;
use crate::mock::{self, Faults, Mock};
use crate::secure::{open_till_store, KeySource};
use crate::store::{Method, Shift, SqlStore, TillStore};
use crate::sync::{self, Knobs, Phase, Secrets, Spec, SyncHandle};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

pub fn key_source(dir: &Path) -> KeySource {
    KeySource::TestFile(dir.join("test.key"))
}

pub fn fast_knobs() -> Knobs {
    Knobs {
        timeout: Duration::from_millis(1000),
        backoff_min: Duration::from_millis(10),
        backoff_max: Duration::from_millis(250),
        idle: Duration::from_millis(500),
        pull_every: Duration::from_secs(2),
        reach_every: Duration::from_millis(100),
        page: 50,
        auth_margin: Duration::from_millis(500),
        key_slow: Duration::from_millis(300),
        shop_copy: true,
    }
}

/// A sync spec for a test folder and the mock. Refuses anything but a loopback URL.
pub fn test_spec(dir: &Path, url: &str, knobs: Knobs) -> Result<Spec, String> {
    let cfg = Config::new(url, mock::ANON)?;
    cfg.check_test()?;
    Ok(Spec { cfg, dir: dir.to_path_buf(), key: key_source(dir), secrets: Secrets::File(dir.join("session.test")), knobs, offset_minutes: 330 })
}

pub fn wait(h: &SyncHandle, limit: Duration, mut ok: impl FnMut(&sync::SyncStatus) -> bool) -> bool {
    let end = Instant::now() + limit;
    while Instant::now() < end {
        if ok(&h.status()) {
            return true;
        }
        std::thread::sleep(Duration::from_millis(20));
    }
    ok(&h.status())
}

/// Rows still owed to the server (not held behind a refusal) + provisional closes.
pub fn owed(s: &SqlStore) -> i64 {
    let c = s.conn();
    let n = crate::outbox::next(c).ok().flatten().map(|_| 1).unwrap_or(0);
    let re = crate::outbox::rechecks(c).map(|v| v.len() as i64).unwrap_or(1);
    n + re
}

pub(crate) fn line(p: &crate::store::Product, qty: i64) -> Line {
    Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost }
}

pub(crate) fn sell(s: &mut SqlStore, ps: &[crate::store::Product], cust: Option<u32>, how: u64) -> Result<crate::store::SavedBill, String> {
    let now = SystemClock { offset_minutes: 330 }.now();
    let mut b = Bill { lines: Vec::new(), discount: 0, customer_id: cust, mode: s.tax_mode() };
    for (i, p) in ps.iter().enumerate() {
        let q = if p.loose { 250 + (how as i64 * 37 + i as i64 * 11) % 1500 } else { MILLI * (1 + (how as i64 + i as i64) % 3) };
        b.lines.push(line(p, q));
    }
    if how % 5 == 0 {
        b.discount = (b.totals().gross / 20).max(0);
    }
    let total = b.totals().total;
    let pays = match (how % 4, cust) {
        (0, Some(_)) => vec![(Method::Credit, total)],
        (1, _) => vec![(Method::Upi, total)],
        (2, _) if total > 100 => vec![(Method::Cash, total / 2), (Method::Card, total - total / 2)],
        _ => vec![(Method::Cash, total)],
    };
    s.save_bill(now, b, pays, 0).map_err(|e| e.to_string())
}

// ---------------------------------------------------------------------------- --status

/// Every way the test database key could show up as text: hex (both cases), base64
/// (standard and url-safe, with and without padding). Test keys only.
pub fn key_forms(dir: &Path) -> Vec<String> {
    let Ok(k) = crate::secure::database_key(dir, &key_source(dir)) else { return vec![] };
    let hex: String = k.bytes().iter().map(|b| format!("{b:02x}")).collect();
    let body = crate::keycopy::deposit_body("x", &k);
    let text = String::from_utf8_lossy(body.bytes()).to_string();
    let b64 = text.split("\"key\":\"").nth(1).unwrap_or("").trim_end_matches("\"}").to_string();
    let url = b64.replace('+', "-").replace('/', "_");
    let mut v = vec![hex.to_uppercase(), hex, b64.trim_end_matches('=').to_string(), url.trim_end_matches('=').to_string(), b64, url];
    v.retain(|x| x.len() >= 16);
    v
}

/// Everything this till keeps as text where a person or a log could read it: the
/// settings table, the waiting list's notes and answers, and the sync thread's status.
pub fn everything_shown(s: &SqlStore, h: &SyncHandle) -> Result<String, String> {
    let mut out = String::new();
    let c = s.conn();
    for sql in ["SELECT key || '=' || value FROM settings", "SELECT COALESCE(code,'') || ' ' || COALESCE(last_error,'') || ' ' || COALESCE(result,'') FROM outbox"] {
        let mut st = c.prepare(sql).map_err(|e| e.to_string())?;
        let rows = st.query_map([], |r| r.get::<_, String>(0)).map_err(|e| e.to_string())?;
        for r in rows {
            out.push_str(&r.map_err(|e| e.to_string())?);
            out.push('\n');
        }
    }
    let st = h.status();
    out.push_str(&format!("{} {} {} {}", st.error, st.stopped, st.sign_in_error, st.link_error));
    Ok(out)
}

/// The `--status` text: no tokens, keys or passwords, only ids and counts.
pub fn status_report(s: &SqlStore, dir: &Path, server: &str, signed_in: bool, now_unix: i64) -> String {
    use std::fmt::Write;
    let (waiting, unconfirmed, refused, sent) = crate::outbox::counts(s.conn()).unwrap_or((-1, -1, -1, -1));
    let held = crate::outbox::held_count(s.conn()).unwrap_or(-1);
    let mut o = String::new();
    let _ = writeln!(o, "data folder:      {}", dir.display());
    let _ = writeln!(o, "server:           {server}");
    let _ = writeln!(o, "linked shop id:   {}", s.setting("link_tenant").filter(|x| !x.is_empty()).unwrap_or_else(|| "not linked".into()));
    let _ = writeln!(o, "device id:        {}", s.setting("device_id").unwrap_or_else(|| "not made yet".into()));
    let _ = writeln!(o, "till series:      {}", s.till_code());
    let _ = writeln!(o, "next bill number: {}", s.peek_bill_number(&crate::clock::Stamp::from_unix(now_unix, 330)));
    let _ = writeln!(o, "signed in:        {}", if signed_in { "yes" } else { "no" });
    let _ = writeln!(o, "waiting:          {waiting} (held behind a refusal: {held})");
    let _ = writeln!(o, "unconfirmed:      {unconfirmed}");
    let _ = writeln!(o, "refused:          {refused}");
    let _ = writeln!(o, "sent:             {sent}");
    let _ = writeln!(o, "spare key copy:   {}", crate::keycopy::status_line(s));
    for r in s.refused().iter().take(20) {
        let _ = writeln!(o, "  refused #{} {} {} {}: {}", r.seq, r.kind, r.number, r.code, r.message);
    }
    match s.offline_clock().last_sync_unix {
        Some(u) => {
            let t = crate::clock::Stamp::from_unix(u, 330);
            let _ = writeln!(o, "last sync:        {:04}-{:02}-{:02} {} (IST)", t.year, t.month, t.day, t.hhmm());
        }
        None => {
            let _ = writeln!(o, "last sync:        never");
        }
    }
    o
}

// ---------------------------------------------------------------------------- selftest

/// The linked-shop flow: sign in -> register -> pull -> bill with the server unreachable
/// -> come online -> everything sent. `check(name, ok, detail)` records each step.
pub fn linked_flow(check: &mut dyn FnMut(&str, bool, String)) {
    let dir = std::env::temp_dir().join(format!("bookledger-till-selftest-sync-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let m = Mock::start(7);
    m.seed_catalogue(120);
    m.with(|s| s.tax_mode = "EXCLUSIVE".into());
    let now = SystemClock { offset_minutes: 330 }.now();
    let mut s = match open_till_store(&dir, &key_source(&dir), now.unix) {
        Ok(s) => s,
        Err(e) => return check("open a test till file", false, format!("{e:?}")),
    };
    check("production project refused", Config::new("https://lmviftlynuhopzmvaxeu.supabase.co", "k").is_err(), String::new());
    let spec = match test_spec(&dir, &m.url, fast_knobs()) {
        Ok(x) => x,
        Err(e) => return check("mock config", false, e),
    };
    let h = match sync::start(spec) {
        Ok(h) => h,
        Err(e) => return check("start the sync thread", false, e),
    };
    check("not signed in: asks for the shop sign-in", wait(&h, Duration::from_secs(5), |s| s.phase == Phase::NeedSignIn), format!("{:?}", h.status().phase));
    h.sign_in(mock::EMAIL.into(), "wrong-password".into());
    let bad = wait(&h, Duration::from_secs(5), |s| !s.sign_in_error.is_empty());
    let st = h.status();
    check("wrong password: the server's reason shown, nothing stored", bad && st.phase == Phase::NeedSignIn && !dir.join("session.test").exists(), st.sign_in_error.clone());
    h.sign_in(mock::EMAIL.into(), mock::PASSWORD.into());
    let linked = wait(&h, Duration::from_secs(10), |s| s.phase == Phase::Linked && s.pulls >= 1);
    let st = h.status();
    check("signed in, registered, shop data pulled", linked, format!("{:?} pulls={} err={}", st.phase, st.pulls, st.error));
    let saved = std::fs::read_to_string(dir.join("session.test")).unwrap_or_default();
    check("password not stored (only the refresh token)", !saved.contains(mock::PASSWORD) && saved.contains("\"r\""), String::new());
    check("sample catalogue replaced by the shop's", s.product_count() == 120 && s.search_products("Item 1", 5).1 > 0, format!("{} products", s.product_count()));
    check("till series from the server", s.till_code() == "C1" && s.peek_bill_number(&now).starts_with("C1/"), s.peek_bill_number(&now));
    check("shop tax mode from the server", s.tax_mode() == TaxMode::Exclusive, format!("{:?}", s.tax_mode()));
    let stock = s.search_products("Item 10", 1).0.first().map(|p| p.stock).unwrap_or(-1);
    check("stock from the server's balance", stock == 100 * MILLI, format!("{stock}"));
    // ---- the server goes away; the shop keeps billing
    m.with(|s| s.faults = Faults { drop_before: 100, ..Faults::none() });
    let sh = s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now, opening_cash: 100_000, count_skipped: false });
    check("shift opened offline", sh.is_ok(), format!("{:?}", sh.err()));
    let ps = s.search_products("Item", 50).0;
    let cust = s.add_customer("Selftest Customer", "9876543210", "", now).ok();
    let mut nos = Vec::new();
    for i in 0..12u64 {
        let pick: Vec<_> = ps.iter().skip(i as usize * 3).take(1 + (i % 3) as usize).cloned().collect();
        match sell(&mut s, &pick, if i % 4 == 0 { cust.as_ref().map(|c| c.id) } else { None }, i) {
            Ok(b) => nos.push(b),
            Err(e) => check("bill saved offline", false, e),
        }
        h.wake();
    }
    let cashier = crate::store::Cashier { id: 1, name: "Selftest".into(), role: crate::store::Role::Owner };
    let v = s.void_bill(&nos[2].id, &cashier, "selftest", now);
    let r = s.save_return(now, &nos[5].id, &[MILLI.min(nos[5].bill.lines[0].qty)], Method::Cash);
    let closed = s.close_shift(s.expected_cash(), "", now);
    check("void, return and close saved offline", v.is_ok() && r.is_ok() && closed.is_ok(), format!("{:?} {:?} {:?}", v.err(), r.err(), closed.err()));
    h.wake();
    std::thread::sleep(Duration::from_millis(400));
    let w = s.waiting();
    check("nothing is lost while the server is away", w.bills >= 12 && m.with(|s| s.sales.is_empty()), format!("waiting={}", w.bills));
    // ---- back online
    m.with(|s| s.faults = Faults::none());
    h.wake();
    let done = wait(&h, Duration::from_secs(20), |_| owed(&s) == 0);
    let v = mock::verify(&m, s.conn());
    check("back online: everything sent, in order, once", done && v.problems.is_empty() && v.held == 0, format!("sent={} refused={} held={} {:?}", v.sent, v.refused, v.held, v.problems.first()));
    let totals_ok = m.with(|s| s.total_differs == 0 && s.sales.len() == 12);
    check("server totals equal the till's (EXCLUSIVE rule)", totals_ok, m.with(|s| format!("sales={} differs={}", s.sales.len(), s.total_differs)));
    let refunds = m.with(|s| (s.returns.len(), s.refund_differs.clone()));
    check("server refund equals the till's", refunds.0 == 1 && refunds.1.is_empty(), format!("{refunds:?}"));
    let last = s.offline_clock().last_sync_unix.unwrap_or(0);
    check("last successful sync recorded", last >= now.unix - 5, format!("{last}"));
    let kept = wait(&h, Duration::from_secs(10), |_| s.setting(crate::keycopy::DONE_UNIX).is_some());
    let (versions, calls, bad, echoed, direct) = m.with(|x| (x.key_store.values().map(Vec::len).sum::<usize>(), x.key_calls, x.key_bad, x.key_echoed, x.key_rpc_direct));
    let fp_ok = m.with(|x| {
        let dev = s.setting("device_id").unwrap_or_default();
        let k = crate::secure::database_key(&dir, &key_source(&dir)).ok();
        k.map(|k| x.key_store.get(&dev).map(|v| v == &vec![mock::key_fingerprint(&dev, k.bytes())]).unwrap_or(false)).unwrap_or(false)
    });
    check(
        "spare key copy: the database key deposited once this start, well formed, never echoed",
        kept && versions == 1 && calls == 1 && bad == 0 && echoed == 0 && direct == 0 && fp_ok && s.setting(crate::keycopy::DONE_VERSION).as_deref() == Some("1"),
        format!("recorded={kept} versions={versions} calls={calls} bad={bad} echoed={echoed} direct_rpc={direct} same_key={fp_ok}"),
    );
    // ---- refused: kept, shown, later bills carry on
    m.with(|s| s.take_bill_no(&format!("C1/{}/{}", now.fy(), 14)));
    let _ = s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now, opening_cash: 0, count_skipped: false });
    let b13 = sell(&mut s, &ps[0..1], None, 1);
    let b14 = sell(&mut s, &ps[1..2], None, 1);
    let b15 = sell(&mut s, &ps[2..3], None, 1);
    h.wake();
    let done = wait(&h, Duration::from_secs(10), |_| owed(&s) == 0);
    let refused = s.refused();
    check(
        "a refused bill is set aside with its code, later bills still go",
        done && b13.is_ok() && b14.is_ok() && b15.is_ok() && refused.len() == 1 && refused[0].code == "BILL_NO_TAKEN" && m.with(|x| x.sales.len()) == 14,
        format!("refused={:?} server={}", refused.iter().map(|r| (&r.number, &r.code)).collect::<Vec<_>>(), m.with(|x| x.sales.len())),
    );
    let rep = status_report(&s, &dir, &m.url, true, now.unix);
    let session = std::fs::read_to_string(dir.join("session.test")).unwrap_or_default();
    let token = serde_json::from_str::<serde_json::Value>(&session).ok().and_then(|v| v["r"].as_str().map(str::to_string)).unwrap_or_else(|| "rt-".into());
    let shown = everything_shown(&s, &h).unwrap_or_else(|e| format!("UNREADABLE {e}"));
    let forms = key_forms(&dir);
    let key_seen = forms.len() != 6 || shown.starts_with("UNREADABLE") || forms.iter().any(|k| rep.contains(k.as_str()) || shown.contains(k.as_str()));
    check(
        "--status shows shop, series, counts, last sync, the spare key copy and no secrets",
        rep.contains(mock::TENANT)
            && rep.contains("till series:      C1")
            && rep.contains("refused:          1")
            && rep.contains("spare key copy:   deposited ")
            && rep.contains(", version 1")
            && !rep.contains(&token)
            && !rep.contains(mock::ANON)
            && !rep.contains(mock::PASSWORD)
            && !rep.contains("never")
            && !key_seen,
        rep.lines().take(3).collect::<Vec<_>>().join(" | "),
    );
    // ---- another shop's login is refused for this file
    let other = test_spec(&dir, &m.url, fast_knobs());
    // two more rounds of the shop's copy: the second began after the last change
    let rounds = h.status().shop_rounds;
    let round = wait(&h, Duration::from_secs(20), |s| s.shop_rounds >= rounds + 2);
    drop(h);
    std::thread::sleep(Duration::from_millis(100));
    let _ = std::fs::remove_file(dir.join("session.test"));
    if let Ok(spec) = other {
        if let Ok(h2) = sync::start(spec) {
            let _ = wait(&h2, Duration::from_secs(5), |s| matches!(s.phase, Phase::SignedOut | Phase::NeedSignIn));
            h2.sign_in(mock::OTHER_EMAIL.into(), mock::PASSWORD.into());
            let refused = wait(&h2, Duration::from_secs(10), |s| s.phase == Phase::LinkRefused);
            check("another shop's sign-in is refused for this file", refused && !dir.join("session.test").exists(), h2.status().link_error);
            h2.stop();
        }
    }
    let differ = copy_differences(&m, &s, &now);
    check("the shop's copy holds the server's rows", round && differ.is_empty() && count(s.conn(), "SELECT COUNT(*) FROM shop_products") == 120, format!("{differ:?}"));
    drop(s);
    let _ = std::fs::remove_dir_all(&dir);
}

/// Each tax mode against the mock, which books by the independent reference of the
/// server's SQL: bills with several loose lines, mixed GST and bill discounts must all
/// arrive with the server's total (no TOTAL_DIFFERS).
pub fn tax_mode_flow(check: &mut dyn FnMut(&str, bool, String)) {
    for (k, mode) in ["INCLUSIVE", "NONE"].into_iter().enumerate() {
        let dir = std::env::temp_dir().join(format!("bookledger-till-selftest-mode-{k}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let m = Mock::start(11 + k as u64);
        m.seed_catalogue(120);
        m.with(|s| s.tax_mode = mode.into());
        let now = SystemClock { offset_minutes: 330 }.now();
        let mut s = match open_till_store(&dir, &key_source(&dir), now.unix) {
            Ok(s) => s,
            Err(e) => return check("open a test till file", false, format!("{e:?}")),
        };
        let h = match test_spec(&dir, &m.url, fast_knobs()).and_then(sync::start) {
            Ok(h) => h,
            Err(e) => return check("start the sync thread", false, e),
        };
        h.sign_in(mock::EMAIL.into(), mock::PASSWORD.into());
        let linked = wait(&h, Duration::from_secs(10), |st| st.phase == Phase::Linked && st.pulls >= 1);
        let _ = s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: now, opening_cash: 0, count_skipped: false });
        let all = s.search_products("Item", 120).0;
        let loose: Vec<_> = all.iter().filter(|p| p.loose).cloned().collect();
        let packs: Vec<_> = all.iter().filter(|p| !p.loose).cloned().collect();
        let (mut saved, mut old_rule_differs) = (0, 0);
        for i in 0..15usize {
            let mut b = Bill { lines: Vec::new(), discount: 0, customer_id: None, mode: s.tax_mode() };
            for j in 0..(2 + i % 3) {
                let p = &loose[(i * 3 + j) % loose.len().max(1)];
                b.add(line(p, 1 + ((i * 7919 + j * 104_729) % 2_500) as i64));
            }
            b.add(line(&packs[i % packs.len().max(1)], MILLI * (1 + i as i64 % 3)));
            if i % 2 == 0 {
                b.discount = (b.totals().gross / 13).max(1);
            }
            // the old per-line rounding, to show this flow would catch a difference
            let old: i64 = b.lines.iter().map(Line::amount).sum::<i64>() - b.discount;
            let t = b.totals().total;
            old_rule_differs += (b.mode == TaxMode::Inclusive && old != t) as usize;
            if s.save_bill(now, b, vec![(Method::Cash, t)], 0).is_ok() {
                saved += 1;
            }
        }
        h.wake();
        let done = wait(&h, Duration::from_secs(20), |_| owed(&s) == 0);
        let (sales, differs, seen) = m.with(|x| (x.sales.len(), x.total_differs, x.total_differs_seen.first().cloned().unwrap_or_default()));
        check(
            &format!("{mode}: 15 bills with loose lines and discounts booked with the server's totals"),
            linked && done && saved == 15 && sales == 15 && differs == 0,
            format!("linked={linked} saved={saved} server={sales} TOTAL_DIFFERS={differs} {seen}"),
        );
        if mode == "INCLUSIVE" {
            check("INCLUSIVE: the old per-line rounding would have differed on some of them", old_rule_differs > 0, format!("{old_rule_differs} of 15"));
        }
        h.stop();
        drop(s);
        let _ = std::fs::remove_dir_all(&dir);
    }
}

// ---------------------------------------------------------------------------- chaos

#[derive(Debug, Default)]
pub struct ChaosReport {
    pub runs: usize,
    pub kills: usize,
    pub bills: i64,
    pub voids: i64,
    pub returns: i64,
    pub shifts: i64,
    pub customers: i64,
    pub writes: u64,
    pub faults: u64,
    pub faults_after_commit: u64,
    pub write_faults: u64,
    pub refused: usize,
    pub problems: Vec<String>,
}

/// The child: one till process. `mode` "work" bills until killed; "drain" sends until
/// nothing is owed and exits 0 (2 if it gives up).
pub fn chaos_child(dir: &Path, url: &str, seed: u64, mode: &str) -> i32 {
    let now = || SystemClock { offset_minutes: 330 }.now();
    // both threads fold the -wal in, every few saves
    crate::store::CHAOS_FOLD_PAGES.store(30, std::sync::atomic::Ordering::Relaxed);
    let mut s = match open_till_store(dir, &key_source(dir), now().unix) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("sync child: open failed: {e:?}");
            return 3;
        }
    };
    let spec = match test_spec(dir, url, fast_knobs()) {
        Ok(x) => x,
        Err(e) => {
            eprintln!("sync child: {e}");
            return 3;
        }
    };
    let h = match sync::start(spec) {
        Ok(h) => h,
        Err(e) => {
            eprintln!("sync child: {e}");
            return 3;
        }
    };
    if !dir.join("session.test").exists() {
        h.sign_in(mock::EMAIL.into(), mock::PASSWORD.into());
    }
    if mode == "drain" {
        let ok = wait(&h, Duration::from_secs(900), |st| {
            if matches!(st.phase, Phase::SignedOut | Phase::LinkRefused | Phase::Failed) {
                return true;
            }
            // and the shop's copy went round once since this start
            st.phase == Phase::Linked && owed(&s) == 0 && st.shop_rounds > 0
        });
        let st = h.status();
        let left = owed(&s);
        // `last_error` is the last transient failure (the faults never stop); not a verdict.
        println!("drain: phase={:?} owed={left} last_error={}", st.phase, st.error);
        // The thread must be gone before this process exits (SyncHandle::shutdown).
        h.stop();
        return if ok && st.phase == Phase::Linked && left == 0 { 0 } else { 2 };
    }
    // linked and the catalogue pulled before the first bill
    if !wait(&h, Duration::from_secs(60), |st| st.phase == Phase::Linked && s.product_count() > 0) {
        let st = h.status();
        eprintln!("sync child: not linked: {:?} {}", st.phase, st.error);
        return 2;
    }
    let mut rng = seed | 1;
    let mut roll = move |n: u64| {
        rng ^= rng << 13;
        rng ^= rng >> 7;
        rng ^= rng << 17;
        rng % n.max(1)
    };
    let cashier = crate::store::Cashier { id: 1, name: "Selftest".into(), role: crate::store::Role::Owner };
    loop {
        if s.shift().is_none() {
            let _ = s.open_shift(Shift { id: String::new(), cashier_id: cashier.id, opened_at: now(), opening_cash: 50_000, count_skipped: false });
        }
        let r = roll(100);
        if r < 70 {
            let n = 1 + roll(4) as usize;
            let mut ps = Vec::new();
            for _ in 0..n {
                let q = format!("Item {}", roll(150));
                if let Some(p) = s.search_products(&q, 1).0.into_iter().next() {
                    ps.push(p);
                }
            }
            if ps.is_empty() {
                continue;
            }
            let cust = if roll(5) == 0 { s.customers("").first().map(|c| c.id) } else { None };
            let _ = sell(&mut s, &ps, cust, roll(1000));
        } else if r < 78 {
            if let Some(b) = s.recent_bills(10).into_iter().nth(roll(10) as usize) {
                let _ = s.void_bill(&b.id, &cashier, "chaos", now());
            }
        } else if r < 88 {
            if let Some(b) = s.recent_bills(10).into_iter().nth(roll(10) as usize) {
                let done = s.returned_qty(&b.id);
                let qty: Vec<i64> = b.bill.lines.iter().enumerate().map(|(i, l)| if i == 0 { (l.qty - done.first().copied().unwrap_or(0)).min(MILLI).max(0) } else { 0 }).collect();
                if qty[0] > 0 {
                    let _ = s.save_return(now(), &b.id, &qty, crate::store::first_refund(b.bill.customer_id.is_some()));
                }
            }
        } else if r < 93 {
            let n = roll(1_000_000);
            let _ = s.add_customer(&format!("Chaos {n}"), &format!("98{n:08}"), "", now());
        } else if r < 96 {
            let _ = s.close_shift(s.expected_cash(), "", now());
        }
        h.wake();
        // a busy counter, not a flood: the sender has to keep up through the faults
        std::thread::sleep(Duration::from_millis(3 + roll(10)));
    }
}

/// The shop's copy on this PC against the server's rows, every column of every row.
pub fn copy_differences(m: &Mock, s: &SqlStore, today: &crate::clock::Stamp) -> Vec<String> {
    use crate::shop::{columns_of, to_sql, TABLES};
    use rusqlite::types::Value as Sql;
    use serde_json::Value;
    let first = crate::shop::first_day(today);
    let mut out = Vec::new();
    let compare = |table: &str, rows: Vec<Value>| -> Result<(), String> {
        let cols = columns_of(s.conn(), table).map_err(|e| e.to_string())?;
        let mut want: Vec<Vec<Sql>> = Vec::new();
        for r in &rows {
            want.push(cols.iter().map(|c| to_sql(c, Some(r.get(&c.0).unwrap_or(&Value::Null)))).collect::<Result<_, _>>()?);
        }
        let names: Vec<String> = cols.iter().map(|c| format!("\"{}\"", c.0)).collect();
        let mut have: Vec<Vec<Sql>> = s
            .conn()
            .prepare(&format!("SELECT {} FROM shop_{table}", names.join(",")))
            .and_then(|mut q| q.query_map([], |r| (0..cols.len()).map(|i| r.get(i)).collect())?.collect())
            .map_err(|e| e.to_string())?;
        let id = cols.iter().position(|c| c.0 == "id").unwrap_or(0);
        let key = |r: &Vec<Sql>| format!("{:?}", r[id]);
        want.sort_by_key(key);
        have.sort_by_key(key);
        if want != have {
            let (w, h): (Vec<String>, Vec<String>) = (want.iter().map(key).collect(), have.iter().map(key).collect());
            let less = |a: &[String], b: &[String]| a.iter().filter(|x| !b.contains(x)).take(3).cloned().collect::<Vec<_>>();
            return Err(format!("server {} rows, here {}; not here {:?}; too many {:?}", w.len(), h.len(), less(&w, &h), less(&h, &w)));
        }
        Ok(())
    };
    let mut say = |table: &str, r: Result<(), String>| out.extend(r.err().map(|e| format!("{table}: {e}")));
    for t in TABLES {
        let rows: Vec<Value> = m.with(|x| x.table_mut(t.name).clone()).into_iter().filter(|r| t.day.and_then(|d| r[d].as_str()).is_none_or(|d| d >= first.as_str())).collect();
        if let Some(l) = &t.lines {
            let lines = m.with(|x| x.table_mut(l.name).clone());
            say(l.name, compare(l.name, lines.into_iter().filter(|x| rows.iter().any(|r| r["id"] == x[l.of])).collect()));
        }
        say(t.name, compare(t.name, rows));
    }
    out
}

pub(crate) type Rows = Vec<String>;
pub(crate) type Columns = std::collections::BTreeMap<&'static str, Vec<crate::shop::Column>>;

pub(crate) fn all_columns(s: &SqlStore) -> Columns {
    crate::shop::TABLES.iter().flat_map(|x| std::iter::once(x.name).chain(x.lines.as_ref().map(|l| l.name))).map(|n| (n, crate::shop::columns_of(s.conn(), n).expect("columns of the copy"))).collect()
}

/// All of a table and its lines in the copy, to be compared with [`on_server`].
pub(crate) fn here(s: &SqlStore, x: &crate::shop::Table, cols: &Columns) -> Rows {
    let mut all = Vec::new();
    for name in std::iter::once(x.name).chain(x.lines.as_ref().map(|l| l.name)) {
        let names: Vec<String> = cols[name].iter().map(|c| format!("\"{}\"", c.0)).collect();
        let mut q = s.conn().prepare(&format!("SELECT {} FROM shop_{name}", names.join(","))).expect("a table of the copy");
        let rows = q.query_map([], |r| (0..names.len()).map(|i| r.get::<_, rusqlite::types::Value>(i)).collect::<Result<Vec<_>, _>>()).expect("its rows");
        all.extend(rows.map(|r| format!("{name} {:?}", r.expect("a row"))));
    }
    all.sort();
    all
}

/// The same of the mock, as it is now.
pub(crate) fn on_server(s: &mut mock::State, x: &crate::shop::Table, cols: &Columns) -> Rows {
    use serde_json::Value;
    let first = crate::shop::first_day(&crate::clock::Stamp::from_unix(s.time(), 330));
    let rows: Vec<Value> = s.table_mut(x.name).iter().filter(|r| x.day.and_then(|d| r[d].as_str()).is_none_or(|d| d >= first.as_str())).cloned().collect();
    let mut all = Vec::new();
    let mut add = |name: &str, rows: &[Value]| {
        for r in rows {
            all.push(format!("{name} {:?}", cols[name].iter().map(|c| crate::shop::to_sql(c, Some(r.get(&c.0).unwrap_or(&Value::Null))).expect("a value that can be kept")).collect::<Vec<_>>()));
        }
    };
    if let Some(l) = &x.lines {
        let lines: Vec<Value> = s.table_mut(l.name).iter().filter(|y| rows.iter().any(|r| r["id"] == y[l.of])).cloned().collect();
        add(l.name, &lines);
    }
    add(x.name, &rows);
    all.sort();
    all
}

/// The tables that others change at any time while the till is killed again and again, and all that
/// they ever were on the server.
struct Moments {
    cols: Columns,
    past: std::collections::HashMap<&'static str, std::collections::HashSet<Rows>>,
    changes: u64,
    requests: u64,
    here: u64,
}

impl Moments {
    const TABLES: [&'static str; 3] = ["account_transactions", "purchases", "client_payments"];

    fn remember(&mut self, s: &mut mock::State) {
        for name in Self::TABLES {
            let rows = on_server(s, crate::shop::table(name).expect("a table"), &self.cols);
            self.past.entry(name).or_default().insert(rows);
        }
    }

    /// Before every tenth request: a line is deleted and written anew, in one step, or a new one comes.
    fn others(&mut self, s: &mut mock::State) {
        self.requests += 1;
        if self.requests % 10 != 0 {
            return;
        }
        self.changes += 1;
        let (n, name) = (self.changes, Self::TABLES[self.changes as usize % 3]);
        let at = (n * 7919) as usize % s.table_mut(name).len().max(1);
        let old = s.table_mut(name).get(at).and_then(|r| r["id"].as_str()).map(str::to_string);
        if let Some(old) = old.filter(|_| name != "purchases") {
            s.delete_row(name, &old);
        }
        s.upsert(name, serde_json::json!({"id": format!("new-{n:05}"), "tenant_id": mock::TENANT, "date": "2026-12-02", "amount": n}));
        self.remember(s);
    }

    /// A table that says it is all here must be as the server had it at one moment.
    fn check(&mut self, s: &SqlStore) -> Vec<String> {
        let mut wrong = Vec::new();
        for name in Self::TABLES {
            let t = crate::shop::table(name).expect("a table");
            if matches!(crate::shop::arrival(s, t), Ok(crate::shop::Arrival::Here { .. })) {
                self.here += 1;
                let rows = here(s, t, &self.cols);
                if !self.past[name].contains(&rows) {
                    wrong.push(format!("the shop's copy: {name} says it is here and never was so on the server ({} rows)", rows.len()));
                }
            }
        }
        wrong
    }
}

fn count(c: &rusqlite::Connection, sql: &str) -> i64 {
    c.query_row(sql, [], |r| r.get(0)).unwrap_or(-1)
}

pub fn chaos_run(n: usize, dir: &Path) -> ChaosReport {
    let _ = std::fs::remove_dir_all(dir);
    std::fs::create_dir_all(dir).ok();
    let mut rep = ChaosReport::default();
    let m = Mock::start(0x5EED_0F5E_ED00 ^ n as u64);
    m.seed_catalogue(150);
    m.seed_shop(120);
    // the run checks that a customer is sent before the first bill that names them: only new ones
    m.with(|s| s.table_mut("clients").clear());
    // The shop's tax mode for the whole run (a bill keeps the mode it was rung up in).
    // INCLUSIVE by default: most shops, and the mode with weighed lines to round.
    let mode = std::env::var("TILL_CHAOS_TAX_MODE").ok().filter(|v| ["INCLUSIVE", "EXCLUSIVE", "NONE"].contains(&v.as_str())).unwrap_or_else(|| "INCLUSIVE".into());
    println!("sync-chaos: shop tax mode {mode}");
    m.with(|s| s.tax_mode = mode.clone());
    let fy = SystemClock { offset_minutes: 330 }.now().fy();
    m.with(|s| {
        s.faults = Faults::heavy(1200);
        // short-lived sign-ins: renewals all the time, so kills land in them too
        s.access_ttl = Duration::from_secs(2);
        s.refuse_products.insert("PRD-00042".into());
        for k in [17, 230, 731, 1999] {
            s.take_bill_no(&format!("C1/{fy}/{k}"));
        }
    });
    // Other PCs and phones change things between any two requests of the till.
    let moments = open_till_store(dir, &key_source(dir), SystemClock { offset_minutes: 330 }.now().unix).map(|s| all_columns(&s));
    let moments = match moments {
        Ok(cols) => std::sync::Arc::new(std::sync::Mutex::new(Moments { cols, past: Default::default(), changes: 0, requests: 0, here: 0 })),
        Err(e) => {
            rep.problems.push(format!("the file does not open before the run: {e:?}"));
            return rep;
        }
    };
    let others = moments.clone();
    m.with(|s| {
        others.lock().expect("moments").remember(s);
        s.before = Some(Box::new(move |s, _| others.lock().expect("moments").others(s)));
    });
    let exe = std::env::current_exe().expect("own exe");
    let mut seed: u64 = 0x9E37_79B9_7F4A_7C15;
    let t0 = Instant::now();
    for i in 0..n {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        let mut child = match std::process::Command::new(&exe)
            .args(["--sync-chaos-child"])
            .arg(dir)
            .arg(&m.url)
            .arg((seed >> 8).to_string())
            .arg("work")
            .stdout(std::process::Stdio::null())
            .spawn()
        {
            Ok(c) => c,
            Err(e) => {
                rep.problems.push(format!("run {i}: could not start the child: {e}"));
                break;
            }
        };
        // the first run needs time to sign in and pull
        let ms = if i == 0 { 2500 } else { 60 + (seed >> 33) % 700 };
        std::thread::sleep(Duration::from_millis(ms));
        let exited = matches!(child.try_wait(), Ok(Some(_)));
        let _ = child.kill(); // SIGKILL / TerminateProcess
        let _ = child.wait();
        rep.runs += 1;
        // the shop's other PCs and phones do things too: the copy has to follow
        m.with(|s| {
            let k = (seed >> 13) % 120;
            s.put_bill(&format!("S{k:04}"), (seed >> 20) as usize % 6, i as u64 + 2);
            s.delete_row("account_transactions", &format!("account_transactions-{:04}", (seed >> 25) % 120));
            s.upsert("purchases", serde_json::json!({"id": format!("PUR-{i}"), "tenant_id": mock::TENANT, "date": "2026-12-02"}));
            moments.lock().expect("moments").remember(s);
        });
        match open_till_store(dir, &key_source(dir), SystemClock { offset_minutes: 330 }.now().unix) {
            Ok(s) => rep.problems.extend(moments.lock().expect("moments").check(&s).into_iter().map(|p| format!("run {i}: {p}"))),
            Err(e) => rep.problems.push(format!("run {i}: the file does not open: {e:?}")),
        }
        if exited {
            rep.problems.push(format!("run {i}: the child stopped by itself (see its error output)"));
            break;
        } else {
            rep.kills += 1;
        }
        if (i + 1) % 50 == 0 {
            let w = m.with(|s| (s.writes, s.faults_hit, s.sales.len()));
            println!("sync-chaos: {} / {n} kills, server writes {} faults {} sales {} ({} s)", i + 1, w.0, w.1, w.2, t0.elapsed().as_secs());
        }
    }
    // drain: no kills, no new work, the same faults: everything must still get through. Others go on
    // changing things the first time, so the copy is compared while they do; then nothing moves, and
    // it must be the same as the server.
    let mut drain_text = String::new();
    for others in [true, false] {
        m.with(|s| {
            s.faults = Faults::heavy(1200);
            if !others {
                s.before = None;
            }
        });
        let backlog = match open_till_store(dir, &key_source(dir), SystemClock { offset_minutes: 330 }.now().unix) {
            Ok(s) => count(s.conn(), "SELECT COUNT(*) FROM outbox WHERE state IN ('waiting','unconfirmed')"),
            Err(_) => -1,
        };
        let td = Instant::now();
        let out = std::process::Command::new(&exe).args(["--sync-chaos-child"]).arg(dir).arg(&m.url).arg("1").arg("drain").output();
        println!("sync-chaos: drain of {backlog} owed rows took {} ms", td.elapsed().as_millis());
        match out {
            Ok(o) => {
                let text = String::from_utf8_lossy(&o.stdout);
                drain_text += &format!("{text}{}", String::from_utf8_lossy(&o.stderr));
                print!("{text}");
                if !o.status.success() {
                    rep.problems.push(format!("drain did not finish ({}): {} {}", o.status, text.trim(), String::from_utf8_lossy(&o.stderr).trim()));
                }
            }
            Err(e) => rep.problems.push(format!("drain could not start: {e}")),
        }
        if others {
            let mut w = moments.lock().expect("moments");
            let in_kills = w.here;
            match open_till_store(dir, &key_source(dir), SystemClock { offset_minutes: 330 }.now().unix) {
                Ok(s) => rep.problems.extend(w.check(&s)),
                Err(e) => rep.problems.push(format!("the file does not open after the drain: {e:?}")),
            }
            println!("sync-chaos: the shop's copy beside {} changes of others: {in_kills} times a table said after a kill that it is here, {} of {} after the drain", w.changes, w.here - in_kills, Moments::TABLES.len());
            if w.changes < 10 || w.here == 0 {
                rep.problems.push(format!("the check of the shop's copy saw too little: {} changes, {} times here", w.changes, w.here));
            }
        }
    }
    let now = SystemClock { offset_minutes: 330 }.now();
    match open_till_store(dir, &key_source(dir), now.unix) {
        Ok(s) => {
            let c = s.conn();
            rep.bills = count(c, "SELECT COUNT(*) FROM bills");
            rep.voids = count(c, "SELECT COUNT(*) FROM outbox WHERE kind='void'");
            rep.returns = count(c, "SELECT COUNT(*) FROM returns");
            rep.shifts = count(c, "SELECT COUNT(*) FROM shifts");
            rep.customers = count(c, "SELECT COUNT(*) FROM outbox WHERE kind='customer'");
            let v = mock::verify(&m, c);
            rep.refused = v.refused;
            // rows still owed must all be held behind a refusal
            let held = crate::outbox::held_count(c).unwrap_or(-1);
            if v.held as i64 != held {
                rep.problems.push(format!("{} rows still owed, {} of them held behind a refusal", v.held, held));
            }
            rep.problems.extend(v.problems);
            for p in crate::store::integrity_problems(c) {
                rep.problems.push(format!("file: {p}"));
            }
            let (differs, seen) = m.with(|s| (s.total_differs, s.total_differs_seen.iter().take(3).cloned().collect::<Vec<_>>()));
            if differs > 0 {
                rep.problems.push(format!("{differs} bills flagged TOTAL_DIFFERS by the server: {seen:?}"));
            }
            let revoked = m.with(|s| s.revocations);
            if revoked > 0 {
                rep.problems.push(format!("the server revoked the sign-in {revoked} times (a renewal was lost and not recovered)"));
            }
            // the spare key copy: one version on the server, recorded here, never echoed
            let (versions, bad, echoed, direct, calls) = m.with(|x| (x.key_store.values().map(Vec::len).sum::<usize>(), x.key_bad, x.key_echoed, x.key_rpc_direct, x.key_calls));
            println!("sync-chaos: spare key copy: {calls} calls, {versions} version(s) held, recorded here: {}", crate::keycopy::status_line(&s));
            if versions != 1 || bad != 0 || echoed != 0 || direct != 0 || s.setting(crate::keycopy::DONE_UNIX).is_none() {
                rep.problems.push(format!("spare key copy: versions={versions} malformed={bad} echoed={echoed} direct_rpc={direct} recorded={:?}", s.setting(crate::keycopy::DONE_UNIX)));
            }
            let differ = copy_differences(&m, &s, &now);
            println!("sync-chaos: the shop's copy: {} rows of bills, {} tables differ", count(c, "SELECT COUNT(*) FROM shop_sale_items"), differ.len());
            rep.problems.extend(differ.into_iter().map(|d| format!("the shop's copy: {d}")));
            let rep_text = status_report(&s, dir, &m.url, true, now.unix);
            if key_forms(dir).iter().any(|k| rep_text.contains(k.as_str()) || drain_text.contains(k.as_str())) {
                rep.problems.push("the database key appears in --status or the till's output".into());
            }
        }
        Err(e) => rep.problems.push(format!("the file does not open after the run: {e:?}")),
    }
    m.with(|s| {
        rep.writes = s.writes;
        rep.faults = s.faults_hit;
        rep.faults_after_commit = s.faults_after_commit;
        rep.write_faults = s.write_faults;
    });
    println!("sync-chaos: {} ms", t0.elapsed().as_millis());
    rep
}

pub fn chaos_main(n: usize, dir: Option<PathBuf>) -> i32 {
    let dir = dir.unwrap_or_else(|| std::env::temp_dir().join(format!("bookledger-till-sync-chaos-{}", std::process::id())));
    println!("sync-chaos: {n} kills in {}", dir.display());
    let r = chaos_run(n, &dir);
    let pct = if r.writes > 0 { r.write_faults as f64 * 100.0 / r.writes as f64 } else { 0.0 };
    println!(
        "sync-chaos: runs={} kills={} bills={} voids={} returns={} shifts={} customers={} server_writes={} write_faults={} ({pct:.1}% of writes) after_commit={} all_faults={} refused={} problems={}",
        r.runs, r.kills, r.bills, r.voids, r.returns, r.shifts, r.customers, r.writes, r.write_faults, r.faults_after_commit, r.faults, r.refused, r.problems.len()
    );
    for p in r.problems.iter().take(30) {
        println!("  PROBLEM {p}");
    }
    if r.problems.is_empty() {
        let _ = std::fs::remove_dir_all(&dir);
        0
    } else {
        1
    }
}
