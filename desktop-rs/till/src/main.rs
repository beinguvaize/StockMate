//! bookledger till.
//!
//!   bookledger-till                 the till window (GPU renderer, software if no OpenGL 2)
//!   bookledger-till --software      force the software renderer
//!   bookledger-till --data-dir DIR  keep the database in DIR instead of the per-user folder
//!   bookledger-till --selftest      drive the UI headlessly through sales, a void, a return
//!                                   and a restart on a real encrypted file; exit 1 on failure
//!   bookledger-till --shots DIR     save a PNG of each screen (1366x768, plus 1920x1080 billing)
//!   bookledger-till --chaos N [DIR] crash test: kill a saving child N times, check the file
//!   bookledger-till --sync-chaos N [DIR]  sync crash test against the local mock server
//!   bookledger-till --status        linked shop, till series, waiting counts, last sync (no secrets)
//!   bookledger-till --since-start   seconds since this PC was started, and its clock (opens no data)
//!   bookledger-till --receipt-preview DIR  sample receipts as PNG + printer bytes, 80 and 58 mm
//!   bookledger-till --spool-check NAME FILE  send a sample receipt RAW to Windows printer NAME
//!   bookledger-till --motion-frames DIR  (debug builds only) a few frames of each animation as PNGs
//!
//! Animations: printer dialog (Ctrl Shift P) -> Animations: Auto (default) / On / Off,
//! kept on this PC. Auto follows Windows' "Show animations" and turns itself off if the
//! first dialogs draw slower than 25 frames a second (see motion.rs).
//!
//! Server: BOOKLEDGER_SUPABASE_URL and BOOKLEDGER_SUPABASE_ANON_KEY, from the environment
//! or from `till-config.txt` (NAME=value lines) in the data folder. Neither set: the till
//! works on its own with the sample shop. There is no built-in server address, and the
//! production project is refused by this build.
//!
//! One till per data folder: a second copy started on a folder that is already open
//! shows "The till is already open on this computer" and exits with code 2 when its
//! window is closed, without opening the database (see `instance.rs`).
//!
//! What goes wrong is written to `till.log` in the data folder (see `logfile.rs`). The exe for shops has
//! no console window (`--cfg no_console`, see Cargo.toml): the switches that answer in words, such as
//! `--status`, then answer in the console they were started from.
//!
//! The database is `till.db` in the per-user app data folder (see `secure.rs`), encrypted;
//! its key is in the OS credential store.
//!
//! Demo keys (debug builds, or `--demo-keys`): F11 cycles the sending banners,
//! Shift+F11 toggles printer/drawer faults. Ctrl+Shift+A shows About.
//! Sample PINs: Anil 1111, Shabna 2222, Owner (supervisor) 9999.

// The exe for shops, see Cargo.toml.
#![cfg_attr(no_console, windows_subsystem = "windows")]

use slint::ComponentHandle;
use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;
use till::app::{Key, Mods, Till};
use till::autobackup::Plan;
use till::backups::Backups;
use till::clock::{Clock, SystemClock};
use till::instance::InstanceLock;
use till::logfile;
use till::money::{GST, INR};
use till::opening::{self, Opening, QUICK};
use till::secure::{default_dir, open_till_store, KeySource, OpenFail};
use till::store::{MemoryStore, SqlStore};
use till::TillWindow;

/// Alt+1..4 by PHYSICAL key, before Slint sees the key (from the proof spike, a4_till):
/// Option+1 on a Mac types "¡", and other layouts type other symbols, so the text cannot
/// be trusted. Top-row digits and the keypad both count. Ctrl+Alt is skipped: on Windows
/// that is AltGr, which some Indian layouts use to type characters.
fn route_key(physical: slint::winit_030::winit::keyboard::PhysicalKey, alt: bool, ctrl: bool, logo: bool) -> Option<u8> {
    use slint::winit_030::winit::keyboard::{KeyCode, PhysicalKey};
    if !alt || ctrl || logo {
        return None;
    }
    match physical {
        PhysicalKey::Code(KeyCode::Digit1 | KeyCode::Numpad1) => Some(1),
        PhysicalKey::Code(KeyCode::Digit2 | KeyCode::Numpad2) => Some(2),
        PhysicalKey::Code(KeyCode::Digit3 | KeyCode::Numpad3) => Some(3),
        PhysicalKey::Code(KeyCode::Digit4 | KeyCode::Numpad4) => Some(4),
        _ => None,
    }
}

