use super::*;
use crate::mock::{self, Mock, EMAIL, OTHER_EMAIL, PASSWORD, TENANT};
use crate::store::{Shift, TillStore};
use crate::synccheck::{fast_knobs, key_source, test_spec, wait};
use serde_json::json;
use std::path::PathBuf;

const LIMIT: Duration = Duration::from_secs(10);
const OWNER: &str = "aaaaaaaa-0000-4000-8000-000000000001";

/// A PC that was linked to a shop and made nothing.
struct Pc {
    dir: PathBuf,
    m: Mock,
}

impl Pc {
    fn new(name: &str) -> (Pc, SyncHandle) {
        let dir = std::env::temp_dir().join(format!("till-takeout-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let pc = Pc { dir, m: Mock::start(11) };
        pc.m.with(|s| s.upsert("users", json!({"id": OWNER, "tenant_id": TENANT, "name": "Meera", "roles": ["OWNER"], "status": "ACTIVE", "permissions": null, "deleted_at": null})));
        let h = pc.start();
        h.sign_in(EMAIL.into(), PASSWORD.into());
        assert!(wait(&h, LIMIT, |s| s.phase == Phase::Linked && s.pulls > 0 && s.people > 0), "{:?}", h.status());
        (pc, h)
    }
    fn start(&self) -> SyncHandle {
        start(test_spec(&self.dir, &self.m.url, fast_knobs()).unwrap()).unwrap()
    }
    fn far(&self) -> Option<Removal> {
        removal::read(&self.dir)
    }
    fn calls(&self) -> u64 {
        self.m.with(|s| s.unregister_calls)
    }
    fn finish(&self) -> Result<removal::Finished, String> {
        let session = self.dir.join("session.test");
        removal::finish(&self.dir, &key_source(&self.dir), 1_798_000_000, || match std::fs::remove_file(session) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(e.to_string()),
            _ => Ok(()),
        })
    }
}

impl Drop for Pc {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

fn ended(h: &SyncHandle) -> TakeOut {
    wait(h, LIMIT, |s| !matches!(s.take_out, TakeOut::None | TakeOut::Asking));
    h.status().take_out
}

fn ask(h: &SyncHandle) -> TakeOut {
    h.take_out(EMAIL.into(), PASSWORD.into());
    wait(h, LIMIT, |s| s.take_out == TakeOut::Asking);
    ended(h)
}

#[test]
fn the_owner_takes_it_out_and_it_can_be_linked_again() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("out");
    let first = std::fs::read(pc.dir.join("test.key")).unwrap();
    assert_eq!(ask(&h), TakeOut::Out);
    assert_eq!((pc.far(), pc.m.with(|s| s.removed.len())), (Some(Removal::Done), 1));
    // this PC's sign-in and the one for this; every other one of that person stays
    let outs = pc.m.with(|s| s.sign_outs.clone());
    assert_eq!(outs.iter().map(|o| o.1.as_str()).collect::<Vec<_>>(), ["local", "local"]);
    assert_ne!(outs[0].0, outs[1].0);
    assert!(!pc.dir.join("session.test").exists());
    let requests = pc.m.with(|s| s.requests);
    h.wake();
    h.read_now();
    h.retry_refused(None);
    std::thread::sleep(Duration::from_millis(400));
    assert_eq!(pc.m.with(|s| s.requests), requests, "nothing goes on after it");
    h.stop();
    pc.finish().unwrap();
    assert_eq!(pc.far(), None);

