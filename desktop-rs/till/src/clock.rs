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
    /// Seconds since 1970-01-01 UTC (the instant; the fields above are local time).
    pub unix: i64,
}

/// Days since 1970-01-01 for a civil date (Howard Hinnant's days_from_civil).
fn days_from_civil(y: i32, m: u32, d: u32) -> i64 {
    let y = if m <= 2 { y as i64 - 1 } else { y as i64 };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let mp = (m as i64 + 9) % 12;
    let doy = (153 * mp + 2) / 5 + d as i64 - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

impl Stamp {
    /// "09:02" (digits only; month and weekday names are translated in the UI).
    pub fn hhmm(&self) -> String {
        format!("{:02}:{:02}", self.hour, self.minute)
    }

    /// "2026-12-12 09:02", for storing next to the instant and for logs.
    pub fn local_text(&self) -> String {
        format!("{:04}-{:02}-{:02} {:02}:{:02}", self.year, self.month, self.day, self.hour, self.minute)
    }

    /// Local wall time at a fixed offset (minutes east of UTC) -> Stamp.
    pub fn civil(year: i32, month: u32, day: u32, hour: u32, minute: u32, offset_minutes: i64) -> Stamp {
        let local = days_from_civil(year, month, day) * 86_400 + hour as i64 * 3600 + minute as i64 * 60;
        Stamp::from_unix(local - offset_minutes * 60, offset_minutes)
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
            unix: secs,
        }
    }

    /// Indian financial year, April to March, from this (local) date: Dec 2026 -> "26-27",
    /// 31 Mar 2027 -> "26-27", 1 Apr 2027 -> "27-28".
    pub fn fy(&self) -> String {
        let start = if self.month >= 4 { self.year } else { self.year - 1 };
        format!("{:02}-{:02}", start.rem_euclid(100), (start + 1).rem_euclid(100))
    }
}

pub trait Clock {
    fn now(&self) -> Stamp;
    /// Minutes east of UTC used for local dates.
    fn offset_minutes(&self) -> i64;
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
    fn offset_minutes(&self) -> i64 {
        self.offset_minutes
    }
}

/// A clock that only moves when told to: self-test and screenshots use it so every run
/// shows the same times. India offset.
pub struct FixedClock {
    unix: std::cell::Cell<i64>,
    offset: i64,
}

impl FixedClock {
    pub fn at(s: Stamp) -> Self {
        FixedClock { unix: std::cell::Cell::new(s.unix), offset: 330 }
    }
    pub fn set(&self, s: Stamp) {
        self.unix.set(s.unix);
    }
    pub fn advance_minutes(&self, m: i64) {
        self.unix.set(self.unix.get() + m * 60);
    }
}

impl Clock for FixedClock {
    fn now(&self) -> Stamp {
        Stamp::from_unix(self.unix.get(), self.offset)
    }
    fn offset_minutes(&self) -> i64 {
        self.offset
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

    #[test]
    fn civil_round_trips() {
        let s = Stamp::civil(2026, 12, 12, 9, 2, 330);
        assert_eq!(s.unix, 1_797_046_320);
        assert_eq!(s, Stamp::from_unix(s.unix, 330));
        for (y, m, d) in [(2027, 3, 31), (2027, 4, 1), (2028, 2, 29), (2000, 1, 1)] {
            let t = Stamp::civil(y, m, d, 23, 58, 330);
            assert_eq!((t.year, t.month, t.day, t.hour, t.minute), (y, m, d, 23, 58));
        }
    }

    #[test]
    fn financial_year_turns_on_1_april() {
        assert_eq!(Stamp::civil(2026, 12, 12, 9, 2, 330).fy(), "26-27");
        assert_eq!(Stamp::civil(2027, 3, 31, 23, 58, 330).fy(), "26-27");
        assert_eq!(Stamp::civil(2027, 4, 1, 0, 1, 330).fy(), "27-28");
        assert_eq!(Stamp::civil(2099, 4, 1, 0, 0, 330).fy(), "99-00");
        // the local date decides, not UTC: 1 Apr 00:01 IST is still 31 Mar in UTC
        let s = Stamp::civil(2027, 4, 1, 0, 1, 330);
        assert_eq!(Stamp::from_unix(s.unix, 0).month, 3);
    }

    #[test]
    fn fixed_clock_crosses_midnight() {
        let c = FixedClock::at(Stamp::civil(2027, 3, 31, 23, 58, 330));
        c.advance_minutes(3);
        let n = c.now();
        assert_eq!((n.month, n.day, n.hour, n.minute), (4, 1, 0, 1));
    }
}
