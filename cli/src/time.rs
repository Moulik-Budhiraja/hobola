//! Dates as seconds since 1970, read from ISO 8601 and written the way the
//! app writes them in English: `Sat, Dec 5`, `2:12 AM`, `14:23:08`.

use std::mem::MaybeUninit;

/// Between the time and AM or PM, as macOS writes it.
const NARROW_SPACE: char = '\u{202F}';

const WEEKDAYS: [&str; 7] = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
const MONTHS: [&str; 12] = [
    "January",
    "February",
    "March",
    "April",
    "May",
    "June",
    "July",
    "August",
    "September",
    "October",
    "November",
    "December",
];

/// `2026-12-05T08:34:43.567Z`, `2026-12-05T07:29:32Z` or `2026-12-05T07:29:32+01:00`.
pub fn parse_iso(text: &str) -> Option<f64> {
    let b = text.as_bytes();
    let num = |from: usize, len: usize| -> Option<i64> {
        let part = b.get(from..from + len)?;
        let mut value = 0i64;
        for &c in part {
            if !c.is_ascii_digit() {
                return None;
            }
            value = value * 10 + (c - b'0') as i64;
        }
        Some(value)
    };
    if b.len() < 19 || b[4] != b'-' || b[7] != b'-' || (b[10] != b'T' && b[10] != b't' && b[10] != b' ') {
        return None;
    }
    if b[13] != b':' || b[16] != b':' {
        return None;
    }
    let (year, month, day) = (num(0, 4)?, num(5, 2)?, num(8, 2)?);
    let (hour, minute, second) = (num(11, 2)?, num(14, 2)?, num(17, 2)?);
    let mut index = 19;
    let mut fraction = 0.0;
    if b.get(index) == Some(&b'.') {
        index += 1;
        let mut scale = 0.1;
        let start = index;
        while let Some(c) = b.get(index).filter(|c| c.is_ascii_digit()) {
            fraction += (c - b'0') as f64 * scale;
            scale /= 10.0;
            index += 1;
        }
        if index == start {
            return None;
        }
    }
    let offset = match b.get(index) {
        None | Some(b'Z') | Some(b'z') => 0,
        Some(&sign) if sign == b'+' || sign == b'-' => {
            let hours = num(index + 1, 2)?;
            let minutes =
                if b.get(index + 3) == Some(&b':') { num(index + 4, 2)? } else { num(index + 3, 2).unwrap_or(0) };
            let total = hours * 3600 + minutes * 60;
            if sign == b'+' {
                total
            } else {
                -total
            }
        }
        _ => return None,
    };
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    let days = days_from_civil(year, month, day);
    Some((days * 86400 + hour * 3600 + minute * 60 + second - offset) as f64 + fraction)
}

/// Days since 1970-01-01 for a proleptic Gregorian date.
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let mp = (month + 9) % 12;
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146097 + doe - 719468
}

/// A moment in this Mac's time zone.
#[derive(Clone, Copy)]
pub struct Local {
    pub year: i32,
    /// 0 to 11.
    pub month: i32,
    pub day: i32,
    pub hour: i32,
    pub minute: i32,
    pub second: i32,
    /// 0 is Sunday.
    pub weekday: i32,
}

pub fn local(time: f64) -> Local {
    let seconds = time.floor() as libc::time_t;
    let mut out = MaybeUninit::<libc::tm>::zeroed();
    // SAFETY: localtime_r fills the struct it's given.
    let tm = unsafe {
        libc::localtime_r(&seconds, out.as_mut_ptr());
        out.assume_init()
    };
    Local {
        year: tm.tm_year + 1900,
        month: tm.tm_mon,
        day: tm.tm_mday,
        hour: tm.tm_hour,
        minute: tm.tm_min,
        second: tm.tm_sec,
        weekday: tm.tm_wday,
    }
}