    let h = pc.start();
    assert!(wait(&h, LIMIT, |s| s.phase == Phase::NeedSignIn), "{:?}", h.status());
    h.sign_in(EMAIL.into(), PASSWORD.into());
    assert!(wait(&h, LIMIT, |s| s.phase == Phase::Linked && s.pulls > 0), "{:?}", h.status());
    h.stop();
    let s = crate::secure::open_till_store(&pc.dir, &key_source(&pc.dir), 0).unwrap();
    assert_eq!(s.setting("till_prefix").as_deref(), Some("C2"), "the first one is never given out again");
    assert_ne!(std::fs::read(pc.dir.join("test.key")).unwrap(), first);
}

#[test]
fn a_no_changes_nothing() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("no");
    let said = |h: &SyncHandle, why: NotOut| {
        assert_eq!(ended(h), TakeOut::No(why.clone()));
        assert_eq!(pc.far(), None, "{why:?}");
    };
    h.take_out(EMAIL.into(), "wrong".into());
    assert!(matches!(ended(&h), TakeOut::No(NotOut::SignIn(_))), "{:?}", h.status().take_out);
    // the server could not check it, or would not: that says nothing about the password
    for (code, words) in [(503, r#"{"msg":"upstream"}"#), (429, r#"{"msg":"rate limit"}"#), (403, r#"{"error_code":"new","msg":"no"}"#)] {
        pc.m.with(|s| s.sign_in_answer = Some((code, words.into())));
        assert!(matches!(ask(&h), TakeOut::No(NotOut::Other(_))), "{code} {:?}", h.status().take_out);
        assert_eq!(pc.far(), None);
    }
    // an answer that repeats the request, and one with a session in it
    for (code, words) in [(400, json!({ "email": EMAIL, "password": PASSWORD })), (201, json!({ "access_token": "ACCESS-1", "refresh_token": "REFRESH-1" }))] {
        pc.m.with(|s| s.sign_in_answer = Some((code, words.to_string())));
        ask(&h);
        let all = format!("{:?}", h.status());
        assert!(matches!(h.status().take_out, TakeOut::No(NotOut::Other(_))) && ![PASSWORD, "ACCESS-1", "REFRESH-1"].iter().any(|x| all.contains(x)), "{all}");
    }
    pc.m.with(|s| s.sign_in_answer = None);
    pc.m.with(|s| s.not_owners.insert(OWNER.into()));
    ask(&h);
    said(&h, NotOut::NotOwner);
    pc.m.with(|s| s.not_owners.clear());
    pc.m.with(|s| s.has_entries = true);
    ask(&h);
    said(&h, NotOut::HasEntries);
    pc.m.with(|s| s.has_entries = false);
    // the function is not there: this question did nothing, and it was the first
    pc.m.with(|s| s.unregister_script.push_back((404, json!({"code": "PGRST202", "message": "Could not find the function"}))));
    assert!(matches!(ask(&h), TakeOut::No(NotOut::Other(_))), "{:?}", h.status().take_out);
    assert_eq!(pc.far(), None);
    // every one of the sign-ins for it was ended, and the till's own was not
    let (outs, held) = (pc.m.with(|s| s.sign_outs.len()), pc.dir.join("session.test").exists());
    assert_eq!((outs, held), (3, true));

    // something was made on the PC: the server is not even asked
    let calls = pc.calls();
    let mut s = crate::secure::open_till_store(&pc.dir, &key_source(&pc.dir), 0).unwrap();
    s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: crate::clock::Stamp::from_unix(1_798_000_000, 330), opening_cash: 0, count_skipped: true }).unwrap();
    ask(&h);
    said(&h, NotOut::HasEntries);
    assert_eq!(pc.calls(), calls);
    // and the till goes on
    h.wake();
    assert!(wait(&h, LIMIT, |_| pc.m.with(|m| m.shifts.len()) == 1), "{:?}", h.status());
    h.stop();
}

#[test]
fn another_shops_owner_is_told_so() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("other");
    h.take_out(OTHER_EMAIL.into(), PASSWORD.into());
    assert_eq!(ended(&h), TakeOut::No(NotOut::OtherShop));
    assert_eq!((pc.far(), pc.calls()), (None, 0));
    h.stop();
}

/// It was done, and the answer was lost: asked again, by the same sign-in or after a restart.
#[test]
fn a_lost_answer_is_asked_for_again() {
    let _alone = crate::alone();
    for restart in [false, true] {
        let (pc, h) = Pc::new(&format!("lost{restart}"));
        pc.m.with(|s| s.lose_unregister = if restart { 1000 } else { 2 });
        h.take_out(EMAIL.into(), PASSWORD.into());
        if restart {
            assert!(wait(&h, LIMIT, |s| matches!(s.take_out, TakeOut::Waiting(_))), "{:?}", h.status());
            assert_eq!(pc.far(), Some(Removal::Begun));
            pc.finish().unwrap_err();
            h.stop();
            pc.m.with(|s| s.lose_unregister = 0);
            let h = pc.start();
            assert!(wait(&h, LIMIT, |s| s.take_out == TakeOut::Out), "{:?}", h.status());
            h.stop();
        } else {
            assert!(wait(&h, LIMIT, |s| s.take_out == TakeOut::Out), "{:?}", h.status());
            assert_eq!(pc.calls(), 3);
            h.stop();
        }
        assert_eq!(pc.far(), Some(Removal::Done));
        pc.finish().unwrap();
    }
}

