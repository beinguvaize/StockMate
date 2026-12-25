//! `--backup-to <folder>` and `--check-backup <file>`: the only ways to the backup engine for
//! now. Both need `--data-dir <folder>`, so neither can fall back to the shop's real folder.

use crate::backup::{self, Moment, Outcome};
use crate::clock::{Clock, SystemClock};
use crate::secure::KeySource;
use std::io::Write;
use std::path::PathBuf;

/// `--backup-to` does not wait a day before it gives up old copies on a full drive, as the daily
/// backup does. That is meant so: a person runs it, for a drive they have in front of them, and reads
/// what was removed.
///
/// What went wrong is in `till.log` too: started by another program, nobody reads the console.
///
/// None = neither switch is there. 0 = done, 1 = it failed, 2 = the switches are wrong.
pub fn run(args: &[String], key: &KeySource) -> Option<i32> {
    let has = |name: &str| args.iter().any(|a| a == name);
    if !has("--backup-to") && !has("--check-backup") {
        return None;
    }
    let value = |name: &str| {
        let i = args.iter().position(|a| a == name)?;
        args.get(i + 1).filter(|v| !v.is_empty() && !v.starts_with("--")).map(PathBuf::from)
    };
    let Some(dir) = value("--data-dir") else {
        tell("--backup-to and --check-backup need --data-dir <the till's data folder>");
        return Some(2);
    };
    let result = match (value("--backup-to"), value("--check-backup")) {
        (Some(to), None) if !has("--check-backup") => {
            // India: UTC+05:30, as in main
            let at = SystemClock { offset_minutes: 330 }.now();
            let made = backup::start(dir.clone(), key.clone(), to.clone(), at)
                .map_err(|e| e.to_string())
                .and_then(|h| h.join().map_err(|_| "the backup stopped unexpectedly".to_string()))
                .and_then(|r| r.map_err(|e| e.to_string()))
                .map(|o| match o {
                    Outcome::Made { file, moment, removed, made_room, bad_removed, not_removed, bad } => {
                        if made_room > 0 {
                            fault(&format!("The disk is too small for all copies. Oldest copies removed to make room: {made_room}"));
                        }
                        if bad_removed > 0 {
                            fault(&format!("The disk was full. Damaged copies removed to make room: {bad_removed}"));
                        }
                        for copy in bad {
                            fault(&format!("This copy is damaged and does not count: {}", copy.display()));
                        }
                        for why in not_removed {
                            fault(&format!("An old copy could not be removed: {why}"));
                        }
                        format!("Copy made and checked: {}\n{}\nOld copies removed: {removed}", file.display(), describe(&moment))
                    }
                    Outcome::Unchanged { file, moment } => format!("Nothing changed since the last copy: {}\n{}", file.display(), describe(&moment)),
                });
            if made.is_err() {
                match backup::last_good(&dir, key, &to) {
                    Ok(Some((file, m))) => fault(&format!("Last good copy: {}\n{}", file.display(), describe(&m))),
                    Ok(None) => fault("There is no good copy in that folder"),
                    Err(_) => {}
                }
            }
            made
        }
        (None, Some(file)) if !has("--backup-to") => crate::secure::database_key(&dir, key)
            .and_then(|k| backup::check(&file, &k).map_err(|e| e.to_string()))
            .map(|m| format!("The copy is good: {}\n{}{}", file.display(), describe(&m), if backup::has_digest(&file) { "" } else { "\nChecked without its digest: the list beside it does not have it" })),
        _ => {
            tell("Use --backup-to <folder> or --check-backup <file>, one at a time");
            return Some(2);
        }
    };
    match result {
        Ok(text) => {
            let _ = writeln!(std::io::stdout(), "{text}");
            Some(0)
        }
        Err(why) => {
            fault(&format!("Failed: {why}"));
            Some(1)
        }
    }
}

/// Not eprintln!, which panics when the program that started the till no longer listens.
fn tell(text: &str) {
    let _ = writeln!(std::io::stderr(), "{text}");
}

