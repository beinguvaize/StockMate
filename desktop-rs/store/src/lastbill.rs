//! The highest number the till has issued, kept OUTSIDE `till.db`.
//!
//! If someone puts an older copy of `till.db` back, the database alone cannot know that it is
//! old: it would give out the same bill numbers again. So every bill and return, once it is
//! saved in the database and before the till says so, is also added to the small file
//! `last-bill` beside it, and that is flushed too. A database that is behind this file is not
//! opened for selling (`OpenFail::Behind`).
//!
//! * The database comes first, so a stop in between leaves the file behind, never ahead.
//!   The next start brings it up to date.
//! * One line for each number: series, financial year, number, check value. A line cut off by
//!   a crash does not count. No amounts, no names.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};

pub const LAST_BILL_FILE: &str = "last-bill";
pub(crate) const NEW_FILE: &str = "last-bill.new";
const HEADER: &str = "bookledger last numbers 1";
/// Longer than this, the file is written afresh at the start of the till.
const LINES: usize = 5_000;

/// (series, financial year) and the highest number issued.
pub type Numbers = BTreeMap<(String, String), i64>;

/// What `last-bill` says.
#[derive(Debug, Default)]
pub struct Printed {
    pub numbers: Numbers,
    /// The file is there and can be trusted. A cut-off last line is normal.
    pub whole: bool,
    /// Cut off or long: write it afresh.
    tidy: bool,
}

fn line(series: &str, fy: &str, n: i64) -> String {
    let text = format!("{series}\t{fy}\t{n}");
    // FNV-1a: against torn writes, not against people
    let sum = text.bytes().fold(0x811c_9dc5u32, |h, b| (h ^ u32::from(b)).wrapping_mul(0x0100_0193));
    format!("{text}\t{sum:08x}")
}

fn parse(l: &str) -> Option<(String, String, i64)> {
    let f: Vec<&str> = l.split('\t').collect();
    let [series, fy, n, _] = f[..] else { return None };
    let n: i64 = n.parse().ok()?;
    (n > 0 && line(series, fy, n) == l).then(|| (series.to_string(), fy.to_string(), n))
}

fn raise(numbers: &mut Numbers, series: &str, fy: &str, n: i64) {
    let e = numbers.entry((series.into(), fy.into())).or_insert(n);
    *e = n.max(*e);
}

/// Changes nothing. No file = nothing printed, not `whole`. Every line that can be read
/// counts, also in a damaged file.
pub fn read(dir: &Path) -> std::io::Result<Printed> {
    let bytes = match std::fs::read(dir.join(LAST_BILL_FILE)) {
        Ok(b) => b,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Printed::default()),
        Err(e) => return Err(e),
    };
    let text = String::from_utf8_lossy(&bytes);
    let mut p = Printed { whole: true, ..Default::default() };
    let mut lines = text.split('\n').peekable();
    p.whole = lines.next() == Some(HEADER);
    let mut count = 0;
    while let Some(l) = lines.next() {
        count += 1;
        match parse(l) {
            Some((s, fy, n)) => raise(&mut p.numbers, &s, &fy, n),
            None if l.is_empty() => {}
            // the end: a write that was cut off
            None if lines.peek().is_none() => p.tidy = true,
            None => p.whole = false,
        }
    }
    p.tidy |= count > LINES || !p.whole;
    Ok(p)
}

/// The open file of a running till.
#[derive(Debug)]
pub struct LastBill {
    path: PathBuf,
    file: File,
    numbers: Numbers,
    /// The last write failed: the file may end in half a line and lacks a number.
    owed: bool,
}