fn install_alt_digit_filter(win: &TillWindow, ui: Rc<till::ui::Ui>) {
    use slint::winit_030::winit::event::{ElementState, WindowEvent as W};
    use slint::winit_030::{EventResult, WinitWindowAccessor};
    use std::cell::Cell;
    let mods = Cell::new((false, false, false));
    win.window().on_winit_window_event(move |_, ev| match ev {
        // Windows' "Show animations" may have changed while the till was in the back
        W::Focused(true) => {
            ui.fx.reread_os();
            ui.after();
            EventResult::Propagate
        }
        W::ModifiersChanged(m) => {
            let st = m.state();
            mods.set((st.alt_key(), st.control_key(), st.super_key()));
            EventResult::Propagate
        }
        W::KeyboardInput { event, .. } => {
            let (alt, ctrl, logo) = mods.get();
            match route_key(event.physical_key, alt, ctrl, logo) {
                Some(d) => {
                    if event.state == ElementState::Pressed && !event.repeat {
                        ui.handle(Key::Char(d.to_string()), Mods { alt: true, ..Default::default() });
                    }
                    EventResult::PreventDefault
                }
                None => EventResult::Propagate,
            }
        }
        _ => EventResult::Propagate,
    });
}

/// How long the end of the program waits for a copy that is being written.
const BACKUP_WAIT: Duration = Duration::from_secs(5);

/// India: UTC+05:30, in minutes. (A GCC build would set its own offset and Currency.)
const INDIA: i64 = 330;

/// The switches of the till in its window. Every other one does its work, answers in words and ends.
const WINDOW: [&str; 3] = ["--software", "--data-dir", "--demo-keys"];

