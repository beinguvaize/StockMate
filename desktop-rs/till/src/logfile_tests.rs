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

#[test]
fn a_crash_does_not_quote_the_text_it_was_working_on() {
    assert_eq!(unquoted("called `Option::unwrap()` on a None value"), "called [left out] on a None value");
    assert_eq!(unquoted("byte index 1 is not a char boundary; it is inside 'x' (bytes 0..3) of `A Name`"), "byte index 1 is not a char boundary; it is inside [left out] (bytes 0..3) of [left out]");
    assert_eq!(unquoted("ends in the middle \"A Name"), "ends in the middle [left out]");
    assert_eq!(unquoted("plain"), "plain");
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
