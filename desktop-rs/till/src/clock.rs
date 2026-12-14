//! Wall-clock time for the till. The pure part (`Stamp`, the `Clock` trait, `FixedClock`)
//! lives in `bookledger-core` (`core/src/clock.rs`) so it also builds for the browser;
//! only the clock that reads the system time stays here.

pub use bookledger_core::clock::*;

/// The real clock at a fixed UTC offset (India: +330 minutes).
pub struct SystemClock {
    pub offset_minutes: i64,
}

impl Clock for SystemClock {
    fn now(&self) -> Stamp {
        let secs = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_secs() as i64)
            .unwrap_or(0);
        Stamp::from_unix(secs, self.offset_minutes)
    }
    fn offset_minutes(&self) -> i64 {
        self.offset_minutes
    }
}