fn main() {
    let args: Vec<String> = std::env::args().collect();
    logfile::install();
    // not for the till itself: closing that console would end it in the middle of a bill
    if args.iter().any(|a| a.starts_with("--") && !WINDOW.contains(&a.as_str())) {
        logfile::use_the_callers_console();
    }
    if args.iter().any(|a| a == "--since-start") {
        println!("{} s since this PC was started; its clock says {}", bookledger_sync::uptime::since_start().as_secs(), SystemClock { offset_minutes: 330 }.now().unix);
        return;
    }
    if args.iter().any(|a| a == "--selftest") {
        std::process::exit(till::drive::selftest());
    }
    if let Some(i) = args.iter().position(|a| a == "--shots") {
        let dir = args.get(i + 1).cloned().unwrap_or_else(|| "till-shots".into());
        std::process::exit(till::drive::shots(dir.into()));
    }
    // debug builds only: a few frames of each motion as PNGs (for review)
    #[cfg(debug_assertions)]
    if let Some(i) = args.iter().position(|a| a == "--motion-frames") {
        let dir = args.get(i + 1).cloned().unwrap_or_else(|| "till-motion".into());
        std::process::exit(till::motioncheck::frames(std::path::Path::new(&dir)));
    }
    if let Some(i) = args.iter().position(|a| a == "--receipt-preview") {
        let dir = args.get(i + 1).cloned().unwrap_or_else(|| "till-receipts".into());
        std::process::exit(till::preview::run(std::path::Path::new(&dir)));
    }
    if let Some(i) = args.iter().position(|a| a == "--spool-check") {
        let name = args.get(i + 1).cloned().unwrap_or_default();
        let out = args.get(i + 2).cloned().unwrap_or_else(|| "spool-expected.bin".into());
        std::process::exit(till::preview::spool_check(&name, std::path::Path::new(&out)));
    }
    if let Some(i) = args.iter().position(|a| a == "--chaos-child") {
        let dir = std::path::PathBuf::from(args.get(i + 1).cloned().unwrap_or_default());
        let seed = args.get(i + 2).and_then(|x| x.parse().ok()).unwrap_or(1);
        let pause = args.get(i + 3).and_then(|x| x.parse().ok()).unwrap_or(0);
        std::process::exit(till::chaos::child(&dir, seed, pause));
    }
    if let Some(i) = args.iter().position(|a| a == "--sync-chaos-child") {
        let dir = std::path::PathBuf::from(args.get(i + 1).cloned().unwrap_or_default());
        let url = args.get(i + 2).cloned().unwrap_or_default();
        let seed = args.get(i + 3).and_then(|x| x.parse().ok()).unwrap_or(1);
        let mode = args.get(i + 4).cloned().unwrap_or_else(|| "work".into());
        std::process::exit(till::synccheck::chaos_child(&dir, &url, seed, &mode));
    }
    if let Some(i) = args.iter().position(|a| a == "--sync-chaos") {
        let n = args.get(i + 1).and_then(|x| x.parse().ok()).unwrap_or(200);
        let dir = args.get(i + 2).filter(|x| !x.starts_with("--")).map(std::path::PathBuf::from);
        std::process::exit(till::synccheck::chaos_main(n, dir));
    }
    if let Some(i) = args.iter().position(|a| a == "--chaos") {
        let n = args.get(i + 1).and_then(|x| x.parse().ok()).unwrap_or(300);
        let dir = args.get(i + 2).filter(|x| !x.starts_with("--")).map(std::path::PathBuf::from);
        std::process::exit(till::chaos::main(n, dir));
    }

    let named = args.iter().position(|a| a == "--data-dir").and_then(|i| args.get(i + 1)).map(std::path::PathBuf::from);
    // hidden: --backup-to <folder> and --check-backup <file>, only with --data-dir
    if let Some(dir) = &named {
        logfile::open_beside(dir, INDIA);
    }
    if let Some(code) = till::backupcli::run(&args, &KeySource::OsStore) {
        logfile::close();
        std::process::exit(code);
    }

    let data_dir = named.unwrap_or_else(default_dir);
    if args.iter().any(|a| a == "--status") {
        std::process::exit(status(&data_dir));
    }

    // One till per data folder: take the folder's lock BEFORE the database is touched. Held here until
    // this process ends (the OS lets go of it on a crash too), so also while the box below is open:
    // the network thread may still have the data then. Another till already on this folder: said on the
    // blocking screen, and the file is never opened.
    let mut instance = till::secure::folder_problem(&data_dir).map_or_else(|| till::instance::acquire(&data_dir), Err);
    // A crash is written down by `logfile`; here it is said, once the window is gone.
    let ended = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| window(&args, data_dir, &mut instance)));
    let details = || logfile::path().map(|p| format!("\n\nThe details are in {}", p.display())).unwrap_or_default();
    let code = match ended {
        Ok(Ok(code)) => code,
        Ok(Err(why)) => {
            log::warn!("the window failed: {why}");
            logfile::say_in_a_box(&format!("The till could not show its window. Close this message, then start the till again. If that does not help, restart this PC.{}", details()));
            1
        }
        Err(_) => {
            logfile::say_in_a_box(&format!("The till stopped because of a fault in the program. Bills that were saved stay saved. Close this message, then start the till again.{}", details()));
            101
        }
    };
    logfile::note(&format!("end, code {code}"));
    logfile::close();
    if code != 0 {
        std::process::exit(code);
    }
}