/// Killed after "begun" and before the question: the server says that the PC is still in the shop.
#[test]
fn begun_and_never_asked_is_undone_by_the_servers_word_only() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("begun");
    h.stop();
    removal::write(&pc.dir, Removal::Begun).unwrap();
    pc.m.with(|s| (0..3).for_each(|_| s.unregister_script.push_back((503, json!({"message": "upstream"})))));
    let requests = pc.m.with(|s| s.reads.clone());
    let h = pc.start();
    assert!(wait(&h, LIMIT, |s| matches!(&s.take_out, TakeOut::Waiting(w) if !w.is_empty())), "{:?}", h.status());
    assert!(wait(&h, LIMIT, |s| s.take_out == TakeOut::No(NotOut::AskAgain)), "{:?}", h.status());
    assert_eq!((pc.far(), pc.calls()), (None, 4));
    // nothing else was asked for meanwhile; now the till goes on
    assert!(wait(&h, LIMIT, |s| s.phase == Phase::Linked && s.pulls > 0), "{:?}", h.status());
    assert_ne!(pc.m.with(|s| s.reads.clone()), requests);
    assert_eq!(ask(&h), TakeOut::Out);
    h.stop();
}

/// After a lost answer a "no such function" is no answer: how the PC stands is looked up.
#[test]
fn a_refused_question_after_a_lost_answer_is_not_a_no() {
    let _alone = crate::alone();
    let gone = || (404, json!({"code": "PGRST202", "message": "Could not find the function"}));
    for done in [true, false] {
        let (pc, h) = Pc::new(&format!("switch{done}"));
        pc.m.with(|s| {
            if done {
                s.lose_unregister = 1;
            } else {
                s.unregister_script.push_back((503, json!({"message": "upstream"})));
            }
        });
        // the first answer is lost (or never was one); from then on the function is switched off
        let mut n = 0;
        pc.m.with(|s| s.before = Some(Box::new(move |s: &mut mock::State, path: &str| {
            if path.ends_with("till_unregister") {
                n += 1;
                if n > 1 {
                    s.unregister_script.push_back(gone());
                }
            }
        })));
        h.take_out(EMAIL.into(), PASSWORD.into());
        if done {
            assert!(wait(&h, LIMIT, |s| s.take_out == TakeOut::Out), "{:?}", h.status());
        } else {
            assert!(wait(&h, LIMIT, |s| matches!(s.take_out, TakeOut::No(NotOut::Other(_)))), "{:?}", h.status());
            assert_eq!(pc.far(), None);
        }
        h.stop();
    }
}

/// No server at all: it never left, so nothing has changed. With an earlier question it is not known.
#[test]
fn no_contact() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("offline");
    h.stop();
    let spec = |url: &str| test_spec(&pc.dir, url, fast_knobs()).unwrap();
    let nobody = format!("http://127.0.0.1:{}", std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port());
    let h = start(spec(&nobody)).unwrap();
    h.take_out(EMAIL.into(), PASSWORD.into());
    assert!(wait(&h, LIMIT, |s| matches!(s.take_out, TakeOut::No(NotOut::NoContact(_)))), "{:?}", h.status());
    assert_eq!(pc.far(), None);
    h.stop();
    removal::write(&pc.dir, Removal::Begun).unwrap();
    let h = start(spec(&nobody)).unwrap();
    assert!(wait(&h, LIMIT, |s| matches!(&s.take_out, TakeOut::Waiting(w) if !w.is_empty())), "{:?}", h.status());
    std::thread::sleep(Duration::from_millis(600));
    assert!(matches!(h.status().take_out, TakeOut::Waiting(_)) && pc.far() == Some(Removal::Begun), "silence never undoes it");
    h.stop();
}

fn a_shift(pc: &Pc) -> crate::store::SqlStore {
    let mut s = crate::secure::open_till_store(&pc.dir, &key_source(&pc.dir), 0).unwrap();
    s.open_shift(Shift { id: String::new(), cashier_id: 1, opened_at: crate::clock::Stamp::from_unix(1_798_000_000, 330), opening_cash: 0, count_skipped: true }).unwrap();
    s
}

fn taken_out(s: &crate::store::SqlStore) -> bool {
    s.setting(removal::TAKEN_OUT).is_some_and(|v| !v.is_empty())
}

