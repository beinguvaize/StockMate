//! `till.log` in the data folder: what the till says about its own faults, so that a shop can send it.
//! Without it every reason goes to the console window and is gone when that closes.
//!
//! What the program says goes through `log::warn!`, in every crate of the till; only those lines are
//! kept, not the ones of the libraries below it (they may name addresses and headers). Nobody may put
//! a PIN, a password, a sign-in key, a customer or an amount into such a line; `--selftest` reads the
//! file at its end and looks for them.
//!
//! The file never holds anything up: when it cannot be written, the till goes on without it.

use crate::clock::Stamp;
use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, MutexGuard, TryLockError};
use std::time::Duration;

pub const FILE: &str = "till.log";
/// The file before this one. There is never a third.
pub const OLD: &str = "till.old.log";
const MOST: u64 = 1024 * 1024;
/// Longer lines are cut.
const LINE: usize = 2000;

struct Sink {
    dir: PathBuf,
    file: Option<File>,
    size: u64,
    most: u64,
    /// The file is another till's (see [`open_beside`]).
    beside: bool,
    offset_minutes: i64,
    /// The user's own folder, as it is and as `{:?}` writes it: its name is often a person's.
    home: Vec<String>,
    last: String,
    again: u32,
}

impl Sink {
    fn new(dir: &Path, offset_minutes: i64, most: u64, home: Option<String>) -> Sink {
        let mut home: Vec<String> = home.filter(|h| h.len() > 3).into_iter().flat_map(|h| [h.replace('\\', "\\\\"), h]).collect();
        home.dedup();
        Sink { dir: dir.into(), file: None, size: 0, most, beside: false, offset_minutes, home, last: String::new(), again: 0 }
    }

    fn beside(self) -> Sink {
        Sink { beside: true, most: u64::MAX, ..self }
    }

    /// The text as one line, without the name of the user's folder.
    fn one_line(&self, text: &str) -> String {
        let mut s = text.split(['\r', '\n']).map(str::trim).filter(|p| !p.is_empty()).collect::<Vec<_>>().join(" | ");
        for h in &self.home {
            s = s.replace(h.as_str(), "~");
        }
        if let Some((cut, _)) = s.char_indices().nth(LINE) {
            s.truncate(cut);
            s.push_str("...");
        }
        s
    }

    /// The same words again and again are counted, so that one fault cannot push out all others.
    fn say(&mut self, unix: i64, text: &str) {
        let line = self.one_line(text);
        if line == self.last {
            self.again += 1;
            return;
        }
        self.count(unix);
        // what could not be written was not said yet: the next time it is written in full
        if self.put(unix, &line) {
            self.last = line;
            self.again = 0;
        }
    }

    fn count(&mut self, unix: i64) {
        if self.again > 0 && self.put(unix, &format!("the line before this one, {} more times", self.again)) {
            self.again = 0;
        }
    }

    /// Was it written?
    fn put(&mut self, unix: i64, line: &str) -> bool {
        let t = Stamp::from_unix(unix, self.offset_minutes);
        let line = format!("{:04}-{:02}-{:02} {:02}:{:02}:{:02}  {line}\n", t.year, t.month, t.day, t.hour, t.minute, unix.rem_euclid(60));
        let written = self.write(line.as_bytes()).is_ok();
        if !written {
            // tried again with the next line
            self.file = None;
        }
        written
    }

    fn write(&mut self, line: &[u8]) -> std::io::Result<()> {
        if self.file.is_none() {
            self.open()?;
        }
        if self.size > 0 && self.size + line.len() as u64 > self.most {
            self.file = None;
            if std::fs::rename(self.dir.join(FILE), self.dir.join(OLD)).is_err() {
                // the older file is held by another program, or is none: begin again without it, so
                // that what goes wrong now is kept and the file does not grow
                File::create(self.dir.join(FILE))?;
            }
            self.open()?;
        }
        if let Some(f) = &mut self.file {
            f.write_all(line)?;
            self.size += line.len() as u64;
        }
        Ok(())
    }

    fn open(&mut self) -> std::io::Result<()> {
        let f = File::options().create(true).append(true).open(self.dir.join(FILE))?;
        self.size = f.metadata()?.len();
        self.file = Some(f);
        Ok(())
    }
}

struct Log(Mutex<Option<Sink>>);

static LOG: Log = Log(Mutex::new(None));

impl Log {
    fn sink(&self) -> MutexGuard<'_, Option<Sink>> {
        self.0.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// Is this said by the till itself, and not by a library?
fn ours(target: &str) -> bool {
    let name = target.split("::").next().unwrap_or_default();
    name == "till" || name.starts_with("bookledger_")
}

fn now() -> i64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

impl log::Log for Log {
    fn enabled(&self, m: &log::Metadata) -> bool {
        ours(m.target())
    }

    fn log(&self, r: &log::Record) {
        if !self.enabled(r.metadata()) {
            return;
        }
        let text = r.args().to_string();
        // not eprintln!, which panics when there is nowhere to write to
        let _ = writeln!(std::io::stderr(), "bookledger till: {text}");
        if let Some(s) = self.sink().as_mut() {
            s.say(now(), &text);
        }
    }

    fn flush(&self) {}
}

/// From here on the till's words go to the console, and to the file once [`open`] was called; a crash
/// too. More than once does nothing.
pub fn install() {
    if log::set_logger(&LOG).is_err() {
        return;
    }
    log::set_max_level(log::LevelFilter::Info);
    let console = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |p| {
        let place = p.location().map_or_else(|| "?".into(), |l| format!("{}:{}", l.file(), l.line()));
        crashed(&crash_line(&place, std::thread::current().name(), p.payload()));
        console(p);
    }));
}