/// The till in its window, until that is closed. The code the program ends with, or why there is no window.
fn window(args: &[String], dir: std::path::PathBuf, instance: &mut Result<InstanceLock, OpenFail>) -> Result<i32, String> {
    let software = args.iter().any(|a| a == "--software");
    if instance.is_ok() {
        logfile::open(&dir, INDIA);
        logfile::note(&format!("start: {}, folder {}{}", logfile::about(), dir.display(), if software { ", --software" } else { "" }));
    } else {
        logfile::open_beside(&dir, INDIA);
    }
    let already_open = matches!(instance, Err(OpenFail::AlreadyOpen(_) | OpenFail::StillClosing(_)));
    match instance {
        Err(OpenFail::AlreadyOpen(_)) => log::warn!("The till is already open on this computer ({}). Close the other window first.", dir.display()),
        Err(OpenFail::StillClosing(_)) => log::warn!("The till is still closing ({}). Wait a moment and start it again.", dir.display()),
        _ => {}
    }
    till::fonts::install();
    if software {
        slint::BackendSelector::new().renderer_name("software".into()).select().map_err(|e| format!("software renderer: {e}"))?;
    }
    let win = TillWindow::new().map_err(|e| e.to_string())?;
    let clock = Rc::new(SystemClock { offset_minutes: INDIA });
    till::secure::remove_stale_undo_folders();
    // From the data, once it is open, to a working till.
    let go_on = {
        let (dir, clock) = (dir.clone(), clock.clone());
        move |win: &TillWindow, opened: Result<SqlStore, OpenFail>| {
            let ui = begin(win, &dir, clock.clone(), opened);
            install_alt_digit_filter(win, ui.clone());
            ui
        }
    };
    let ui: Rc<RefCell<Option<Rc<till::ui::Ui>>>> = Rc::default();
    let mut looking = None;
    // Taken out of its shop, and then stopped before the data were gone: they go now.
    if instance.is_ok() {
        if let Err(e) = till::app::takeout::finish(&dir, &KeySource::OsStore, &till::sync::Secrets::Os, clock.now().unix) {
            *instance = Err(OpenFail::Io(format!("This PC was taken out of the shop. {e}")));
        }
    }
    let opening = match instance {
        Ok(_) => Opening::start(dir.clone(), KeySource::OsStore, clock.now().unix),
        Err(fail) => Err(fail.clone()),
    };
    let opening = match opening {
        Err(fail) => {
            *ui.borrow_mut() = Some(go_on(&win, Err(fail)));
            None
        }
        Ok(o) => match o.wait(QUICK) {
            Some(opened) => {
                *ui.borrow_mut() = Some(go_on(&win, opened));
                None
            }
            None => {
                let (o, ui) = (Rc::new(o), ui.clone());
                looking = Some(opening::checking(&win, o.clone(), move |win, opened| *ui.borrow_mut() = Some(go_on(win, opened))));
                Some(o)
            }
        },
    };
    win.show().map_err(|e| e.to_string())?;
    win.invoke_refocus();
    win.run().map_err(|e| e.to_string())?;
    // what follows can take a while, and there is no window any more
    if let Ok(i) = instance {
        i.closing(&dir);
    }
    drop(looking);
    let ui = ui.borrow_mut().take();
    match (&ui, opening) {
        // Closed while the data was being checked: let that end before the process does.
        (None, Some(o)) => while o.wait(Duration::from_secs(1)).is_none() {},
        // The window is closed. Let the network thread go before the process exits (the
        // UI may hold its handle in a cycle and never drop it); see SyncHandle::shutdown.
        _ => {
            if let Some(h) = ui.as_ref().and_then(|u| u.sync.as_ref()) {
                h.shutdown(till::sync::SHUTDOWN_WAIT);
            }
            // a copy that is cut off here does not count, and the next start makes a new one
            if let Some(b) = ui.as_ref().and_then(|u| u.backups.as_ref()) {
                b.stop(BACKUP_WAIT);
            }
        }
    }
    // Before another till can start. What does not go now (a part of this one still has the data
    // open) goes at the next start.
    if instance.is_ok() && bookledger_store::removal::read(&dir) == Some(bookledger_store::removal::Removal::Done) {
        if let Some(u) = &ui {
            u.till.borrow_mut().close_data();
        }
        if let Err(e) = till::app::takeout::finish(&dir, &KeySource::OsStore, &till::sync::Secrets::Os, clock.now().unix) {
            log::warn!("{e}");
        }
    }
    // 2: the other till keeps running; this copy did nothing
    Ok(if already_open { 2 } else { 0 })
}

/// The till on its data, or the screen that says why it cannot open it; and the server link.
fn begin(win: &TillWindow, dir: &std::path::Path, clock: Rc<SystemClock>, opened: Result<SqlStore, OpenFail>) -> Rc<till::ui::Ui> {
    let ok = opened.is_ok();
    match &opened {
        // said already
        Ok(_) | Err(OpenFail::AlreadyOpen(_) | OpenFail::StillClosing(_)) => {}
        Err(fail) => log::warn!("the data was not opened: {fail:?}"),
    }
    // on its own thread: a slow drive never holds up the screens
    let backups = opened.as_ref().ok().map(|store| Rc::new(Backups::start(dir, KeySource::OsStore, Plan::load(store), 330)));
    let mut till = match opened {
        Ok(store) => Till::new(Box::new(store), clock, INR, GST),
        // Never a fresh empty file over one whose key is missing: a blocking message.
        Err(fail) => Till::blocked(fail, Box::new(MemoryStore::sample()), clock, INR, GST),
    };
    let from = std::time::Instant::now();
    till.key_time = Some(Box::new(move || from.elapsed()));
    till.demo_keys = cfg!(debug_assertions) || std::env::args().any(|a| a == "--demo-keys");
    if let Some(why) = ok.then(|| till::secure::setup_problem(dir)).flatten() {
        till.note_setup_file(&why);
    }
    till.note_store_problem();
    till.ask_last_bill();
    if ok && bookledger_store::removal::read(dir).is_some() {
        till.resume_take_out();
    }
    // The server link runs on its own thread; the screens never wait for it.
    let sync = if !ok {
        None
    } else {
        match till::config::Config::load(dir) {
            Ok(None) => None,
            Ok(Some(cfg)) => {
                let spec = till::sync::Spec {
                    cfg,
                    dir: dir.to_path_buf(),
                    key: KeySource::OsStore,
                    secrets: till::sync::Secrets::Os,
                    knobs: till::sync::Knobs::till(),
                    offset_minutes: 330,
                };
                match till::sync::start(spec) {
                    Ok(h) => Some(h),
                    Err(e) => {
                        no_network(&mut till, e);
                        None
                    }
                }
            }
            Err(e) => {
                no_network(&mut till, e);
                None
            }
        }
    };
    till::ui::wire_with(win, till, sync, backups)
}