/// The till was killed while its question was on the way, asked again, was told "still in the shop", and
/// then the first question was carried out. Nothing was made here: the removal is ended.
#[test]
fn a_question_carried_out_later_is_noticed_at_the_next_start() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("late");
    h.stop();
    pc.m.with(|s| s.remove_devices());
    let h = pc.start();
    assert!(wait(&h, LIMIT, |s| s.take_out == TakeOut::Out), "{:?}", h.status());
    assert_eq!((pc.far(), pc.calls()), (Some(Removal::Done), 0));
    h.stop();
    assert_eq!(pc.finish(), Ok(removal::Finished::Gone));
    let h = pc.start();
    assert!(wait(&h, LIMIT, |s| s.phase == Phase::NeedSignIn), "{:?}", h.status());
    h.stop();
}

/// Something was made on it: nothing goes from the PC, nothing more is sent, and it is said. Also after
/// a restart, and until the server has the PC in the shop again.
#[test]
fn a_pc_with_entries_that_is_out_keeps_them_and_says_so() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("kept");
    h.stop();
    let s = a_shift(&pc);
    pc.m.with(|m| m.remove_devices());
    for _ in 0..2 {
        let h = pc.start();
        assert!(wait(&h, LIMIT, |st| !st.stopped.is_empty()), "{:?}", h.status());
        assert!(h.status().stopped.contains("taken out") && h.status().take_out == TakeOut::None, "{:?}", h.status());
        assert!(taken_out(&s));
        assert_eq!((pc.far(), removal::entries(s.conn())), (None, Ok(2)));
        assert_eq!(pc.m.with(|m| m.shifts.len()), 0);
        h.stop();
    }
    pc.m.with(|m| m.removed.clear());
    let h = pc.start();
    assert!(wait(&h, LIMIT, |_| pc.m.with(|m| m.shifts.len()) == 1), "{:?}", h.status());
    assert!(!taken_out(&s));
    h.stop();
}

/// It is carried out while the till runs, with an open shift that the server has: the next entry is
/// refused, and then the till knows why.
#[test]
fn it_is_noticed_while_a_shift_is_open() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("open-shift");
    let mut s = a_shift(&pc);
    h.wake();
    assert!(wait(&h, LIMIT, |_| pc.m.with(|m| m.shifts.len()) == 1), "{:?}", h.status());
    pc.m.seed_catalogue(1);
    h.read_now();
    assert!(wait(&h, LIMIT, |_| s.search_products("Item", 1).1 > 0), "{:?}", h.status());
    pc.m.with(|m| m.remove_devices());
    for _ in 0..2 {
        let p = s.search_products("Item", 1).0.remove(0);
        let line = crate::bill::Line { product_id: p.id, name: p.name.clone(), code: p.code.clone(), qty: crate::bill::MILLI, loose: p.loose, rate: p.rate, tax_bp: p.tax_bp, cost: p.cost };
        let b = crate::bill::Bill { lines: vec![line], discount: 0, customer_id: None, mode: crate::bill::TaxMode::Inclusive };
        let total = b.totals().total;
        s.save_bill(crate::clock::Stamp::from_unix(1_798_000_100, 330), b, vec![(crate::store::Method::Cash, total)], 0).unwrap();
    }
    h.wake();
    assert!(wait(&h, LIMIT, |_| taken_out(&s)), "{:?}", h.status());
    assert!(wait(&h, LIMIT, |st| st.stopped.contains("taken out")), "{:?}", h.status());
    // the second bill was not even tried
    let states: Vec<String> = s.conn().prepare("SELECT state FROM outbox WHERE kind = 'sale' ORDER BY seq").unwrap().query_map([], |r| r.get(0)).unwrap().flatten().collect();
    assert_eq!(states, ["refused", "waiting"]);
    assert_eq!(pc.m.with(|m| m.sales.len()), 0);
    h.stop();
}

/// The server had it out, and in the same moment a shift was opened here: at the end of the program
/// nothing is deleted.
#[test]
fn a_shift_opened_at_the_last_moment_is_kept() {
    let _alone = crate::alone();
    let (pc, h) = Pc::new("moment");
    assert_eq!(ask(&h), TakeOut::Out);
    let s = a_shift(&pc);
    h.stop();
    assert!(matches!(pc.finish(), Ok(removal::Finished::Kept(_))));
    assert!(taken_out(&s) && pc.far().is_none());
}
