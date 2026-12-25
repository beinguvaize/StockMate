use super::*;

/// 25 December 2026, 14:03:07 in India.
const T: i64 = 1_798_187_587;

struct Dir(PathBuf);

impl Dir {
    fn new(name: &str) -> Dir {
        let d = std::env::temp_dir().join(format!("bookledger-till-log-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).expect("folder");
        Dir(d)
    }

    fn read(&self, name: &str) -> String {
        std::fs::read_to_string(self.0.join(name)).unwrap_or_default()
    }
}

impl Drop for Dir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

fn sink(d: &Dir, most: u64) -> Sink {
    Sink::new(&d.0, 330, most, Some("C:\\Users\\Some One".into()))
}

#[test]
fn one_line_each_with_the_shops_time() {
    let d = Dir::new("line");
    let mut s = sink(&d, MOST);
    s.say(T, "first\r\n  second\n\nthird\n");
    s.say(T + 60, "next");
    assert_eq!(d.read(FILE), "2026-12-25 14:03:07  first | second | third\n2026-12-25 14:04:07  next\n");
}

#[test]
fn a_new_start_goes_on_in_the_same_file() {
    let d = Dir::new("again");
    sink(&d, MOST).say(T, "one");
    sink(&d, MOST).say(T, "two");
    assert_eq!(d.read(FILE).lines().count(), 2);
}

#[test]
fn a_second_program_writes_below_the_till_that_has_the_file() {
    let d = Dir::new("beside");
    let mut first = sink(&d, 100);
    first.say(T, "first till");
    let mut second = sink(&d, 100).beside();
    for n in ["one", "two", "three", "four", "five"] {
        second.say(T, n);
    }
    first.say(T, "still here");
    let said: Vec<String> = d.read(FILE).lines().map(|l| l[21..].to_string()).collect();
    assert_eq!(said, ["first till", "one", "two", "three", "four", "five", "still here"]);
    assert!(!d.0.join(OLD).exists(), "only the till that has the file begins a new one");
}

#[test]
fn the_same_words_are_counted() {
    let d = Dir::new("same");
    let mut s = sink(&d, MOST);
    for _ in 0..500 {
        s.say(T, "no printer");
    }
    s.say(T, "other");
    s.say(T, "no printer");
    let said: Vec<String> = d.read(FILE).lines().map(|l| l[21..].to_string()).collect();
    assert_eq!(said, ["no printer", "the line before this one, 499 more times", "other", "no printer"]);
}

#[test]
fn two_files_at_most_and_none_longer_than_allowed() {
    let d = Dir::new("size");
    let mut s = sink(&d, 1000);
    for i in 0..200 {
        s.say(T, &format!("line {i}"));
    }
    let (now, old) = (d.read(FILE), d.read(OLD));
    assert!(now.len() <= 1000 && old.len() <= 1000, "{} {}", now.len(), old.len());
    assert!(now.ends_with("line 199\n"));
    // nothing is lost between the two
    let first: u32 = now.lines().next().and_then(|l| l.rsplit(' ').next()).and_then(|n| n.parse().ok()).expect("number");
    assert!(old.ends_with(&format!("line {}\n", first - 1)), "{old}");
    assert_eq!(std::fs::read_dir(&d.0).expect("folder").count(), 2);
}

#[test]
fn a_long_line_is_cut_between_letters() {
    let d = Dir::new("long");
    let mut s = sink(&d, MOST);
    s.say(T, &"\u{d35}".repeat(5000));
    assert_eq!(d.read(FILE).chars().count(), 21 + LINE + 3 + 1);
}

#[test]
fn the_users_name_is_not_in_it() {
    let d = Dir::new("home");
    let mut s = sink(&d, MOST);
    let p = "C:\\Users\\Some One\\AppData\\till.db";
    s.say(T, &format!("a {p} b {p:?}"));
    let said = d.read(FILE);
    assert!(!said.contains("Some One"), "{said}");
    assert!(said.contains("a ~\\AppData\\till.db b \"~\\\\AppData\\\\till.db\""), "{said}");
}

#[test]
fn a_folder_that_cannot_be_written_stops_nothing_and_is_tried_again() {
    let d = Dir::new("gone");
    let mut s = Sink::new(&d.0.join("later"), 330, MOST, None);
    s.say(T, "lost");
    assert!(s.file.is_none());
    std::fs::create_dir(d.0.join("later")).expect("folder");
    s.say(T, "kept");
    assert_eq!(d.read("later/till.log"), "2026-12-25 14:03:07  kept\n");
}

/// What a crash with these words leaves in the file.
fn crash(f: fn()) -> String {
    let words = std::panic::catch_unwind(f).expect_err("it crashes");
    crash_line("till/src/x.rs:7", Some("main"), words.as_ref())
}

#[test]
fn a_crash_says_its_place_and_no_word_that_was_put_together() {
    #[derive(Debug)]
    #[allow(dead_code)]
    struct Sale {
        total: i64,
        pin: [u8; 4],
    }
    let bare = "CRASH at till/src/x.rs:7 (thread main)";
    assert_eq!(crash(|| panic!("no customer {} with pin {}", std::hint::black_box("Anu Thomas"), std::hint::black_box(4071))), bare);
    assert_eq!(crash(|| std::hint::black_box(Err::<(), _>(Sale { total: 48_250, pin: [4, 0, 7, 1] })).unwrap()), bare);
    assert_eq!(crash(|| _ = std::hint::black_box("\u{d30}\u{d2e} Anu").split_at(1)), bare);
    assert_eq!(crash(|| std::panic::panic_any(48_250)), bare);
    // words that stand in the program
    assert_eq!(crash(|| panic!("the list is empty")), format!("{bare}: the list is empty"));
    assert_eq!(crash_line("?", None, &0), "CRASH at ? (thread without a name)");
}

#[test]
fn an_older_file_that_cannot_be_replaced_stops_nothing() {
    let d = Dir::new("held");
    std::fs::create_dir_all(d.0.join(OLD).join("not ours")).expect("folder");
    let mut s = sink(&d, 1000);
    for i in 0..200 {
        s.say(T, &format!("line {i}"));
        assert!(d.read(FILE).len() <= 1000);
        assert!(d.read(FILE).ends_with(&format!("line {i}\n")), "line {i}");
    }
    assert!(d.0.join(OLD).join("not ours").exists());
}

#[test]
fn what_was_said_while_nothing_could_be_written_is_not_only_counted() {
    let d = Dir::new("first");
    let mut s = Sink::new(&d.0.join("later"), 330, MOST, None);
    for _ in 0..3 {
        s.say(T, "no printer");
    }
    std::fs::create_dir(d.0.join("later")).expect("folder");
    for _ in 0..3 {
        s.say(T, "no printer");
    }
    s.say(T, "other");
    let said: Vec<String> = d.read("later/till.log").lines().map(|l| l[21..].to_string()).collect();
    assert_eq!(said, ["no printer", "the line before this one, 2 more times", "other"]);
}

#[test]
fn the_self_test_would_find_each_secret() {
    let found = crate::drive::log_secrets;
    let line = |w: &str| format!("2026-12-25 14:03:07  receipt C1/26-27/6: {w}\n");
    for w in [
        "pin 4071", "pin: [4, 0, 7, 1]", "1111", "mock-password-1", "owner@mock.test", "at-12-5f", "rt-3-a0", crate::mock::ANON,
        "9847012345", "+91 98470 12345", "98470-12345", "Ramesh K.", "4417", "32ABCDE1234F1Z5", "\u{20b9}5", "1250.00", "1,250.00", "12,34,567", "total: 48250",
        "total 500", "total: 500", "total:500", "paid=500", "(500)", "-500", "500/-", "Rs 500", "Rs.500", "Rs500", "5000.", "7", "500 of 700", "HTTP 400 500", "3 bills, 480", "1,250.00 more", "9847012345 times",
        "balance 45.5", "{\"total\":500}", "{\"n\":1,\"total\":500,\"x\":\"y\"}", "500rs", "500 rs", "45.5rs.", "INR 45.5",
        "98470.12345", "984_701_2345", "98470/12345", "98.47.01.23.45", "984-701-2345", "9847-01-2345", "98-47-01-23-45", "984 701 2345", "2026-12-250",
        "phone:98470/12345", "tel=984_701_2345", "98.470.123.45", "500rupees", "500 days", "500 of 700 rupees",
    ] {
        assert!(!found(&line(w)).is_empty(), "{w}");
    }
    for w in [
        "Unreachable: 127.0.0.1:59873: Connection refused (os error 61)", "refused it. (os error 10061)", "median 45.5 ms/frame", "HTTP 400 (invalid_credentials)",
        "till/src/app.rs:3114", "start: version 0.1.0, build 70358716, Windows 10.0.19045 (x86_64)",
        "3 bills wait", "12 entries, 1 more, 5 times", "the line before this one, 499 more times", "end, code 101", "at 14:03", "at 14:03:07.", "from 2026-12-25 on", "HTTP 503",
        "return against bill C1/26-27/12 not saved", "CRASH at till/src/app.rs:88 (thread main)", "tables not read: sales (HTTP 500)", "127.0.0.1:80 did not answer in 10 s",
        "waited 10 seconds", "512 KB", "1.5 MB free", "25-12-2026", "192.168.100.200 did not answer", "bill C1/26-27/123456", "(HTTP 500)", "median 45.5 ms/frame",
        "1 minute", "1 hour", "1 day", "1 row", "1 bill", "2 of 3 tables", "99%", "port 9100", "attempt 2", "offline for 30 days", "host:192.168.1.50", "app.rs:3114",
    ] {
        assert_eq!(found(&line(w)), Vec::<String>::new(), "{w}");
    }
}

#[test]
fn only_the_tills_own_words() {
    for t in ["till::app", "till", "bookledger_store::secure", "bookledger_print::spool", "bookledger_till"] {
        assert!(ours(t), "{t}");
    }
    for t in ["reqwest::connect", "rustls::client", "tillage", "winit"] {
        assert!(!ours(t), "{t}");
    }
}