/// Local midnight on the day `time` falls on, moved by `days`.
pub fn start_of_day(time: f64, days: i32) -> f64 {
    let day = local(time);
    let mut tm: libc::tm = unsafe { MaybeUninit::zeroed().assume_init() };
    tm.tm_year = day.year - 1900;
    tm.tm_mon = day.month;
    tm.tm_mday = day.day + days;
    tm.tm_isdst = -1;
    // SAFETY: mktime reads and normalizes a filled struct.
    unsafe { libc::mktime(&mut tm) as f64 }
}

/// Local midnight on a calendar date, or None for one that doesn't exist.
pub fn midnight(year: i32, month: i32, day: i32) -> Option<f64> {
    if !(1..=12).contains(&month) || day < 1 || day > days_in_month(year, month) {
        return None;
    }
    let mut tm: libc::tm = unsafe { MaybeUninit::zeroed().assume_init() };
    tm.tm_year = year - 1900;
    tm.tm_mon = month - 1;
    tm.tm_mday = day;
    tm.tm_isdst = -1;
    Some(unsafe { libc::mktime(&mut tm) as f64 })
}

fn days_in_month(year: i32, month: i32) -> i32 {
    match month {
        2 if (year % 4 == 0 && year % 100 != 0) || year % 400 == 0 => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

pub fn now() -> f64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64()).unwrap_or(0.0)
}

pub fn same_day(a: f64, b: f64) -> bool {
    let (a, b) = (local(a), local(b));
    a.year == b.year && a.month == b.month && a.day == b.day
}

/// `Sat, Dec 5`.
pub fn day(time: f64) -> String {
    let t = local(time);
    format!("{}, {} {}", &WEEKDAYS[t.weekday as usize][..3], &MONTHS[t.month as usize][..3], t.day)
}

/// `Saturday, December 5`.
pub fn long_day(time: f64) -> String {
    let t = local(time);
    format!("{}, {} {}", WEEKDAYS[t.weekday as usize], MONTHS[t.month as usize], t.day)
}

/// `2:12 AM`.
pub fn hour_minute(time: f64) -> String {
    let t = local(time);
    let hour = if t.hour % 12 == 0 { 12 } else { t.hour % 12 };
    format!("{}:{:02}{}{}", hour, t.minute, NARROW_SPACE, if t.hour < 12 { "AM" } else { "PM" })
}

/// `14:23:08`.
pub fn clock(time: f64) -> String {
    let t = local(time);
    format!("{:02}:{:02}:{:02}", t.hour, t.minute, t.second)
}

/// `Sat, Dec 5, 2:12 AM–2:17 AM`, or `Sun, Nov 8, 3:31 PM – Mon, Nov 9 at 7:01 PM`.
pub fn span(start: f64, end: f64) -> String {
    let from = format!("{}, {}", day(start), hour_minute(start));
    if same_day(start, end) {
        format!("{}–{}", from, hour_minute(end))
    } else {
        format!("{} – {} at {}", from, day(end), hour_minute(end))
    }
}

/// `25 min`, or `2 h 5 min` from 90 minutes on.
pub fn duration(seconds: f64) -> String {
    let minutes = (seconds / 60.0) as i64;
    if minutes < 90 {
        format!("{} min", minutes)
    } else {
        format!("{} h {} min", minutes / 60, minutes % 60)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_iso() {
        assert_eq!(parse_iso("1970-01-01T00:00:00Z"), Some(0.0));
        assert_eq!(parse_iso("2026-12-05T07:29:32Z"), Some(1796455772.0));
        assert_eq!(parse_iso("2026-12-05T08:34:43.567Z"), Some(1796459683.567));
        assert_eq!(parse_iso("2026-12-05T09:29:32+02:00"), Some(1796455772.0));
        assert_eq!(parse_iso("not a date"), None);
    }

    #[test]
    fn durations() {
        assert_eq!(duration(25.0 * 60.0 + 59.0), "25 min");
        assert_eq!(duration(125.0 * 60.0), "2 h 5 min");
    }
}
