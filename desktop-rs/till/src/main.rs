//! bookledger till.
//!
//!   bookledger-till                 the till window (GPU renderer, software if no OpenGL 2)
//!   bookledger-till --software      force the software renderer
//!   bookledger-till --data-dir DIR  keep the database in DIR instead of the per-user folder
//!   bookledger-till --selftest      drive the UI headlessly through sales, a void, a return
//!                                   and a restart on a real encrypted file; exit 1 on failure
//!   bookledger-till --shots DIR     save a PNG of each screen (1366x768, plus 1920x1080 billing)
//!   bookledger-till --chaos N [DIR] crash test: kill a saving child N times, check the file
//!
//! The database is `till.db` in the per-user app data folder (see `secure.rs`), encrypted;
//! its key is in the OS credential store.
//!
//! Demo keys (debug builds, or `--demo-keys`): F11 cycles the sending banners,
//! Shift+F11 toggles printer/drawer faults. Ctrl+Shift+A shows About.
//! Sample PINs: Anil 1111, Shabna 2222, Owner (supervisor) 9999.

use slint::ComponentHandle;
use std::rc::Rc;
use till::app::{Key, Mods, Till};
use till::clock::{Clock, SystemClock};
use till::money::{GST, INR};
use till::secure::{default_dir, open_till_store, KeySource};
use till::store::MemoryStore;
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

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--selftest") {
        std::process::exit(till::drive::selftest());
    }
    if let Some(i) = args.iter().position(|a| a == "--shots") {
        let dir = args.get(i + 1).cloned().unwrap_or_else(|| "till-shots".into());
        std::process::exit(till::drive::shots(dir.into()));
    }
    if let Some(i) = args.iter().position(|a| a == "--chaos-child") {
        let dir = std::path::PathBuf::from(args.get(i + 1).cloned().unwrap_or_default());
        let seed = args.get(i + 2).and_then(|x| x.parse().ok()).unwrap_or(1);
        let pause = args.get(i + 3).and_then(|x| x.parse().ok()).unwrap_or(0);
        std::process::exit(till::chaos::child(&dir, seed, pause));
    }
    if let Some(i) = args.iter().position(|a| a == "--chaos") {
        let n = args.get(i + 1).and_then(|x| x.parse().ok()).unwrap_or(300);
        let dir = args.get(i + 2).filter(|x| !x.starts_with("--")).map(std::path::PathBuf::from);
        std::process::exit(till::chaos::main(n, dir));
    }

    till::fonts::install();
    if args.iter().any(|a| a == "--software") {
        slint::BackendSelector::new().renderer_name("software".into()).select().expect("software renderer");
    }
    let win = TillWindow::new().expect("create window");
    // India: UTC+05:30. (A GCC build would set its own offset and Currency.)
    let clock = Rc::new(SystemClock { offset_minutes: 330 });
    let dir = match args.iter().position(|a| a == "--data-dir") {
        Some(i) => args.get(i + 1).map(std::path::PathBuf::from).unwrap_or_else(default_dir),
        None => default_dir(),
    };
    let mut till = match open_till_store(&dir, &KeySource::OsStore, clock.now().unix) {
        Ok(store) => Till::new(Box::new(store), clock, INR, GST),
        // Never a fresh empty file over one whose key is missing: a blocking message.
        Err(fail) => Till::blocked(fail, Box::new(MemoryStore::sample()), clock, INR, GST),
    };
    till.demo_keys = cfg!(debug_assertions) || args.iter().any(|a| a == "--demo-keys");
    let ui = till::ui::wire(&win, till);
    install_alt_digit_filter(&win, ui.clone());
    win.show().expect("show window");
    win.invoke_refocus();
    win.run().expect("event loop");
}