fn fault(text: &str) {
    crate::logfile::fault(text);
    tell(text);
}

fn describe(m: &Moment) -> String {
    format!("Bills: {}, last bill: {}, returns: {}", m.bills, m.last_bill.as_deref().unwrap_or("none"), m.returns)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The other program of the test below: a backup that fails, once nobody listens any more.
    #[test]
    #[ignore = "started by the test below"]
    fn a_backup_that_fails() {
        let Some(dir) = std::env::var_os("TILL_FAILING_BACKUP") else { return };
        let dir = PathBuf::from(dir);
        let _ = std::io::stdin().read_line(&mut String::new());
        assert!(std::panic::catch_unwind(|| eprintln!("nobody reads this")).is_err(), "somebody still listens");
        crate::logfile::open_beside(&dir, 330);
        let args = ["till", "--data-dir", dir.to_str().unwrap(), "--backup-to", dir.to_str().unwrap()].map(String::from);
        std::process::exit(run(&args, &KeySource::TestFile(dir.join("test.key"))).unwrap_or(9));
    }

    #[test]
    fn nobody_listens_and_the_reason_is_in_the_log() {
        use std::process::{Command, Stdio};
        let dir = std::env::temp_dir().join(format!("till-backupcli-deaf-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join(crate::logfile::FILE), "").unwrap();
        let mut p = Command::new(std::env::current_exe().unwrap())
            .args(["--ignored", "--exact", "--nocapture", "backupcli::tests::a_backup_that_fails"])
            .env("TILL_FAILING_BACKUP", &dir)
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        drop(p.stderr.take());
        drop(p.stdin.take()); // now it begins
        assert_eq!(p.wait().unwrap().code(), Some(1));
        let said = std::fs::read_to_string(dir.join(crate::logfile::FILE)).unwrap();
        assert!(said.contains("  Failed: "), "{said:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_switches_need_a_data_folder_and_work_with_one() {
        let root = std::env::temp_dir().join(format!("till-backupcli-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        let (dir, to) = (root.join("data"), root.join("copies"));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::create_dir_all(&to).unwrap();
        let key = KeySource::TestFile(dir.join("test.key"));
        let (d, t) = (dir.to_str().unwrap(), to.to_str().unwrap());
        let go = |args: &[&str]| run(&args.iter().map(|a| a.to_string()).collect::<Vec<_>>(), &key);
        assert_eq!(go(&["till", "--data-dir", d]), None);
        for bad in [
            &["till", "--backup-to", t][..],
            &["till", "--check-backup", t],
            &["till", "--backup-to", t, "--data-dir"],
            &["till", "--data-dir", "--backup-to", t],
            &["till", "--data-dir", d, "--backup-to"],
            &["till", "--data-dir", d, "--check-backup"],
            &["till", "--data-dir", d, "--backup-to", "--check-backup", t],
            &["till", "--data-dir", d, "--backup-to", t, "--check-backup", t],
        ] {
            assert_eq!(go(bad), Some(2), "{bad:?}");
        }
        // no till there: nothing is made
        assert_eq!(go(&["till", "--data-dir", d, "--backup-to", t]), Some(1));
        assert_eq!(std::fs::read_dir(&dir).unwrap().count() + std::fs::read_dir(&to).unwrap().count(), 0);

        drop(crate::secure::open_till_store(&dir, &key, 0).unwrap());
        assert_eq!(go(&["till", "--data-dir", d, "--backup-to", t]), Some(0));
        let copy = std::fs::read_dir(&to).unwrap().map(|e| e.unwrap().path()).find(|p| p.extension().is_some_and(|x| x == "db")).unwrap();
        assert_eq!(go(&["till", "--check-backup", copy.to_str().unwrap(), "--data-dir", d]), Some(0));
        std::fs::write(&copy, "x").unwrap();
        assert_eq!(go(&["till", "--check-backup", copy.to_str().unwrap(), "--data-dir", d]), Some(1));
        let _ = std::fs::remove_dir_all(&root);
    }
}
