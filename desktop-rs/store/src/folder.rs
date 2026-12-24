//! Folders held by an open handle, not by name: which folder is it really, and removing our
//! own files from one so that a folder swapped in under the same name is never touched.

use std::io::{Error, ErrorKind, Result};
use std::path::Path;
use std::time::SystemTime;

/// What the system calls this file or folder, whatever path led to it: a link, a mapped
/// drive, `\\localhost\C$`, or macOS's `/System/Volumes/Data`, which `canonicalize` keeps.
#[cfg(unix)]
pub(crate) fn identity(p: &Path) -> Result<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    let m = std::fs::metadata(p)?;
    Ok((m.dev(), m.ino()))
}

#[cfg(windows)]
pub(crate) fn identity(p: &Path) -> Result<(u64, u64)> {
    use std::os::windows::{fs::OpenOptionsExt, io::AsRawHandle};
    use windows_sys::Win32::Storage::FileSystem::{GetFileInformationByHandle, BY_HANDLE_FILE_INFORMATION, FILE_FLAG_BACKUP_SEMANTICS};
    let f = std::fs::File::options().access_mode(0).custom_flags(FILE_FLAG_BACKUP_SEMANTICS).open(p)?;
    // SAFETY: an open handle and a zeroed plain struct that the call fills.
    let i = unsafe {
        let mut i: BY_HANDLE_FILE_INFORMATION = std::mem::zeroed();
        if GetFileInformationByHandle(f.as_raw_handle() as _, &mut i) == 0 {
            return Err(Error::last_os_error());
        }
        i
    };
    Ok((i.dwVolumeSerialNumber.into(), u64::from(i.nFileIndexHigh) << 32 | u64::from(i.nFileIndexLow)))
}

/// Is `p` the folder `own`, or somewhere inside it? `p` must be canonical.
pub fn is_inside(p: &Path, own: &Path) -> Result<bool> {
    let own = identity(own)?;
    // a parent that may not be looked at cannot be ours
    Ok(p.ancestors().any(|a| identity(a).is_ok_and(|i| i == own)))
}

/// Removes the folder `name` in `parent` if it is a real folder (no link, no junction) that
/// holds `marker`, nothing but plain files with names in `known`, and if `old` agrees with the
/// time of the folder and of every file. The marker goes last. Ok(false) = it is not such a
/// folder, nothing was removed. `checked` runs between the look and the removing (tests).
#[cfg(unix)]
pub fn remove_ours(parent: &Path, name: &str, marker: &str, known: &[&str], old: &dyn Fn(SystemTime) -> bool, checked: &dyn Fn()) -> Result<bool> {
    use std::ffi::{CStr, CString};
    use std::os::fd::{AsRawFd, FromRawFd, IntoRawFd};
    let c = |s: &str| CString::new(s).map_err(|_| Error::from(ErrorKind::InvalidInput));
    let done = |r: i32| if r == 0 { Ok(()) } else { Err(Error::last_os_error()) };

    let parent = std::fs::File::open(parent)?;
    let c_name = c(name)?;
    // SAFETY: open descriptors and C strings that outlive each call; a descriptor that is
    // returned has one owner.
    let dir = unsafe {
        let fd = libc::openat(parent.as_raw_fd(), c_name.as_ptr(), libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC);
        if fd < 0 {
            return match Error::last_os_error() {
                // a link, or a file
                e if matches!(e.raw_os_error(), Some(libc::ELOOP | libc::ENOTDIR)) => Ok(false),
                e => Err(e),
            };
        }
        std::fs::File::from_raw_fd(fd)
    };
    if !old(dir.metadata()?.modified()?) {
        return Ok(false);
    }
    let mut inside = Vec::new();
    // SAFETY: as above; `readdir`'s entry is used before the next call.
    unsafe {
        let stream = libc::fdopendir(dir.try_clone()?.into_raw_fd());
        if stream.is_null() {
            return Err(Error::last_os_error());
        }
        loop {
            let e = libc::readdir(stream);
            if e.is_null() {
                break;
            }
            let n = CStr::from_ptr((*e).d_name.as_ptr());
            if n != c"." && n != c".." {
                inside.push(n.to_owned());
            }
        }
        libc::closedir(stream);
    }
    for n in &inside {
        // SAFETY: a zeroed plain struct that the call fills.
        let st = unsafe {
            let mut st: libc::stat = std::mem::zeroed();
            done(libc::fstatat(dir.as_raw_fd(), n.as_ptr(), &mut st, libc::AT_SYMLINK_NOFOLLOW))?;
            st
        };
        let time = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(st.st_mtime.max(0) as u64);
        let ours = n.to_str().is_ok_and(|n| n == marker || known.contains(&n));
        if !ours || st.st_mode & libc::S_IFMT != libc::S_IFREG || !old(time) {
            return Ok(false);
        }
    }
    let c_marker = c(marker)?;
    if !inside.contains(&c_marker) {
        return Ok(false);
    }
    checked();
    for n in inside.iter().filter(|n| **n != c_marker).chain([&c_marker]) {
        // SAFETY: relative to the open folder, so to the one that was looked at.
        done(unsafe { libc::unlinkat(dir.as_raw_fd(), n.as_ptr(), 0) })?;
    }
    // By name, but this only ever removes a folder that is empty.
    // SAFETY: as above.
    done(unsafe { libc::unlinkat(parent.as_raw_fd(), c_name.as_ptr(), libc::AT_REMOVEDIR) })?;
    Ok(true)
}