impl LastBill {
    /// Opens the file, or makes it, and brings it up to `db`, the numbers in the database.
    /// The caller has made sure that the database is not behind. `first`: nobody else has the
    /// file open, so it may be written afresh.
    pub fn open(dir: &Path, mut printed: Printed, db: &Numbers, first: bool) -> std::io::Result<LastBill> {
        let path = dir.join(LAST_BILL_FILE);
        let behind = db.iter().any(|(k, n)| *n > printed.numbers.get(k).copied().unwrap_or(0));
        for ((s, fy), n) in db {
            raise(&mut printed.numbers, s, fy, *n);
        }
        if first && (printed.tidy || !printed.whole) {
            let new = dir.join(NEW_FILE);
            let mut f = File::create(&new)?;
            f.write_all(format!("{HEADER}\n{}", all(&printed.numbers)).as_bytes())?;
            f.sync_all()?;
            drop(f);
            crate::store::chaos_pause();
            std::fs::rename(&new, &path)?;
            #[cfg(unix)]
            File::open(dir)?.sync_all()?;
        }
        let file = File::options().append(true).open(&path)?;
        let mut l = LastBill { path, file, numbers: printed.numbers, owed: behind };
        if behind {
            l.write_owed()?;
        }
        Ok(l)
    }

    /// Adds a number and flushes it to the disk.
    pub fn add(&mut self, series: &str, fy: &str, n: i64) -> std::io::Result<()> {
        raise(&mut self.numbers, series, fy, n);
        if self.owed {
            return self.write_owed();
        }
        self.write(&format!("{}\n", line(series, fy, n)))
    }

    /// Everything, on a new line: the file may end in half a one.
    fn write_owed(&mut self) -> std::io::Result<()> {
        self.write(&format!("\n{}", all(&self.numbers)))
    }

    fn write(&mut self, text: &str) -> std::io::Result<()> {
        // one write, so that a kill leaves all of it or none
        let r = self.file.write_all(text.as_bytes()).and_then(|()| flush(&self.file));
        self.owed = r.is_err();
        r.map_err(|e| std::io::Error::new(e.kind(), format!("{}: {e}", self.path.display())))
    }
}

fn all(numbers: &Numbers) -> String {
    numbers.iter().map(|((s, fy), n)| line(s, fy, *n) + "\n").collect()
}

/// As safe as SQLite's own flush of the bill just before it: on macOS that is a plain
/// `fsync`, where std would ask the disk to empty its own cache (`F_FULLFSYNC`).
fn flush(f: &File) -> std::io::Result<()> {
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        // SAFETY: the descriptor is open for as long as `f` is borrowed.
        if unsafe { libc::fsync(f.as_raw_fd()) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        Ok(())
    }
    #[cfg(not(target_os = "macos"))]
    f.sync_data()
}

/// How long [`LastBill::add`] takes in `dir`, in microseconds, shortest first: what it adds to
/// every save. For the crash test's report.
pub fn measure(dir: &Path, times: i64) -> std::io::Result<Vec<u128>> {
    let mut l = LastBill::open(dir, Printed::default(), &Numbers::new(), true)?;
    let mut took = Vec::new();
    for n in 1..=times {
        let t = std::time::Instant::now();
        l.add("C1", "26-27", n)?;
        took.push(t.elapsed().as_micros());
    }
    took.sort_unstable();
    Ok(took)
}

/// As printed on the bill. Returns have their own series, "C1R", and are printed as C1/26-27/R2.
fn printed_form(series: &str, fy: &str, n: i64) -> String {
    match series.strip_suffix('R') {
        Some(till) => format!("{till}/{fy}/R{n}"),
        None => format!("{series}/{fy}/{n}"),
    }
}

/// The last numbers of the newest financial year, for a person to compare with the paper.
pub fn newest(numbers: &Numbers) -> String {
    let year = numbers.keys().map(|(_, fy)| fy).max();
    let last: Vec<String> = numbers.iter().filter(|((_, fy), _)| Some(fy) == year).map(|((s, fy), n)| printed_form(s, fy, *n)).collect();
    last.join(", ")
}

