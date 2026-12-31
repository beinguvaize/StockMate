use super::*;
use ring::signature::{Ed25519KeyPair, KeyPair};
use serde_json::json;
use std::sync::{Arc, Mutex};

const T: &str = "shop-1";
const D: &str = "dddddddd-0000-4000-8000-000000000001";
/// 24 Dec 2026, 10:00 UTC
const NOW: i64 = 1_798_106_400;

/// A key of this test only.
fn key(n: u8) -> (Ed25519KeyPair, String) {
    let k = Ed25519KeyPair::from_seed_unchecked(&[n; 32]).unwrap();
    let public = hex(k.public_key().as_ref());
    (k, public)
}

fn iso(unix: i64) -> String {
    let s = crate::clock::Stamp::from_unix(unix, 0);
    format!("{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z", s.year, s.month, s.day, s.hour, s.minute, unix.rem_euclid(60))
}

fn signed(k: &Ed25519KeyPair, issued: i64, days: i64, over: Value) -> Value {
    let mut p = json!({"v": 2, "kid": "k1", "tenant": T, "device": D, "plan": "PRO", "status": "ACTIVE", "modules": ["payroll"], "request": "", "server_now": iso(issued), "expires_at": iso(issued + days * DAY)});
    for (f, v) in over.as_object().unwrap() {
        p[f] = v.clone();
    }
    let payload = p.to_string();
    json!({"kid": p["kid"], "sig": hex(k.sign(payload.as_bytes()).as_ref()), "payload": payload})
}

#[derive(Clone, Default)]
struct Beside(Arc<Mutex<Option<String>>>);

impl SecretStore for Beside {
    fn load(&self) -> Result<Option<String>, String> {
        Ok(self.0.lock().unwrap().clone())
    }
    fn save(&self, v: &str) -> Result<(), String> {
        *self.0.lock().unwrap() = Some(v.into());
        Ok(())
    }
    fn clear(&self) -> Result<(), String> {
        *self.0.lock().unwrap() = None;
        Ok(())
    }
}

/// A PC: the file, the credential store, a clock that can be set, a counter that cannot.
struct Pc {
    s: SqlStore,
    beside: Beside,
    k: Keeper,
    public: String,
    key: Ed25519KeyPair,
    clock: i64,
    up: Duration,
    this_pc: i64,
    dir: std::path::PathBuf,
}