/// On Windows an open folder that is not shared for deleting can be neither renamed nor
/// removed, and nor can the folders above it: while the handle is held, the path is the folder.
#[cfg(windows)]
pub fn remove_ours(parent: &Path, name: &str, marker: &str, known: &[&str], old: &dyn Fn(SystemTime) -> bool, checked: &dyn Fn()) -> Result<bool> {
    use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
    use windows_sys::Win32::Storage::FileSystem::{FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT, FILE_FLAG_BACKUP_SEMANTICS, FILE_FLAG_OPEN_REPARSE_POINT, FILE_SHARE_READ, FILE_SHARE_WRITE};
    let path = parent.join(name);
    let dir = std::fs::File::options()
        .read(true)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        .open(&path)?;
    // of the handle, not of the path
    let m = dir.metadata()?;
    if m.file_attributes() & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) != FILE_ATTRIBUTE_DIRECTORY || !old(m.modified()?) {
        return Ok(false);
    }
    let mut inside = Vec::new();
    for e in std::fs::read_dir(&path)? {
        let e = e?;
        // DirEntry::metadata does not follow links
        let m = e.metadata()?;
        let plain = m.file_attributes() & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) == 0;
        match e.file_name().into_string() {
            Ok(n) if plain && (n == marker || known.contains(&n.as_str())) && old(m.modified()?) => inside.push(n),
            _ => return Ok(false),
        }
    }
    if !inside.iter().any(|n| n == marker) {
        return Ok(false);
    }
    checked();
    for n in inside.iter().filter(|n| *n != marker).map(String::as_str).chain([marker]) {
        std::fs::remove_file(path.join(n))?;
    }
    drop(dir);
    // this only ever removes a folder that is empty, or a junction itself
    std::fs::remove_dir(&path)?;
    Ok(true)
}

#[cfg(not(any(unix, windows)))]
compile_error!("folder.rs needs Unix or Windows");

/// `remove_ours` for a folder that this process made just now.
pub fn remove_own(folder: &Path, marker: &str, known: &[&str]) -> Result<bool> {
    let bad = || Error::from(ErrorKind::InvalidInput);
    let name = folder.file_name().and_then(|n| n.to_str()).ok_or_else(bad)?;
    remove_ours(folder.parent().ok_or_else(bad)?, name, marker, known, &|_| true, &|| {})
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("till-folder-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    fn fill(d: &Path) {
        std::fs::create_dir_all(d).unwrap();
        for f in ["marker", "till.db"] {
            std::fs::write(d.join(f), f).unwrap();
        }
    }

    /// Between the look and the removing, another folder takes the name.
    #[test]
    fn a_folder_swapped_in_after_the_look_is_not_touched() {
        let t = tmp("swap");
        let (ours, bait) = (t.join("ours"), t.join("bait"));
        fill(&ours);
        fill(&bait);
        let swapped = std::cell::Cell::new(false);
        let swap = || swapped.set(std::fs::rename(&ours, t.join("away")).and_then(|()| std::fs::rename(&bait, &ours)).is_ok());
        let r = remove_ours(&t, "ours", "marker", &["till.db"], &|_| true, &swap);
        if cfg!(windows) {
            // the open handle keeps the folder where it is
            assert!(!swapped.get() && r.unwrap());
            assert!(!ours.exists() && bait.join("till.db").exists() && bait.join("marker").exists());
        } else {
            assert!(swapped.get() && r.is_err());
            assert!(ours.join("till.db").exists() && ours.join("marker").exists(), "the swapped-in folder is whole");
            assert_eq!(std::fs::read_dir(t.join("away")).unwrap().count(), 0, "ours was emptied where it went");
        }
        let _ = std::fs::remove_dir_all(&t);
    }

    /// The same with a link to a folder that holds files of the same names.
    #[cfg(unix)]
    #[test]
    fn a_link_swapped_in_after_the_look_is_not_followed() {
        let t = tmp("swap-link");
        let (ours, bait) = (t.join("ours"), t.join("bait"));
        fill(&ours);
        fill(&bait);
        let swap = || {
            std::fs::rename(&ours, t.join("away")).unwrap();
            std::os::unix::fs::symlink(&bait, &ours).unwrap();
        };
        assert!(remove_ours(&t, "ours", "marker", &["till.db"], &|_| true, &swap).is_err());
        assert_eq!(std::fs::read_dir(&bait).unwrap().count(), 2);
        assert!(ours.symlink_metadata().is_ok());
        let _ = std::fs::remove_dir_all(&t);
    }

    /// The folder's own time counts as well as its files'.
    #[test]
    fn a_folder_changed_just_now_stays() {
        let t = tmp("time");
        fill(&t.join("ours"));
        let long_ago = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(1_000_000_000);
        for f in ["marker", "till.db"] {
            // the folder itself keeps the time of its last change: now
            std::fs::File::options().write(true).open(t.join("ours").join(f)).unwrap().set_modified(long_ago).unwrap();
        }
        assert!(!remove_ours(&t, "ours", "marker", &["till.db"], &|time| time == long_ago, &|| {}).unwrap());
        assert!(t.join("ours/till.db").exists());
        let _ = std::fs::remove_dir_all(&t);
    }

    #[test]
    fn a_folder_is_known_by_what_it_is_not_by_its_path() {
        let t = tmp("inside");
        let own = t.join("own");
        std::fs::create_dir_all(own.join("a/b")).unwrap();
        std::fs::create_dir_all(t.join("other")).unwrap();
        for (p, inside) in [("own", true), ("own/a/b", true), ("other", false), ("", false)] {
            assert_eq!(is_inside(&t.join(p), &own).unwrap(), inside, "{p}");
        }
        assert!(is_inside(&own, &t.join("not there")).is_err());
        let _ = std::fs::remove_dir_all(&t);
    }
}
