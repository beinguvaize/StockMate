//! Wall-clock time for the till, in the shop's time zone. No date crate: a fixed UTC
//! offset (India has no daylight saving; GCC neither) and the civil-from-days algorithm.

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Stamp {
    pub year: i32,
    pub month: u32,
    pub day: u32,
    pub hour: u32,
    pub minute: u32,
    /// 0 = Sunday .. 6 = Saturday
    pub weekday: u32,
}

impl Stamp {
    /// "09:02" (digits only; month and weekday names are translated in the UI).
    pub fn hhmm(&self) -> String {
        format!("{:02}:{:02}", self.hour, self.minute)
    }

    pub fn from_unix(secs: i64, offset_minutes: i64) -> Stamp {
        let t = secs + offset_minutes * 60;
        let days = t.div_euclid(86_400);
        let rem = t.rem_euclid(86_400);
        // Howard Hinnant's civil_from_days
        let z = days + 719_468;
        let era = z.div_euclid(146_097);
        let doe = z - era * 146_097;
        let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
        let mp = (5 * doy + 2) / 153;
        let day = (doy - (153 * mp + 2) / 5 + 1) as u32;
        let month = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
        let year = (yoe + era * 400 + if month <= 2 { 1 } else { 0 }) as i32;
        Stamp {
            year,
            month,
            day,
            hour: (rem / 3600) as u32,
            minute: ((rem % 3600) / 60) as u32,
            weekday: (days + 4).rem_euclid(7) as u32,
        }
    }
}

pub trait Clock {
    fn now(&self) -> Stamp;
}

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
}

/// A clock that only moves when told to: self-test and screenshots use it so every run
/// shows the same times.
pub struct FixedClock(pub std::cell::Cell<Stamp>);

impl FixedClock {
    pub fn at(s: Stamp) -> Self {
        FixedClock(std::cell::Cell::new(s))
    }
    pub fn advance_minutes(&self, m: u32) {
        let mut s = self.0.get();
        let total = s.hour * 60 + s.minute + m;
        s.hour = (total / 60) % 24;
        s.minute = total % 60;
        self.0.set(s);
    }
}

impl Clock for FixedClock {
    fn now(&self) -> Stamp {
        self.0.get()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unix_to_ist() {
        // 2026-12-12 03:32 UTC = 09:02 IST, a Saturday
        let s = Stamp::from_unix(1_797_046_320, 330);
        assert_eq!((s.year, s.month, s.day, s.hour, s.minute, s.weekday), (2026, 12, 12, 9, 2, 6));
        assert_eq!(s.hhmm(), "09:02");
        let e = Stamp::from_unix(0, 0);
        assert_eq!((e.year, e.month, e.day, e.weekday), (1970, 1, 1, 4));
        let leap = Stamp::from_unix(951_782_400, 0); // 2000-02-29
        assert_eq!((leap.year, leap.month, leap.day), (2000, 2, 29));
    }
}