impl Drop for Pc {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn pc(name: &str) -> Pc {
    let dir = std::env::temp_dir().join(format!("till-pass-{name}-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let s = crate::secure::open_till_store(&dir, &crate::synccheck::key_source(&dir), 0).unwrap();
    // These tests write some 200,000 times and lose no power: the disk need not be waited for each
    // time. On Windows that took over ten minutes.
    s.conn().pragma_update(None, "synchronous", "OFF").unwrap();
    let (key, public) = key(1);
    let beside = Beside::default();
    let k = Keeper::open(&s, Box::new(beside.clone()), &[("k1", &public)], T, D, 1);
    Pc { s, beside, k, public, key, clock: NOW, up: Duration::ZERO, this_pc: 1, dir }
}

impl Pc {
    fn contact(&mut self, server: i64, days: i64) {
        let a = self.answer(server, days);
        self.k.take(&mut self.s, &a, self.clock, self.up).unwrap();
    }
    /// The server's, to a request that the app sends now.
    fn answer(&mut self, server: i64, days: i64) -> Value {
        let n = self.k.ask(self.up).unwrap();
        signed(&self.key, server, days, json!({"request": n}))
    }
    /// The app runs for so long.
    fn run(&mut self, secs: i64) {
        for step in std::iter::repeat_n(3600, (secs / 3600) as usize).chain([secs % 3600]) {
            self.clock += step;
            self.up += Duration::from_secs(step as u64);
            self.k.tick(&mut self.s, self.clock, self.up);
        }
    }
    /// The PC is shut down for so long, and started.
    fn off(&mut self, secs: i64) {
        self.up = Duration::ZERO;
        self.opened(secs);
    }
    /// The app is closed for so long while the PC is on or asleep; the clock moves by `clock`.
    fn closed(&mut self, secs: i64, clock: i64) {
        self.up += Duration::from_secs(secs as u64);
        self.opened(clock);
    }
    fn opened(&mut self, clock: i64) {
        self.clock += clock;
        self.k = Keeper::open(&self.s, Box::new(self.beside.clone()), &[("k1", &self.public)], T, D, self.this_pc);
        self.k.tick(&mut self.s, self.clock, self.up);
    }
    fn at(&self) -> Standing {
        self.k.standing(self.clock)
    }
    fn days(&self) -> i64 {
        match self.at() {
            Standing::Good { days_left, .. } => days_left,
            s => panic!("{s:?}"),
        }
    }
}

#[test]
fn passes_are_off_until_there_is_a_key() {
    assert!(KEYS.is_empty(), "a key goes in only with the server's part and the owner's word");
    assert_eq!(AFTER_END, AfterEnd::ViewOnly);
}

#[test]
fn only_the_servers_pass_for_this_shop_and_pc_is_one() {
    let (k, public) = key(1);
    let (k0, public0) = key(2);
    let keys = [("k0", public0.as_str()), ("k1", public.as_str())];
    let check = |v: &Value| verify(v, &keys, T, D);
    let good = signed(&k, NOW, 30, json!({}));
    let p = check(&good).unwrap();
    assert_eq!((p.plan.as_str(), p.modules.len(), p.issued, p.ends), ("PRO", 1, NOW, NOW + 30 * DAY));
    assert!(check(&signed(&k0, NOW, 30, json!({"kid": "k0"}))).is_ok(), "the other key of a change");
    assert!(verify(&good, &keys, T, &D.to_uppercase()).is_ok());

    let mut changed = good.clone();
    changed["payload"] = json!(good["payload"].as_str().unwrap().replace("PRO", "ENTERPRISE"));
    assert_eq!(check(&changed), Err(PassError::BadSignature));
    assert_eq!(check(&signed(&k0, NOW, 30, json!({}))), Err(PassError::BadSignature), "another key's signature");
    assert_eq!(check(&signed(&k, NOW, 30, json!({"kid": "k9"}))), Err(PassError::UnknownKey("k9".into())));
    let mut moved = signed(&k0, NOW, 30, json!({}));
    moved["kid"] = json!("k0");
    assert_eq!(check(&moved), Err(PassError::Unreadable("key id")));
    assert_eq!(verify(&good, &keys, "shop-2", D), Err(PassError::OtherShop));
    assert_eq!(verify(&good, &keys, T, "dddddddd-0000-4000-8000-000000000002"), Err(PassError::OtherPc));
    assert_eq!(check(&signed(&k, NOW, 30, json!({"status": "SUSPENDED"}))), Err(PassError::ShopNotActive("SUSPENDED".into())));
    assert_eq!(check(&signed(&k, NOW, 400, json!({}))), Err(PassError::Unreadable("too long")));
    assert_eq!(check(&signed(&k, NOW, 30, json!({"v": 1}))), Err(PassError::Unreadable("version")));
    assert_eq!(check(&signed(&k, NOW, 30, json!({"modules": [1]}))), Err(PassError::Unreadable("modules")));
    for bad in [json!(null), json!({}), json!([1]), json!({"kid": "k1", "payload": "{}", "sig": "zz"}), json!({"kid": "k1", "payload": "{}", "sig": "é".repeat(64)})] {
        assert!(check(&bad).is_err());
    }
}

#[test]
fn thirty_days_and_then_what_the_owner_decides() {
    let mut p = pc("days");
    assert_eq!(p.at(), Standing::NoPass);
    assert!(!p.at().may_write(AfterEnd::Warn));
    p.contact(NOW, 30);
    assert_eq!(p.days(), 30);
    p.run(10 * 3600);
    p.off(14 * 3600);
    assert_eq!(p.days(), 29);
    p.off(28 * DAY);
    assert_eq!(p.days(), 1);
    p.off(DAY - 1);
    assert_eq!(p.days(), 1);
    assert!(p.at().may_write(AFTER_END));
    p.run(1);
    assert_eq!(p.at(), Standing::Over { days_ago: 0, ends: NOW + 30 * DAY });
    let may = |p: &Pc| [AfterEnd::ViewOnly, AfterEnd::MoreDays(3), AfterEnd::Warn].map(|a| p.at().may_write(a));
    assert_eq!(may(&p), [false, true, true]);
    p.off(3 * DAY - 1);
    assert_eq!(may(&p), [false, true, true]);
    p.off(1);
    assert_eq!(may(&p), [false, false, true]);
    // one contact and all is as before
    p.contact(NOW + 33 * DAY, 30);
    assert_eq!(p.days(), 30);
    assert_eq!(p.k.problem, None);
}

#[test]
fn turning_the_clock_back_gains_nothing() {
    let mut p = pc("back");
    p.contact(NOW, 30);
    p.off(20 * DAY);
    // back to the day of the contact
    p.off(-20 * DAY);
    assert_eq!(p.at(), Standing::ClockBehind { secs: 20 * DAY });
    assert!(!p.at().may_write(AfterEnd::Warn));
    // put right: ten days are left, as they were
    p.off(20 * DAY);
    assert_eq!(p.days(), 10);
    // a little behind: a warning, and the days go by the latest time
    p.off(-3600);
    assert_eq!(p.at(), Standing::Good { days_left: 10, ends: NOW + 30 * DAY, clock_behind: Some(3600) });
}

/// Set back a little every evening, so that it never looks wrong: the app's own running time.
#[test]
fn a_clock_that_is_held_still_does_not_hold_the_days() {
    let mut p = pc("still");
    p.contact(NOW, 7);
    let mut days = 0;
    while p.at().may_write(AFTER_END) {
        p.run(12 * 3600);
        p.off(-12 * 3600);
        days += 1;
        assert!(days < 30);
    }
    assert!(days <= 14, "7 days of running, 12 hours a day: {days}");
}

/// The nights of a PC that sleeps count, those of one that is shut down do not.
#[test]
fn a_pc_that_sleeps_counts_the_nights() {
    // the clock stands still each night
    let nights = |asleep: bool, clock: i64| {
        let mut p = pc("asleep");
        p.contact(NOW, 7);
        // as far behind as is let through
        p.clock -= 5 * 3600;
        let mut days = 0;
        while p.at().may_write(AFTER_END) {
            p.run(12 * 3600);
            if asleep {
                p.closed(12 * 3600, clock);
            } else {
                p.off(clock);
            }
            days += 1;
            assert!(days < 30);
        }
        (days, p.at())
    };
    // 12 hours of each day are lost: what this cannot see
    assert_eq!(nights(false, 0).0, 14);
    // asleep: the first morning the clock is behind what is certain
    assert_eq!(nights(true, 0), (1, Standing::ClockBehind { secs: 17 * 3600 }));
    // so it has to go with the time, and the days are the days of the pass
    let (days, end) = nights(true, 12 * 3600);
    assert_eq!(days, 7);
    assert!(matches!(end, Standing::Over { .. }), "{end:?}");
    // shut down on some nights: what the PC was on counts, and a counter that began again is no
    // way back
    let mut p = pc("mixed");
    p.contact(NOW, 7);
    for (ran, slept) in [(3600, 0), (100, 50), (0, 7200)] {
        let before = p.k.times.unwrap().ran;
        p.off(0);
        p.run(ran);
        p.closed(slept, 0);
        assert_eq!(p.k.times.unwrap().ran - before, ran + slept);
    }
}

#[test]
fn an_old_copy_of_the_file_brings_no_old_time() {
    let mut p = pc("copy");
    p.contact(NOW, 30);
    let old = (p.s.setting(PASS).unwrap(), p.s.setting(TIMES).unwrap());
    p.off(25 * DAY);
    // the old file, and the clock of that day
    p.s.set_setting(PASS, &old.0).unwrap();
    p.s.set_setting(TIMES, &old.1).unwrap();
    p.off(-25 * DAY);
    assert_eq!(p.at(), Standing::ClockBehind { secs: 25 * DAY });
    // the other way round: the credential store was emptied, the file knows
    p.off(25 * DAY);
    p.beside.clear().unwrap();
    p.off(-25 * DAY);
    assert_eq!(p.at(), Standing::ClockBehind { secs: 25 * DAY });
    // what another file on this PC wrote there says nothing about this one
    p.off(25 * DAY);
    p.beside.save(&format!("{T} another-pc {}", Times::at_contact(NOW + 900 * DAY, NOW, Duration::ZERO, 1).write())).unwrap();
    p.off(0);
    assert_eq!(p.days(), 5);
    assert_eq!(p.k.problem, None);
}

/// The note says: the last contact was today, by a clock that is 25 days back.
#[test]
fn an_edited_note_is_refused() {
    let mut p = pc("edited");
    p.contact(NOW, 30);
    p.off(25 * DAY);
    let ours = p.beside.load().unwrap().unwrap();
    let words: Vec<&str> = ours.split(' ').collect();
    let forged = Times::at_contact(NOW + 25 * DAY, NOW, Duration::ZERO, 1).write();
    let another = hmac::Key::new(hmac::HMAC_SHA256, &[7; 32]);
    let edited = [
        format!("{T} {D} {forged}"),
        format!("{T} {D} {forged} {}", words.last().unwrap()),
        sealed(&another, &format!("{T} {D} {forged}")),
        format!("{ours} {}", words.last().unwrap()),
        ours[..ours.len() - 2].to_string(),
        format!("{T} {D} "),
    ];
    for note in &edited {
        p.beside.save(note).unwrap();
        p.off(-25 * DAY);
        assert_eq!(p.at(), Standing::ClockBehind { secs: 25 * DAY }, "{note}");
        assert!(p.k.problem.as_deref().unwrap().contains("credential store"), "{note}");
        p.off(25 * DAY);
        assert_eq!(p.days(), 5, "{note}");
    }
    // the next time it is written it is ours again
    p.run(600);
    p.off(0);
    assert_eq!(p.k.problem, None);
    // the true note still brings the time back when the file is an old one
    p.s.set_setting(TIMES, &Times::at_contact(NOW, NOW, Duration::ZERO, 1).write()).unwrap();
    p.off(-25 * DAY);
    assert!(matches!(p.at(), Standing::ClockBehind { .. }));
    // and the key of the seal is not in the note
    assert!(!p.beside.load().unwrap().unwrap().contains(&p.s.setting(SEAL).unwrap()));
}

// ---- killed while a pass is saved ----

fn kill_dir() -> Option<std::path::PathBuf> {
    std::env::var_os("TILL_PASS_KILL_DIR").map(Into::into)
}

fn kill_keeper(dir: &std::path::Path) -> (SqlStore, Keeper, Ed25519KeyPair) {
    let s = crate::secure::open_till_store(dir, &crate::synccheck::key_source(dir), 0).unwrap();
    let (key, public) = key(1);
    let k = Keeper::open(&s, Box::new(crate::auth::FileSecret(dir.join("beside"))), &[("k1", &public)], T, D, 1);
    (s, k, key)
}

/// Not a test by itself: the till that is killed. Takes one pass after the other, each an hour
/// later than the last, on a clock that is wrong by another amount each time.
#[test]
fn child_of_the_pass_kill_test() {
    let Some(dir) = kill_dir() else { return };
    let (mut s, mut k, key) = kill_keeper(&dir);
    let mut n = k.times.map_or(0, |t| (t.contact - NOW) / 3600);
    loop {
        n += 1;
        let at = NOW + n * 3600;
        let asked = k.ask(Duration::ZERO).unwrap();
        k.take(&mut s, &signed(&key, at, 30, json!({"request": asked})), at - n, Duration::ZERO).unwrap();
        println!("\nTOOK {n}");
    }
}

/// A pass and its times are saved together or not at all, and one that the till said it took is
/// there. `TILL_KILLS=400` for a long run.
#[test]
fn killed_while_a_pass_is_saved() {
    use std::io::BufRead;
    let _alone = crate::alone();
    let kills = std::env::var("TILL_KILLS").ok().and_then(|n| n.parse().ok()).unwrap_or(25u64);
    let dir = std::env::temp_dir().join(format!("till-pass-kill-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let (mut last, mut unsaid, mut behind) = (0, 0, 0);
    for i in 0..kills {
        let mut child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["pass::tests::child_of_the_pass_kill_test", "--exact", "--nocapture"])
            .env("TILL_PASS_KILL_DIR", &dir)
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let mut lines = std::io::BufReader::new(child.stdout.take().unwrap()).lines().map_while(Result::ok).filter_map(|l| l.strip_prefix("TOOK ")?.parse::<i64>().ok());
        let mut said = lines.next().unwrap_or_else(|| panic!("kill {i}: the till did not start"));
        std::thread::sleep(Duration::from_micros(i * 7919 % 40_000));
        child.kill().unwrap();
        child.wait().unwrap();
        said = lines.last().unwrap_or(said);

        let (s, k, _) = kill_keeper(&dir);
        assert_eq!(k.problem, None, "kill {i}");
        let (pass, times) = (k.pass.as_ref().unwrap(), k.times.unwrap());
        let n = (times.contact - NOW) / 3600;
        assert_eq!((pass.issued, pass.ends, times.offset), (NOW + n * 3600, NOW + n * 3600 + 30 * DAY, n), "kill {i}: a pass with the times of another");
        assert!(n >= said && n > last, "kill {i}: pass {n}, the till said {said}, before it was {last}");
        assert_eq!(k.standing(pass.issued - n), Standing::Good { days_left: 30, ends: pass.ends, clock_behind: None }, "kill {i}");
        // the note is written after the file: never ahead of it
        let in_file = Times::parse(&s.setting(TIMES).unwrap()).unwrap();
        assert_eq!(in_file, times, "kill {i}");
        let note = std::fs::read_to_string(dir.join("beside")).unwrap();
        let note = Times::parse(&unsealed(k.seal.as_ref().unwrap(), &note).unwrap()[T.len() + D.len() + 2..]).unwrap();
        assert!(note.contact <= times.contact, "kill {i}");
        unsaid += u32::from(n > said);
        behind += u32::from(note.contact < times.contact);
        last = n;
    }
    println!("{kills} kills: {last} passes; {unsaid} times one was saved that the till had not said, {behind} times the note was one behind");
    let _ = std::fs::remove_dir_all(&dir);
}

/// What was saved is on the disk when the till says so, also if the power goes.
#[test]
fn the_store_waits_for_the_disk() {
    let dir = std::env::temp_dir().join(format!("till-pass-full-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    let s = crate::secure::open_till_store(&dir, &crate::synccheck::key_source(&dir), 0).unwrap();
    let full: i64 = s.conn().query_row("PRAGMA synchronous", [], |r| r.get(0)).unwrap();
    assert_eq!(full, 2, "2 is FULL");
    drop(s);
    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn a_pass_that_was_kept_aside_changes_nothing() {
    let mut p = pc("aside");
    let first = p.answer(NOW, 30);
    p.k.take(&mut p.s, &first, NOW, p.up).unwrap();
    assert_eq!(p.k.take(&mut p.s, &first, p.clock, p.up), Err(PassError::NotAsked), "one answer, once");
    p.off(10 * DAY);
    // even one that answers: it says a time that is over
    let old = p.answer(NOW, 30);
    assert_eq!(p.k.take(&mut p.s, &old, p.clock, p.up), Err(PassError::Old));
    assert_eq!(p.days(), 20);
    // a shorter one counts too: the plan ends
    p.contact(NOW + 10 * DAY, 2);
    assert_eq!(p.days(), 2);
    p.off(0);
    assert_eq!(p.days(), 2);
}

type InFile = Vec<(&'static str, Option<String>)>;

fn file(p: &Pc) -> InFile {
    [PASS, TIMES, SEAL].map(|k| (k, p.s.setting(k))).to_vec()
}

fn put_back(p: &mut Pc, old: &InFile) {
    for (k, v) in old {
        match v {
            Some(v) => p.s.set_setting(k, v).unwrap(),
            None => drop(p.s.conn().execute("DELETE FROM settings WHERE key = ?1", [k]).unwrap()),
        }
    }
}

/// The second Tester's way past the pass (#595): the clock is right, an old copy of the file is put
/// back with any note, and a real answer that was kept is given to the app once more. It gave 348
/// days for 30. The copy is made while the app waits for that very answer.
#[test]
fn a_kept_answer_wins_no_days_with_an_old_file() {
    for f in ["first contact", "before the first pass"] {
        for n in ["old", "none", "damaged", "of another till", "of now"] {
            for asks in [false, true] {
                let mut p = pc("kept");
                let mut copy = file(&p);
                if f == "first contact" {
                    p.contact(NOW, 30);
                    p.off(DAY);
                }
                let number = p.k.ask(p.up).unwrap();
                if f == "first contact" {
                    copy = file(&p);
                }
                let everything: String = p.s.conn().query_row("SELECT group_concat(value) FROM settings", [], |r| r.get(0)).unwrap();
                let note = p.beside.load().unwrap();
                assert!(!everything.contains(&number) && !note.iter().any(|n| n.contains(&number)), "the number is in memory only");
                let kept = signed(&p.key, p.clock, 30, json!({"request": number}));
                p.k.take(&mut p.s, &kept, p.clock, p.up).unwrap();
                p.off(29 * DAY);
                assert_eq!(p.days(), 1);

                let of_now = p.beside.load().unwrap().unwrap();
                put_back(&mut p, &copy);
                match n {
                    "old" => *p.beside.0.lock().unwrap() = note.clone(),
                    "none" => p.beside.clear().unwrap(),
                    "damaged" => p.beside.save(&format!("{of_now}0")).unwrap(),
                    "of another till" => p.beside.save(&of_now.replace(D, "dddddddd-0000-4000-8000-000000000002")).unwrap(),
                    _ => {}
                }
                p.off(2 * DAY);
                if asks {
                    p.k.ask(p.up).unwrap();
                }
                let before = (p.k.pass().cloned(), p.k.times);
                let said = p.k.take(&mut p.s, &kept, p.clock, p.up);
                assert_eq!(said, Err(PassError::NotAsked), "{f}, note {n}, asks {asks}");
                assert_eq!((p.k.pass().cloned(), p.k.times), before);
                assert!(!p.at().may_write(AFTER_END), "{f}, note {n}: {:?}", p.at());
            }
        }
    }
}

/// Stopped while it waits: the next start asks anew, and the answer to the old number is no answer.
#[test]
fn stopped_while_it_waits_for_the_answer() {
    let mut p = pc("waits");
    let mut seen = std::collections::HashSet::new();
    for _ in 0..50 {
        let late = p.answer(NOW, 30);
        p.off(5);
        assert_eq!(p.k.take(&mut p.s, &late, p.clock, p.up), Err(PassError::NotAsked), "nothing asked yet");
        let now = p.k.ask(p.up).unwrap();
        assert!(seen.insert(now.clone()) && now.len() == 32);
        assert_eq!(p.k.take(&mut p.s, &late, p.clock, p.up), Err(PassError::NotAsked), "the answer to the old one");
        assert_eq!(p.at(), Standing::NoPass);
    }
    p.contact(p.clock, 30);
    assert_eq!(p.days(), 30);
}

/// The time is set by the answer, so one that was held back would set it back by so much.
#[test]
fn an_answer_that_comes_late_is_refused() {
    let within = ANSWER_WITHIN.as_secs();
    for (after, good) in [(0, true), (within, true), (within + 1, false), (25 * DAY as u64, false)] {
        let mut p = pc("late");
        p.up = Duration::from_secs(1000);
        let a = p.answer(NOW, 30);
        p.up += Duration::from_secs(after);
        p.clock += after as i64;
        assert_eq!(p.k.take(&mut p.s, &a, p.clock, p.up).is_ok(), good, "{after} s");
    }
    // a newer request, a wrong answer: the first one's is not waited for any more
    let mut p = pc("late2");
    let a = p.answer(NOW, 30);
    let b = p.answer(NOW, 30);
    assert_eq!(p.k.take(&mut p.s, &a, NOW, p.up), Err(PassError::NotAsked));
    assert_eq!(p.k.take(&mut p.s, &b, NOW, p.up), Err(PassError::NotAsked), "one request, one answer");
    let (other, _) = key(9);
    let n = p.k.ask(p.up).unwrap();
    assert_eq!(p.k.take(&mut p.s, &signed(&other, NOW, 30, json!({"request": n})), NOW, p.up), Err(PassError::BadSignature));
    // and one without a number is no pass
    let mut none = serde_json::from_str::<Value>(a["payload"].as_str().unwrap()).unwrap();
    none.as_object_mut().unwrap().remove("request");
    let payload = none.to_string();
    let none = json!({"kid": "k1", "sig": hex(p.key.sign(payload.as_bytes()).as_ref()), "payload": payload});
    p.k.ask(p.up).unwrap();
    assert_eq!(p.k.take(&mut p.s, &none, NOW, p.up), Err(PassError::Unreadable("request")));
}

/// Clocks are wrong without any bad will. One contact must always be enough.
#[test]
fn an_honest_shop_with_a_wrong_clock_goes_on() {
    // wrong by a year at the contact, in either direction, and it stays wrong
    for wrong in [-365 * DAY, 365 * DAY, -40, 7 * 3600] {
        let mut p = pc("honest");
        p.clock += wrong;
        p.contact(NOW, 30);
        p.off(DAY);
        assert_eq!(p.days(), 29, "{wrong}");
        // someone puts it right
        p.off(-wrong);
        assert_eq!(p.days(), 29, "{wrong}");
        p.off(DAY);
        assert_eq!(p.days(), 28, "{wrong}");
    }
    // a year ahead for a moment, without the internet: the time was seen, so it counts ...
    let mut p = pc("ahead");
    p.contact(NOW, 30);
    p.off(365 * DAY);
    p.off(-364 * DAY);
    assert!(!p.at().may_write(AFTER_END));
    // ... until the next contact
    p.contact(NOW + DAY, 30);
    assert_eq!(p.days(), 30);
}

#[test]
fn a_changed_pass_in_the_file_is_no_pass() {
    let mut p = pc("changed");
    p.contact(NOW, 30);
    let v = p.s.setting(PASS).unwrap();
    p.s.set_setting(PASS, &v.replace("2027", "2028")).unwrap();
    p.off(0);
    assert_eq!(p.at(), Standing::NoPass);
    assert!(p.k.problem.as_deref().unwrap().contains("not signed"), "{:?}", p.k.problem);
    p.s.set_setting(PASS, &v).unwrap();
    p.s.set_setting(TIMES, "1 2 x").unwrap();
    p.beside.clear().unwrap();
    p.off(5 * DAY);
    assert_eq!(p.days(), 25, "the times were lost: by the clock, not before the pass");
}

/// A clock that is wrong at the contact by 1 to 60 days, and a shop that opens every day but
/// Sunday: exactly the days of the pass, never more.
#[test]
fn a_shop_that_opens_every_day_gets_exactly_the_days_of_the_pass() {
    let _alone = crate::alone();
    let mut p = pc("daily");
    let mut real = NOW;
    let mut wrong = Vec::new();
    for off in (1..=60).flat_map(|d| [d, -d]) {
        // the day on which it is put right, at night; 99 = never; 0 = right after the contact
        for put_right in [0, 99, 5] {
            real += 400 * DAY;
            p.clock = real + off * DAY;
            p.contact(real, 30);
            if put_right == 0 {
                p.clock = real;
            }
            let (mut open, mut last) = (0, -1);
            for day in 0..30 + off.abs() + 3 {
                if day == put_right && day > 0 {
                    p.clock -= off * DAY;
                }
                if put_right != 5 && day % 7 == 6 {
                    p.clock += DAY; // Sunday
                    continue;
                }
                p.off(3600);
                if p.at().may_write(AFTER_END) {
                    (open, last) = (open + 1, day);
                }
                p.run(9 * 3600);
                p.clock += 14 * 3600;
            }
            let all = if put_right == 5 { 30 } else { 26 };
            // behind by less than a week and put right while the app was closed: earlier, not later
            let good = if put_right == 5 && (-6..0).contains(&off) { last == 29 + off } else { (open, last) == (all, 29) };
            if !good {
                wrong.push(format!("{off} days ahead, put right on day {put_right}: open on {open} days, the last is {last}"));
            }
        }
    }
    assert!(wrong.is_empty(), "{} are wrong:\n{}", wrong.len(), wrong.join("\n"));
}

/// Any order of running, closing, contacts and turning the clock: the app never runs longer
/// after a contact than the pass is long, and a clock that nobody touched is never stopped.
#[test]
fn whatever_is_done_with_the_clock() {
    let _alone = crate::alone();
    let mut seed = 7u64;
    let mut any = |n: i64| {
        seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        ((seed >> 33) as i64) % n
    };
    for run in 0..60 {
        let mut p = pc("any");
        let honest = run % 2 == 0;
        let (mut real, mut contact, mut ran) = (NOW, NOW, 0i64);
        p.contact(real, 30);
        for _ in 0..40 {
            match any(if honest { 3 } else { 4 }) {
                0 => {
                    let t = any(20 * 3600);
                    let before = p.at().may_write(AFTER_END);
                    p.run(t);
                    (real, ran) = (real + t, ran + t);
                    if before && p.at().may_write(AFTER_END) {
                        assert!(ran < 30 * DAY, "ran {ran} s on one pass");
                    }
                }
                1 => {
                    let t = any(6 * DAY);
                    if any(2) == 0 {
                        p.off(t);
                    } else {
                        p.closed(t, t);
                        ran += t;
                    }
                    real += t;
                }
                2 if any(6) == 0 && real > contact => {
                    p.contact(real, 30);
                    (contact, ran) = (real, 0);
                    assert_eq!(p.days(), 30);
                }
                2 => {}
                _ => p.off(any(60 * DAY) - 45 * DAY),
            }
            assert!(p.k.times.unwrap().ran <= real - contact, "more than the time that passed");
            if honest {
                let left = contact + 30 * DAY - real;
                assert_eq!(p.at().may_write(AFTER_END), left > 0, "{:?} with {left} s left", p.at());
            }
        }
    }
}

/// Somebody puts a wrong clock right by hand, a little slow or fast. It is seen, whether the PC was
/// shut down, asleep or on (the second Tester of #600: two seconds slow stopped the shop for good).
#[test]
fn a_clock_put_right_by_hand_need_not_be_exact() {
    for wrong in [12 * 3600, 30 * DAY, -8 * DAY, -30 * DAY] {
        for pc_was in ["shut down", "asleep", "on"] {
            for off_by in [-300, -2, 0, 60] {
                let mut p = pc("byhand");
                p.clock += wrong;
                p.up = Duration::from_secs(5000);
                p.contact(NOW, 30);
                p.run(3600);
                let corrected = off_by - wrong;
                match pc_was {
                    "shut down" => p.off(2 * DAY + corrected),
                    "asleep" => p.closed(2 * DAY, 2 * DAY + corrected),
                    _ => {
                        p.run(2 * DAY);
                        p.clock += corrected;
                        p.run(60);
                    }
                }
                let what = format!("{wrong} s wrong, PC {pc_was}, put right {off_by} s off");
                // up to half a day more: 12 hours ahead and shut down may as well be a clock that is
                // still ahead, and the shorter time counts
                let near = |days: i64| (days..=days + 1).contains(&p.days());
                assert!(near(28), "{what}: {:?}", p.at());
                for _ in 0..5 {
                    p.closed(DAY, DAY);
                }
                assert!((23..=24).contains(&p.days()), "{what}, five days on: {:?}", p.at());
            }
        }
    }
}

/// The other way round: a clock that stays wrong, and goes a little wrong in its sleep, is not
/// taken for one that was put right. That would cost a shop with a clock a year ahead its pass.
#[test]
fn a_clock_that_drifts_is_not_put_right() {
    for wrong in [365 * DAY, 12 * 3600, -30 * DAY] {
        let mut p = pc("drifts");
        p.clock += wrong;
        p.contact(NOW, 30);
        p.run(3600);
        for _ in 0..10 {
            p.closed(DAY, DAY - 3);
        }
        assert_eq!(p.days(), 20, "{wrong}");
    }
}

/// The data of a broken PC goes on another one, which has been on for 40 days: they are not days of
/// the pass. There the counting begins, and goes on with that PC's counter.
#[test]
fn another_pcs_counter_is_not_time() {
    for note in [true, false] {
        let mut p = pc("moved");
        p.up = Duration::from_secs(5 * 3600);
        p.contact(NOW, 30);
        p.run(3600);
        if !note {
            p.beside.clear().unwrap();
        }
        p.this_pc = 2;
        p.up = Duration::from_secs(40 * DAY as u64);
        p.opened(DAY);
        assert_eq!((p.days(), p.k.times.unwrap().ran), (29, 3600));
        // asleep there with the clock standing still: seen
        p.closed(2 * DAY, 0);
        assert_eq!(p.k.times.unwrap().ran, 2 * DAY + 3600);
        assert_eq!(p.at(), Standing::ClockBehind { secs: DAY });
    }
}
