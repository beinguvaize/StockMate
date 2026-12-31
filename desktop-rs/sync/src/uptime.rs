//! How long ago this PC was started. Nobody can set this counter, and it goes on while the PC
//! sleeps or hibernates and while the app is closed. `std::time::Instant` does not promise that:
//! on a Mac it stands still during sleep.
//!
//! A PC that is really shut down starts at 0 again. With the "fast start-up" of Windows a PC that
//! is shut down only hibernates its kernel, so the counter should go on. That has to be measured on
//! a real PC (`bookledger-till --since-start` before and after); `pass` counts no time too much in
//! either case.
//!
//! The counter of one PC says nothing about another one, so [`this_pc`] goes with it.

use std::time::Duration;

#[cfg(windows)]
pub fn since_start() -> Duration {
    #[link(name = "kernel32")]
    extern "system" {
        fn GetTickCount64() -> u64;
    }
    // SAFETY: takes nothing, cannot fail.
    Duration::from_millis(unsafe { GetTickCount64() })
}

#[cfg(unix)]
pub fn since_start() -> Duration {
    use std::ffi::{c_int, c_long};
    #[repr(C)]
    struct Timespec {
        secs: c_long,
        nanos: c_long,
    }
    extern "C" {
        fn clock_gettime(clock: c_int, to: *mut Timespec) -> c_int;
    }
    // CLOCK_MONOTONIC of macOS and CLOCK_BOOTTIME of Linux count sleep
    let clock = if cfg!(target_os = "macos") { 6 } else { 7 };
    let mut t = Timespec { secs: 0, nanos: 0 };
    // SAFETY: `t` is a timespec of this system (64 bit), and lives until after the call.
    if unsafe { clock_gettime(clock, &mut t) } != 0 {
        return Duration::ZERO;
    }
    Duration::new(t.secs as u64, t.nanos as u32)
}

/// A number for this PC, always the same: from the name that the system gave itself when it was
/// installed. 0 = could not be read.
pub fn this_pc() -> i64 {
    let id = installed_as().unwrap_or_default();
    if id.is_empty() {
        return 0;
    }
    let h = ring::digest::digest(&ring::digest::SHA256, &[b"bookledger this pc ", &id[..]].concat());
    // 32 bits, and never 0
    h.as_ref()[..4].iter().fold(0, |n, b| n << 8 | i64::from(*b)) + 1
}

/// HKEY_LOCAL_MACHINE\SOFTWARE\Microsoft\Cryptography, MachineGuid
#[cfg(windows)]
fn installed_as() -> Option<Vec<u8>> {
    use std::ffi::c_void;
    #[link(name = "advapi32")]
    extern "system" {
        fn RegGetValueW(key: *mut c_void, sub: *const u16, value: *const u16, flags: u32, kind: *mut u32, data: *mut c_void, size: *mut u32) -> i32;
    }
    const HKEY_LOCAL_MACHINE: *mut c_void = 0x8000_0002_u32 as i32 as isize as *mut c_void;
    const RRF_RT_REG_SZ: u32 = 2;
    let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<u16>>();
    let (key, value) = (wide(r"SOFTWARE\Microsoft\Cryptography"), wide("MachineGuid"));
    let mut text = [0u8; 256];
    let mut size = text.len() as u32;
    // SAFETY: the names end with 0; `size` is the size of `text` in bytes, and both outlive the call.
    let r = unsafe { RegGetValueW(HKEY_LOCAL_MACHINE, key.as_ptr(), value.as_ptr(), RRF_RT_REG_SZ, std::ptr::null_mut(), text.as_mut_ptr().cast(), &mut size) };
    (r == 0).then(|| text[..size as usize].to_vec())
}

#[cfg(target_os = "macos")]
fn installed_as() -> Option<Vec<u8>> {
    use std::ffi::{c_int, c_long};
    #[repr(C)]
    struct Timespec {
        secs: c_long,
        nanos: c_long,
    }
    extern "C" {
        fn gethostuuid(id: *mut u8, wait: *const Timespec) -> c_int;
    }
    let mut id = [0u8; 16];
    // SAFETY: a uuid_t is 16 bytes; `wait` is a timespec of this system. Both outlive the call.
    let r = unsafe { gethostuuid(id.as_mut_ptr(), &Timespec { secs: 1, nanos: 0 }) };
    (r == 0).then(|| id.to_vec())
}

#[cfg(all(unix, not(target_os = "macos")))]
fn installed_as() -> Option<Vec<u8>> {
    std::fs::read("/etc/machine-id").ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn this_pc_is_known_and_stays_the_same() {
        assert!(this_pc() > 0 && this_pc() == this_pc());
    }

    #[test]
    fn it_goes_on_as_time_does() {
        let t = std::time::Instant::now();
        let a = since_start();
        std::thread::sleep(Duration::from_millis(300));
        let went = since_start() - a;
        assert!(a > Duration::ZERO);
        // Windows moves this counter every 10 to 16 ms
        let near = Duration::from_millis(50);
        assert!(went + near > Duration::from_millis(300) && went < t.elapsed() + near, "{went:?}");
    }
}
