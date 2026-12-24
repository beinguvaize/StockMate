//! One till per data folder.
//!
//! Two tills on one data folder would both write the same bills file. So before the
//! till opens its database it takes an OS-level exclusive lock on `till.lock` in the
//! data folder (`flock` on macOS, `LockFileEx` on Windows, through std's
//! `File::try_lock`). A second copy started on the same folder finds the lock taken,
//! shows "The till is already open on this computer" and never opens the database.
//!
//! The lock belongs to the open file, not to the file's existence: it goes away when
//! the till exits, and the OS drops it when the process dies, so a crash or a power
//! cut never leaves a stale lock behind. The empty `till.lock` file itself stays; its
//! presence means nothing.

use crate::secure::OpenFail;
use std::fs::{File, OpenOptions, TryLockError};
use std::path::Path;

pub const LOCK_FILE: &str = "till.lock";
/// Locked as well from the moment the till's window is closed until the till has ended (it
/// may still check its data or end a request), so that a new start does not ask for a window
/// to be closed that is not there.
pub const CLOSING_FILE: &str = "till.closing";

/// Held for as long as this till runs. Dropping it lets another copy start.
#[derive(Debug)]
pub struct InstanceLock {
    _file: File,
    closing: Option<File>,
}

/// Never truncated or written: only its lock matters.
fn open(path: &Path) -> std::io::Result<File> {
    OpenOptions::new().read(true).write(true).create(true).truncate(false).open(path)
}

impl InstanceLock {
    /// The window is closed; the till ends soon. A failure only means that a new start
    /// meanwhile says "already open".
    pub fn closing(&mut self, dir: &Path) {
        self.closing = open(&dir.join(CLOSING_FILE)).ok().filter(|f| f.try_lock().is_ok());
    }
}

/// Takes the data folder's lock, or says why not. `OpenFail::AlreadyOpen` = another
/// till (on this computer) has this folder open now.
pub fn acquire(dir: &Path) -> Result<InstanceLock, OpenFail> {
    std::fs::create_dir_all(dir).map_err(|e| OpenFail::Io(format!("{}: {e}", dir.display())))?;
    let path = dir.join(LOCK_FILE);
    let file = open(&path).map_err(|e| OpenFail::Io(format!("{}: {e}", path.display())))?;
    match file.try_lock() {
        Ok(()) => Ok(InstanceLock { _file: file, closing: None }),
        Err(TryLockError::WouldBlock) => {
            let closing = dir.join(CLOSING_FILE);
            let taken = closing.exists() && open(&closing).is_ok_and(|f| matches!(f.try_lock(), Err(TryLockError::WouldBlock)));
            Err(if taken { OpenFail::StillClosing(dir.into()) } else { OpenFail::AlreadyOpen(dir.into()) })
        }
        Err(TryLockError::Error(e)) => Err(OpenFail::Io(format!("{}: {e}", path.display()))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("till-instance-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn a_second_till_on_the_same_folder_is_refused_until_the_first_closes() {
        let d = tmp("second");
        let first = acquire(&d).expect("first till takes the folder");
        assert!(d.join(LOCK_FILE).exists());
        // a second open of the lock file is a second lock holder, as another process would be
        assert_eq!(acquire(&d).err(), Some(OpenFail::AlreadyOpen(d.clone())));
        assert_eq!(
            acquire(&d).err(),
            Some(OpenFail::AlreadyOpen(d.clone())),
            "still refused"
        );
        drop(first);
        let again = acquire(&d).expect("free again once the first till closed");
        drop(again);
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_till_whose_window_is_closed_is_told_from_an_open_one() {
        let d = tmp("closing");
        let mut first = acquire(&d).unwrap();
        assert_eq!(acquire(&d).err(), Some(OpenFail::AlreadyOpen(d.clone())));
        first.closing(&d);
        for _ in 0..2 {
            assert_eq!(acquire(&d).err(), Some(OpenFail::StillClosing(d.clone())));
        }
        drop(first);
        // the file stays and means nothing
        assert!(d.join(CLOSING_FILE).exists());
        let _again = acquire(&d).unwrap();
        assert_eq!(acquire(&d).err(), Some(OpenFail::AlreadyOpen(d.clone())));
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_left_over_lock_file_does_not_block_a_start() {
        // after a crash the file is still there, but no one holds its lock
        let d = tmp("leftover");
        std::fs::create_dir_all(&d).unwrap();
        std::fs::write(d.join(LOCK_FILE), b"").unwrap();
        assert!(acquire(&d).is_ok());
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn different_folders_do_not_block_each_other() {
        let a = tmp("a");
        let b = tmp("b");
        let la = acquire(&a).unwrap();
        let lb = acquire(&b).unwrap();
        drop((la, lb));
        let _ = std::fs::remove_dir_all(&a);
        let _ = std::fs::remove_dir_all(&b);
    }
}
