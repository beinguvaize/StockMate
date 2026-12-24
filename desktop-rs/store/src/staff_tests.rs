use super::*;
use crate::secure::{open_till_store, KeySource};
use crate::store::MemoryStore;
use serde_json::json;

fn at(minute: i64) -> Stamp {
    Stamp::from_unix(1_798_000_000 + minute * 60, 330)
}

fn person(user_id: &str, roles: &[&str]) -> Person {
    Person { user_id: user_id.into(), name: user_id.to_uppercase(), roles: roles.iter().map(|r| r.to_string()).collect(), permissions: None, on: true }
}

fn shop() -> Vec<Person> {
    vec![person("meera", &["OWNER"]), person("fathima", &["STAFF"]), person("anil", &["SALES"]), person("joseph", &["SALES"])]
}

fn id(s: &SqlStore, user_id: &str) -> u32 {
    people(s).unwrap().iter().find(|p| p.user_id == user_id).unwrap().id
}

const OWNER: &str = "482913";

/// The owner has a PIN, Anil has 4071.
fn store() -> (SqlStore, u32, u32) {
    let mut s = MemoryStore::sample();
    ready(&mut s);
    let (meera, anil) = (id(&s, "meera"), id(&s, "anil"));
    (s, meera, anil)
}

fn ready(s: &mut SqlStore) {
    take_list(s, &shop(), at(0)).unwrap();
    let (meera, anil) = (id(s, "meera"), id(s, "anil"));
    set_pin(s, meera, OWNER, By::SignedIn { id: meera }, at(0)).unwrap();
    set_pin(s, anil, "4071", By::Owner { id: meera, pin: OWNER }, at(0)).unwrap();
}

fn wrong(left: u32) -> Res<Staff> {
    Err(StaffFail::WrongPin { left })
}

#[test]
fn the_scrambling_is_pbkdf2() {
    // from Python's hashlib.pbkdf2_hmac
    assert_eq!(hex(&pbkdf2(b"password", b"salt", 4096)), "c5e478d59288c841aa530db6845c4c8d962893a001ce4e11a4963873aa98134a");
    assert_eq!(hex(&pbkdf2(b"482913", b"00ff", 1)), "58b0930be6aa9f761aab08bd5d4d9c34142b8b3c8d3a21e8a35a9832d721070b");
    let (a, b) = (scramble("4071").unwrap(), scramble("4071").unwrap());
    assert_ne!(a, b, "a salt of its own");
    assert!(matches(&a, "4071") && !matches(&a, "4072") && !matches(&a, ""));
    for broken in ["", "4071", "pbkdf2-sha256$1$aa", "bcrypt$1$aa$bb", "pbkdf2-sha256$x$aa$bb", "pbkdf2-sha256$1$aa$"] {
        assert!(!matches(broken, "4071") && !matches(broken, ""), "{broken}");
    }
}

#[test]
fn the_right_pin_and_wrong_ones() {
    let (mut s, meera, anil) = store();
    assert_eq!(check(&mut s, anil, "4071", at(1)).unwrap().name, "ANIL");
    assert_eq!(check(&mut s, anil, OWNER, at(1)), wrong(4), "the owner's PIN opens only the owner's name");
    let joseph = id(&s, "joseph");
    assert_eq!(check(&mut s, joseph, "4071", at(1)), Err(StaffFail::NoPin));
    assert_eq!(check(&mut s, 1, "1111", at(1)), Err(StaffFail::NotHere), "not a sample cashier");
    // the right one begins the count again
    assert!(check(&mut s, anil, "4071", at(1)).is_ok());
    for left in [4, 3, 2, 1, 0] {
        assert_eq!(check(&mut s, anil, "9999", at(1)), wrong(left));
    }
    assert_eq!(check(&mut s, anil, "4071", at(2)), Err(StaffFail::Wait { seconds: 14 * 60 }), "also the right one waits");
    assert!(check(&mut s, meera, OWNER, at(2)).is_ok(), "nobody else waits");
    // after the wait one try, and the next wait
    assert_eq!(check(&mut s, anil, "9999", at(16)), wrong(0));
    assert_eq!(check(&mut s, anil, "4071", at(17)), Err(StaffFail::Wait { seconds: 14 * 60 }));
    assert!(check(&mut s, anil, "4071", at(31)).is_ok());
    assert_eq!(check(&mut s, anil, "9999", at(31)), wrong(4));
}