/// The network part did not start: the screens show it as they do when it stops at its start.
fn no_network(till: &mut Till, why: String) {
    log::warn!("{why}");
    till.net = Some(till::app::NetView { phase: till::sync::Phase::Failed, error: why, ..Default::default() });
}

/// `--status`: what an owner or support needs to see, without secrets.
fn status(dir: &std::path::Path) -> i32 {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0);
    // never make a new till file just to report on it
    match till::secure::has_till(dir, &KeySource::OsStore) {
        Ok(true) => {}
        Ok(false) => {
            println!("data folder: {}\nno till data here yet", dir.display());
            return 1;
        }
        Err(f @ (OpenFail::EmptyFile { finished, .. } | OpenFail::MissingFile { finished, .. })) => {
            let what = if matches!(f, OpenFail::EmptyFile { .. }) { "empty" } else { "missing" };
            println!("data folder: {}\nthe data file is {what} but this till {} been used before. Do not delete anything. Call support.", dir.display(), if finished { "has" } else { "may have" });
            if !finished {
                println!("for support: there is no record that the first setup finished. If an older version was stopped during its very first start, the till was never used.");
            }
            return 1;
        }
        Err(e) => {
            println!("data folder: {}\ncannot open the till's file: {e:?}", dir.display());
            return 1;
        }
    }
    // the till may be running; if not, none can start until this is done
    let alone = till::instance::acquire(dir);
    let open = if alone.is_ok() { open_till_store } else { till::secure::open_beside_the_till };
    let s = match open(dir, &KeySource::OsStore, now) {
        Ok(s) => s,
        Err(OpenFail::NewerFile { file, known, .. }) => {
            println!("data folder: {}\nthe data was last used by a newer bookledger till (data version {file}; this till knows up to {known}). No data was changed. Install the newer till.", dir.display());
            return 1;
        }
        Err(OpenFail::Behind { printed, has, .. }) => {
            let ends = if has == till::secure::UNREADABLE { "the last number in the data cannot be read".into() } else { format!("the data ends at {has}") };
            println!("data folder: {}\ndata is missing: the last number recorded is {printed}, {ends}. Nothing was changed. Do not delete anything, also not the file last-bill. Call support.", dir.display());
            return 1;
        }
        Err(OpenFail::WalNotOurs(_)) => {
            println!("data folder: {}\ntill.db and till.db-wal do not belong together, or are damaged. Nothing was changed. Do not delete anything. Call support.", dir.display());
            return 1;
        }
        Err(e) => {
            println!("data folder: {}\ncannot open the till's file: {e:?}", dir.display());
            return 1;
        }
    };
    let cfg = match till::config::Config::load(dir) {
        Ok(Some(c)) => c.url,
        Ok(None) => "not set (the till works on its own)".into(),
        Err(e) => format!("not usable: {e}"),
    };
    let signed_in = till::sync::secret_store(dir, &till::sync::Secrets::Os).map(|x| matches!(x.load(), Ok(Some(_)))).unwrap_or(false);
    if let Some(why) = till::secure::setup_problem(dir) {
        println!("{why}");
    }
    match bookledger_store::removal::read(dir) {
        Some(bookledger_store::removal::Removal::Begun) => println!("this PC is being taken out of the shop; the server has not said yet whether it is"),
        Some(bookledger_store::removal::Removal::Done) => println!("this PC was taken out of the shop; the next start of the till removes its data"),
        None => {}
    }
    print!("{}", till::synccheck::status_report(&s, dir, &cfg, signed_in, now));
    0
}