/// Never waits long: the thread that crashed may be the one that holds the file.
fn crashed(line: &str) {
    for _ in 0..50 {
        let mut sink = match LOG.0.try_lock() {
            Ok(s) => s,
            Err(TryLockError::Poisoned(e)) => e.into_inner(),
            Err(TryLockError::WouldBlock) => {
                std::thread::sleep(Duration::from_millis(2));
                continue;
            }
        };
        if let Some(s) = sink.as_mut() {
            s.say(now(), line);
        }
        return;
    }
}

/// The words only when they stand in the program as they are: those that were put together while it ran
/// can hold a name, an amount or a PIN. The place in the code says which ones they were.
fn crash_line(place: &str, thread: Option<&str>, words: &(dyn std::any::Any + Send)) -> String {
    let said = words.downcast_ref::<&'static str>().map(|w| format!(": {w}")).unwrap_or_default();
    format!("CRASH at {place} (thread {}){said}", thread.unwrap_or("without a name"))
}

/// The till's words are kept in `dir` from now on. Only by the till that holds the folder's lock.
pub fn open(dir: &Path, offset_minutes: i64) {
    let home = std::env::var(if cfg!(windows) { "USERPROFILE" } else { "HOME" }).ok();
    *LOG.sink() = Some(Sink::new(dir, offset_minutes, MOST, home));
}

/// The same for a program without that lock: a second till, or a backup by hand. Its faults go below
/// the lines of the till that has the folder. Nothing is made in the folder, and the file is not begun
/// anew: that is for the till that has it.
pub fn open_beside(dir: &Path, offset_minutes: i64) {
    let there = dir.join(FILE).is_file();
    open(dir, offset_minutes);
    let mut sink = LOG.sink();
    *sink = sink.take().filter(|_| there).map(Sink::beside);
}

/// An exe without a console window, started from a console: what it prints is seen there. When what it
/// prints goes to a file or a pipe already, it stays so.
pub fn use_the_callers_console() {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::Console::{AttachConsole, GetStdHandle, ATTACH_PARENT_PROCESS, STD_OUTPUT_HANDLE};
        // SAFETY: neither call takes a pointer; without a console to use, the second does nothing.
        unsafe {
            if GetStdHandle(STD_OUTPUT_HANDLE).is_null() {
                AttachConsole(ATTACH_PARENT_PROCESS);
            }
        }
    }
}

/// A line that is no fault: only for the file, and only from the till that has the folder.
pub fn note(text: &str) {
    if let Some(s) = LOG.sink().as_mut().filter(|s| !s.beside) {
        s.say(now(), text);
    }
}

/// A fault that was said elsewhere already: only for the file, also when it is another till's.
pub fn fault(text: &str) {
    if let Some(s) = LOG.sink().as_mut() {
        s.say(now(), text);
    }
}

/// Nothing is written after this.
pub fn close() {
    if let Some(mut s) = LOG.sink().take() {
        s.count(now());
    }
}

/// The file, once something was written to it.
pub fn path() -> Option<PathBuf> {
    LOG.sink().as_ref().filter(|s| s.file.is_some()).map(|s| s.dir.join(FILE))
}

/// Which till, on what.
pub fn about() -> String {
    let build = option_env!("GITHUB_SHA").and_then(|s| s.get(..8)).unwrap_or("not from GitHub");
    format!("version {}, build {build}, {} ({})", env!("CARGO_PKG_VERSION"), system(), std::env::consts::ARCH)
}

#[cfg(windows)]
fn system() -> String {
    use windows_sys::Wdk::System::SystemServices::RtlGetVersion;
    use windows_sys::Win32::System::SystemInformation::OSVERSIONINFOW;
    // SAFETY: a plain struct of numbers, for which all zeros is a value.
    let mut v: OSVERSIONINFOW = unsafe { std::mem::zeroed() };
    v.dwOSVersionInfoSize = std::mem::size_of::<OSVERSIONINFOW>() as u32;
    // SAFETY: `v` lives until after the call and says its own size.
    if unsafe { RtlGetVersion(&mut v) } != 0 {
        return "Windows".into();
    }
    format!("Windows {}.{}.{}", v.dwMajorVersion, v.dwMinorVersion, v.dwBuildNumber)
}

#[cfg(not(windows))]
fn system() -> String {
    std::env::consts::OS.into()
}

/// The till has no window (any more) to say it in: a box of Windows' own, above all
/// other windows: a till started again meanwhile only says that one is open. Waits until it is closed.
pub fn say_in_a_box(text: &str) {
    let _ = writeln!(std::io::stderr(), "bookledger till: {text}");
    #[cfg(windows)]
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{MessageBoxW, MB_ICONERROR, MB_OK, MB_SETFOREGROUND, MB_TOPMOST};
        let wide = |s: &str| s.encode_utf16().filter(|c| *c != 0).chain([0]).collect::<Vec<u16>>();
        let (text, title) = (wide(text), wide("bookledger till"));
        // SAFETY: both texts end with a zero and live until after the call; no window owns the box.
        unsafe { MessageBoxW(std::ptr::null_mut(), text.as_ptr(), title.as_ptr(), MB_OK | MB_ICONERROR | MB_SETFOREGROUND | MB_TOPMOST) };
    }
}

#[cfg(test)]
#[path = "logfile_tests.rs"]
mod tests;
