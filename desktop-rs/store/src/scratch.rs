//! Folders for tests, that do not stay behind. Not for the till itself.
//!
//! All folders of one process are in one, `till-test-<process>`. It goes when the process ends, also
//! when a test failed; one that was killed is cleaned up after by the next. `TILL_KEEP=1`: it
//! stays, to look at.

use std::path::{Path, PathBuf};
use std::sync::OnceLock;

const NAME: &str = "till-test-";

/// A new, empty place of this name. The folder itself is not made.
pub fn folder(name: &str) -> PathBuf {
    let d = own().join(name);
    let _ = std::fs::remove_dir_all(&d);
    d
}

fn own() -> &'static Path {
    static OWN: OnceLock<PathBuf> = OnceLock::new();
    OWN.get_or_init(|| {
        sweep(&std::env::temp_dir(), &is_running);
        extern "C" fn at_end() {
            if std::env::var_os("TILL_KEEP").is_none() {
                let _ = std::fs::remove_dir_all(own());
            }
        }
        extern "C" {
            fn atexit(f: extern "C" fn()) -> i32;
        }
        // SAFETY: a C function without conditions; `at_end` takes nothing and does not unwind.
        unsafe { atexit(at_end) };
        let d = std::env::temp_dir().join(format!("{NAME}{}", std::process::id()));
        // left by an earlier process of the same number
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).expect("a folder for the tests");
        d
    })
}

/// Removes the folders of processes that were killed.
fn sweep(temp: &Path, runs: &dyn Fn(u32) -> bool) {
    for f in std::fs::read_dir(temp).into_iter().flatten().flatten() {
        let name = f.file_name();
        let pid = name.to_str().and_then(|n| n.strip_prefix(NAME)).and_then(|n| n.parse().ok());
        if pid.is_some_and(|pid| pid != std::process::id() && !runs(pid)) && f.file_type().is_ok_and(|t| t.is_dir()) {
            let _ = std::fs::remove_dir_all(f.path());
        }
    }
}

#[cfg(unix)]
fn is_running(pid: u32) -> bool {
    extern "C" {
        fn kill(pid: i32, signal: i32) -> i32;
    }
    // SAFETY: signal 0 sends nothing, it only asks. 0 and below would mean groups of processes.
    let Some(pid) = i32::try_from(pid).ok().filter(|p| *p > 0) else { return true };
    unsafe { kill(pid, 0) == 0 || std::io::Error::last_os_error().raw_os_error() != Some(3) }
}

#[cfg(windows)]
fn is_running(pid: u32) -> bool {
    #[link(name = "kernel32")]
    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> *mut std::ffi::c_void;
        fn GetExitCodeProcess(process: *mut std::ffi::c_void, code: *mut u32) -> i32;
        fn CloseHandle(handle: *mut std::ffi::c_void) -> i32;
    }
    const QUERY_LIMITED_INFORMATION: u32 = 0x1000;
    const STILL_ACTIVE: u32 = 259;
    const INVALID_PARAMETER: i32 = 87;
    // SAFETY: the handle is checked, used only here and closed once; `code` lives across the call.
    unsafe {
        let process = OpenProcess(QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            // "invalid parameter" is how Windows says that there is no such process
            return std::io::Error::last_os_error().raw_os_error() != Some(INVALID_PARAMETER);
        }
        let mut code = 0;
        let known = GetExitCodeProcess(process, &mut code) != 0;
        CloseHandle(process);
        !known || code == STILL_ACTIVE
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_folders_of_ended_processes_go() {
        let t = folder("sweep");
        for n in ["till-test-1", "till-test-2", "till-test-x", "till-other-2"] {
            std::fs::create_dir_all(t.join(n).join("in")).unwrap();
        }
        sweep(&t, &|pid| pid == 1);
        let mut left: Vec<_> = std::fs::read_dir(&t).unwrap().map(|f| f.unwrap().file_name().into_string().unwrap()).collect();
        left.sort();
        assert_eq!(left, ["till-other-2", "till-test-1", "till-test-x"]);
        // A test that starts the program again must not lose its own folder to it.
        assert!(is_running(std::process::id()));
        let mut child = std::process::Command::new(std::env::current_exe().unwrap()).arg("--list").stdout(std::process::Stdio::null()).spawn().unwrap();
        child.wait().unwrap();
        let ended = child.id();
        drop(child);
        assert!(!is_running(ended));
        std::fs::remove_dir_all(&t).unwrap();
    }

    /// A test that fails, in a process of its own: its folder is gone after it.
    #[test]
    fn a_failed_test_leaves_nothing() {
        const JOB: &str = "TILL_SCRATCH_TEST";
        if std::env::var_os(JOB).is_some() {
            let d = folder("fails");
            std::fs::create_dir_all(&d).unwrap();
            std::fs::write(d.join("till.db"), "x").unwrap();
            panic!("[{}]", d.display());
        }
        let out = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["scratch::tests::a_failed_test_leaves_nothing", "--exact", "--nocapture"])
            .env(JOB, "1")
            .env_remove("TILL_KEEP")
            .output()
            .unwrap();
        let text = String::from_utf8_lossy(&out.stderr);
        let d = text.split_once('[').and_then(|t| t.1.split_once(']')).expect("the folder's name").0;
        assert!(!out.status.success() && d.contains(NAME), "{text}");
        assert!(!Path::new(d).exists() && !Path::new(d).parent().unwrap().exists(), "{d} is still there");
    }
}