#[test]
fn a_try_counts_before_the_pin_is_looked_at() {
    let (mut s, _, anil) = store();
    // the program is closed after this
    for left in [4, 3, 2, 1, 0] {
        assert_eq!(count_try(&mut s, Counter::Of(anil), at(1)), Ok(left));
    }
    assert!(matches!(check(&mut s, anil, "4071", at(1)), Err(StaffFail::Wait { .. })));
}

#[test]
fn closing_the_program_and_setting_the_clock_back_end_no_wait() {
    let dir = std::env::temp_dir().join(format!("bookledger-staff-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&dir).unwrap();
    let key = KeySource::TestFile(dir.join("test.key"));
    let mut s = open_till_store(&dir, &key, at(0).unix).unwrap();
    ready(&mut s);
    let anil = id(&s, "anil");
    for _ in 0..TRIES {
        check(&mut s, anil, "9999", at(1)).unwrap_err();
    }
    drop(s);
    let mut s = open_till_store(&dir, &key, at(2).unix).unwrap();
    assert_eq!(check(&mut s, anil, "4071", at(2)), Err(StaffFail::Wait { seconds: 14 * 60 }));
    let year = 60 * 24 * 365;
    assert_eq!(check(&mut s, anil, "4071", at(-year)), Err(StaffFail::Wait { seconds: WAIT_MINUTES * 60 }));
    assert_eq!(check(&mut s, anil, "4071", at(5 - year)), Err(StaffFail::Wait { seconds: 10 * 60 }), "and it does not last a year");
    assert!(check(&mut s, anil, "4071", at(15 - year)).is_ok());
    drop(s);
    let _ = std::fs::remove_dir_all(dir);
}

#[test]
fn the_owner_chooses_how_long_the_wait_is() {
    let (mut s, meera, anil) = store();
    assert_eq!(wait(&s), 15);
    assert_eq!(set_wait(&mut s, 1, By::Owner { id: anil, pin: "4071" }, at(1)), Err(StaffFail::NotAllowed));
    assert_eq!(set_wait(&mut s, 1, By::Own { pin: "4071" }, at(1)), Err(StaffFail::NotAllowed));
    for minutes in [0, -1, 61, i64::MAX] {
        assert_eq!(set_wait(&mut s, minutes, By::SignedIn { id: meera }, at(1)), Err(StaffFail::Minutes));
    }
    set_wait(&mut s, 1, By::Owner { id: meera, pin: OWNER }, at(1)).unwrap();
    for _ in 0..TRIES {
        check(&mut s, anil, "9999", at(1)).unwrap_err();
    }
    assert_eq!(check(&mut s, anil, "4071", at(1)), Err(StaffFail::Wait { seconds: 60 }));
    assert!(check(&mut s, anil, "4071", at(2)).is_ok());
    // a value nobody could have chosen
    s.set_setting(WAIT_KEY, "0").unwrap();
    assert_eq!(wait(&s), 15);
}

#[test]
fn an_approval_by_pin_alone() {
    let (mut s, meera, anil) = store();
    let fathima = id(&s, "fathima");
    assert_eq!(approver(&mut s, OWNER, at(1)).unwrap().id, meera);
    assert_eq!(approver(&mut s, "4071", at(1)), wrong(4), "a cashier does not approve");
    set_approver(&mut s, fathima, true, By::Owner { id: meera, pin: OWNER }, at(1)).unwrap();
    set_pin(&mut s, fathima, "905318", By::Owner { id: meera, pin: OWNER }, at(1)).unwrap();
    assert_eq!(approver(&mut s, "905318", at(1)).unwrap().id, fathima);
    // a counter of its own
    for left in [4, 3, 2, 1, 0] {
        assert_eq!(approver(&mut s, "111111", at(1)), wrong(left));
    }
    assert!(matches!(approver(&mut s, OWNER, at(2)), Err(StaffFail::Wait { .. })));
    assert!(check(&mut s, meera, OWNER, at(2)).is_ok() && check(&mut s, anil, "4071", at(2)).is_ok());
    set_approver(&mut s, fathima, false, By::SignedIn { id: meera }, at(20)).unwrap();
    assert_eq!(approver(&mut s, "905318", at(20)), wrong(0));
    assert!(check(&mut s, fathima, "905318", at(20)).is_ok(), "the PIN itself stays");
}

#[test]
fn which_pins_are_taken() {
    let (mut s, meera, anil) = store();
    let by = || By::SignedIn { id: meera };
    for pin in ["", "123", "123456789", "12a4", "12 4", "४०७१", "-471"] {
        assert_eq!(set_pin(&mut s, anil, pin, by(), at(1)), Err(StaffFail::Digits { least: 4, most: 8 }), "{pin}");
    }
    assert_eq!(set_pin(&mut s, meera, "4071", by(), at(1)), Err(StaffFail::Digits { least: 6, most: 8 }), "an approver's is longer");
    for pin in ["0000", "1234", "8765", "1212", "123123", "77777777", "456789"] {
        assert_eq!(set_pin(&mut s, anil, pin, by(), at(1)), Err(StaffFail::TooEasy), "{pin}");
    }
    assert!(check(&mut s, anil, "4071", at(1)).is_ok(), "the old one stays when a new one is refused");
    // two people may have the same, but not two who approve
    let joseph = id(&s, "joseph");
    set_pin(&mut s, joseph, "4071", by(), at(1)).unwrap();
    let fathima = id(&s, "fathima");
    set_approver(&mut s, fathima, true, by(), at(1)).unwrap();
    assert_eq!(set_pin(&mut s, fathima, OWNER, by(), at(1)), Err(StaffFail::TooEasy));
    set_pin(&mut s, meera, OWNER, by(), at(1)).unwrap();
}

#[test]
fn who_may_set_a_pin() {
    let (mut s, meera, anil) = store();
    let joseph = id(&s, "joseph");
    assert_eq!(set_pin(&mut s, joseph, "5083", By::Owner { id: anil, pin: "4071" }, at(1)), Err(StaffFail::NotAllowed), "a cashier is no owner");
    assert_eq!(set_pin(&mut s, joseph, "5083", By::SignedIn { id: anil }, at(1)), Err(StaffFail::NotAllowed));
    assert_eq!(set_pin(&mut s, joseph, "5083", By::Own { pin: "" }, at(1)), Err(StaffFail::NoPin), "nobody gives themselves the first one");
    assert_eq!(set_pin(&mut s, anil, "5083", By::Own { pin: "4072" }, at(1)), Err(StaffFail::WrongPin { left: 4 }));
    set_pin(&mut s, anil, "5083", By::Own { pin: "4071" }, at(1)).unwrap();
    assert!(check(&mut s, anil, "5083", at(1)).is_ok());
    assert_eq!(set_approver(&mut s, anil, true, By::Own { pin: "5083" }, at(1)), Err(StaffFail::NotAllowed), "nobody makes themselves an approver");
    // a new PIN ends a wait
    for _ in 0..TRIES {
        check(&mut s, anil, "9999", at(1)).unwrap_err();
    }
    set_pin(&mut s, anil, "6194", By::Owner { id: meera, pin: OWNER }, at(1)).unwrap();
    assert!(check(&mut s, anil, "6194", at(1)).is_ok());
    clear_pin(&mut s, anil, By::Owner { id: meera, pin: OWNER }, at(1)).unwrap();
    assert_eq!(check(&mut s, anil, "6194", at(1)), Err(StaffFail::NoPin));
    assert_eq!(clear_pin(&mut s, meera, By::Own { pin: OWNER }, at(1)), Err(StaffFail::LastOwner));
}

#[test]
fn the_shops_list_changes() {
    let (mut s, meera, anil) = store();
    let ids: Vec<u32> = people(&s).unwrap().iter().map(|p| p.id).collect();
    assert!(ids.iter().all(|i| *i >= 101), "{ids:?}");
    // nothing changes with a list that cannot be right
    let mut off = shop();
    off[0].on = false;
    for list in [vec![], vec![person("anil", &["SALES"])], off] {
        assert_eq!(take_list(&mut s, &list, at(1)), Err(StaffFail::BadList));
    }
    assert!(check(&mut s, meera, OWNER, at(1)).is_ok() && check(&mut s, anil, "4071", at(1)).is_ok());
    // the same list again changes nothing; a new name is taken over
    let mut list = shop();
    list[2].name = "Anil K.".into();
    take_list(&mut s, &list, at(1)).unwrap();
    assert_eq!(check(&mut s, anil, "4071", at(1)).unwrap().name, "Anil K.");
    // switched off, or not in the list any more
    for gone in [true, false] {
        let mut without = list.clone();
        if gone { drop(without.remove(2)) } else { without[2].on = false }
        take_list(&mut s, &without, at(2)).unwrap();
        assert_eq!(check(&mut s, anil, "4071", at(2)), Err(StaffFail::NotHere));
        let old = people(&s).unwrap().into_iter().find(|p| p.id == anil).unwrap();
        assert!(old.name == "Anil K." && !old.on && !old.has_pin, "the name stays for old bills");
        take_list(&mut s, &list, at(3)).unwrap();
        assert_eq!((id(&s, "anil"), check(&mut s, anil, "4071", at(3))), (anil, Err(StaffFail::NoPin)), "back on: the same number, a new PIN");
        set_pin(&mut s, anil, "4071", By::SignedIn { id: meera }, at(3)).unwrap();
    }
    // a new person gets a new number
    list.push(person("ravi", &["DRIVER"]));
    take_list(&mut s, &list, at(4)).unwrap();
    assert!(!ids.contains(&id(&s, "ravi")));
    // made an owner: four digits are too few now
    list[2].roles = vec!["OWNER".into()];
    take_list(&mut s, &list, at(5)).unwrap();
    assert_eq!(check(&mut s, anil, "4071", at(5)), Err(StaffFail::NoPin));
}

#[test]
fn the_log_says_who_did_what_and_no_pin() {
    let (mut s, meera, anil) = store();
    for _ in 0..TRIES {
        check(&mut s, anil, "9999", at(1)).unwrap_err();
    }
    clear_pin(&mut s, anil, By::SignedIn { id: meera }, at(1)).unwrap();
    let rows: Vec<(String, Option<u32>, Option<u32>)> = s.conn().prepare("SELECT what, staff_id, by_id FROM staff_log ORDER BY id").unwrap().query_map([], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).unwrap().map(Result::unwrap).collect();
    let line = |w: &str, a, b| (w.to_string(), Some(a), b);
    assert_eq!(rows, [line("PIN_SET", meera, Some(meera)), line("PIN_SET", anil, Some(meera)), line("LAST_TRY", anil, None), line("PIN_GONE", anil, Some(meera))]);
}

/// `hasPermission` of the web, src/context/AuthContext.jsx, case by case.
#[test]
fn rights_are_the_webs() {
    let r = |roles: &[&str], p: Value| Rights::new(roles.iter().map(|r| r.to_string()).collect(), Some(p));
    for boss in ["OWNER", "GLOBAL_ADMIN"] {
        assert!(r(&[boss], Value::Null).may("payroll", "delete"));
    }
    let staff = r(&["STAFF"], Value::Null);
    assert!(staff.may("payroll", "view") && staff.may("sales", "delete") && !staff.may("purchases", "create"));
    let sales = r(&["SALES"], Value::Null);
    assert!(sales.may("daybook", "edit") && !sales.may("dashboard", "view"));
    let stock = r(&["INVENTORY"], Value::Null);
    assert!(stock.may("suppliers", "edit") && !stock.may("sales", "view"));
    let driver = r(&["DRIVER"], Value::Null);
    assert!(driver.may("vehicles", "view") && !driver.may("clients", "view"));
    let own = r(&["CUSTOM"], json!({"sales": {"view": true, "edit": false, "create": 1, "delete": 0}, "clients": true, "x": {"view": "", "edit": "yes", "create": null, "delete": []}}));
    let yes: Vec<_> = ["sales", "clients", "x", "payroll"].iter().flat_map(|m| ["view", "edit", "create", "delete"].map(|a| (*m, a))).filter(|(m, a)| own.may(m, a)).collect();
    assert_eq!(yes, [("sales", "view"), ("sales", "create"), ("x", "edit"), ("x", "delete")]);
    // the built-in role wins over the list of rights, as on the web
    assert!(!r(&["SALES"], json!({"payroll": {"view": true}})).may("payroll", "view"));
    assert!(!r(&[], Value::Null).may("sales", "view") && !Rights::default().may("sales", "view"));
}

#[test]
#[ignore = "a measurement"]
fn how_long_one_pin_takes() {
    let kept = scramble("4071").unwrap();
    let t = std::time::Instant::now();
    for _ in 0..10 {
        assert!(matches(&kept, "4071"));
    }
    println!("one PIN: {:?}", t.elapsed() / 10);
}
