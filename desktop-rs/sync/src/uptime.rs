//! How long ago this PC was started. Nobody can set this counter, and it goes on while the PC
//! sleeps or hibernates and while the app is closed. `std::time::Instant` does not promise that:
//! on a Mac it stands still during sleep.
//!
//! A PC that is really shut down starts at 0 again. With the "fast start-up" of Windows a PC that
//! is shut down only hibernates its kernel, so the counter should go on. That has to be measured on
//! a real PC (`bookledger-till --since-start` before and after); `pass` counts no time too much in
//! either case.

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

#[cfg(test)]
mod tests {
    use super::*;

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