/// The first number that was issued but is not in the database, with the database's last one.
pub fn ahead_of(printed: &Numbers, db: &Numbers) -> Option<(String, String)> {
    printed.iter().find_map(|((s, fy), n)| {
        let has = db.get(&(s.clone(), fy.clone())).copied().unwrap_or(0);
        let show = |n: i64| if n == 0 { "none".to_string() } else { printed_form(s, fy, n) };
        (*n > has).then(|| (show(*n), show(has)))
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("till-lastbill-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn numbers(v: &[(&str, &str, i64)]) -> Numbers {
        v.iter().map(|(s, f, n)| ((s.to_string(), f.to_string()), *n)).collect()
    }

    #[test]
    fn numbers_are_kept_per_series_and_year_and_only_go_up() {
        let d = tmp("keep");
        let p = read(&d).unwrap();
        assert!(!p.whole && p.numbers.is_empty());
        let mut l = LastBill::open(&d, p, &numbers(&[("C1", "25-26", 9)]), true).unwrap();
        for (s, fy, n) in [("C1", "26-27", 1), ("C1", "26-27", 2), ("C1R", "26-27", 1), ("C1", "26-27", 1)] {
            l.add(s, fy, n).unwrap();
        }
        let p = read(&d).unwrap();
        assert!(p.whole && !p.tidy);
        assert_eq!(p.numbers, numbers(&[("C1", "25-26", 9), ("C1", "26-27", 2), ("C1R", "26-27", 1)]));
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_cut_or_damaged_file_never_gives_a_wrong_number() {
        let d = tmp("cut");
        let f = d.join(LAST_BILL_FILE);
        let mut l = LastBill::open(&d, read(&d).unwrap(), &Numbers::new(), true).unwrap();
        for n in 1..=120 {
            l.add("C1", "26-27", n).unwrap();
        }
        drop(l);
        let good = std::fs::read(&f).unwrap();
        for cut in 0..good.len() {
            std::fs::write(&f, &good[..cut]).unwrap();
            let p = read(&d).unwrap();
            let last = p.numbers.values().max().copied().unwrap_or(0);
            // a line counts once its check value is there; its line end may be missing
            let whole = good[..cut].iter().filter(|b| **b == b'\n').count() as i64 - 1;
            assert!((whole.max(0)..=whole.max(0) + 1).contains(&last), "cut at {cut}: {last}, {whole} whole lines");
            assert_eq!(p.whole, cut >= HEADER.len(), "cut at {cut}");
        }
        for at in (0..good.len()).step_by(3) {
            let mut b = good.clone();
            b[at] ^= 1;
            std::fs::write(&f, &b).unwrap();
            assert!(read(&d).unwrap().numbers.values().max().copied().unwrap_or(0) <= 120, "byte {at}");
        }
        // opened again after a cut: written afresh, and it goes on
        std::fs::write(&f, &good[..good.len() - 4]).unwrap();
        let mut l = LastBill::open(&d, read(&d).unwrap(), &numbers(&[("C1", "26-27", 120)]), true).unwrap();
        l.add("C1", "26-27", 121).unwrap();
        let p = read(&d).unwrap();
        assert!(p.whole && !p.tidy);
        assert_eq!(p.numbers, numbers(&[("C1", "26-27", 121)]));
        assert!(std::fs::metadata(&f).unwrap().len() < 100);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn after_a_failed_write_the_next_one_makes_up_for_it() {
        let d = tmp("owed");
        let mut l = LastBill::open(&d, read(&d).unwrap(), &Numbers::new(), true).unwrap();
        l.add("C1", "26-27", 1).unwrap();
        // a file that cannot be written, in place of a full disk
        let good = std::mem::replace(&mut l.file, File::open(d.join(LAST_BILL_FILE)).unwrap());
        assert!(l.add("C1R", "26-27", 1).is_err());
        assert!(l.add("C1", "26-27", 2).is_err());
        l.file = good;
        l.file.write_all(b"C1\t26-2").unwrap();
        l.add("C1", "26-27", 3).unwrap();
        assert_eq!(read(&d).unwrap().numbers, numbers(&[("C1", "26-27", 3), ("C1R", "26-27", 1)]));
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn behind_is_told_per_series() {
        let printed = numbers(&[("C1", "26-27", 4), ("C1R", "26-27", 2)]);
        assert_eq!(ahead_of(&printed, &printed), None);
        assert_eq!(ahead_of(&printed, &numbers(&[("C1", "26-27", 9), ("C1R", "26-27", 2), ("C2", "26-27", 1)])), None);
        assert_eq!(ahead_of(&printed, &numbers(&[("C1", "26-27", 1), ("C1R", "26-27", 2)])), Some(("C1/26-27/4".into(), "C1/26-27/1".into())));
        assert_eq!(ahead_of(&printed, &numbers(&[("C1", "26-27", 4)])), Some(("C1/26-27/R2".into(), "none".into())));
    }
}
