//! A1 – Indic text on screen.
//!
//!   a1_text --sw        headless software renderer -> evidence/a1_slint_sw.png (scale 2)
//!   a1_text --gpu       on-screen FemtoVG (OpenGL) window, Window::take_snapshot -> evidence/a1_slint_gpu.png
//!   a1_text --typing    headless: synthesized key events into a TextInput, prints cursor/backspace behaviour
//!   a1_text --type-ui   on-screen text field for manual IME testing
use a_screens::*;
use slint::platform::{Key, WindowEvent};
use slint::{ComponentHandle, ModelRc, SharedString, VecModel};
use std::rc::Rc;

fn lines() -> ModelRc<SharedString> {
    let v: Vec<SharedString> = load_a1_strings().into_iter().map(|(_, t)| t.into()).collect();
    ModelRc::new(VecModel::from(v))
}

fn main() {
    let mode = std::env::args().nth(1).unwrap_or_else(|| "--sw".into());
    install_bundled_fonts();
    match mode.as_str() {
        "--sw" => sw(),
        "--gpu" => gpu(),
        "--typing" => typing(),
        "--type-ui" => type_ui(),
        m => panic!("unknown mode {m}"),
    }
}

fn sw() {
    let p = install_headless();
    let ui = A1Window::new().unwrap();
    ui.set_lines(lines());
    let win = p.windows.borrow()[0].clone();
    let scale = 2.0;
    win.dispatch_event(WindowEvent::ScaleFactorChanged { scale_factor: scale });
    let n = load_a1_strings().len() as u32;
    let (w, h) = ((900.0 * scale) as u32, ((32 + n * 44) as f32 * scale) as u32);
    win.set_size(size(w, h));
    ui.show().unwrap();
    let mut c = Canvas::new(w, h);
    let t = std::time::Instant::now();
    c.draw_full(&win);
    eprintln!("software render of {n} lines at {w}x{h}: {:?}", t.elapsed());
    let out = format!("{EVIDENCE_DIR}/a1_slint_sw.png");
    c.save_png(&out);
    println!("{out}");
}

fn gpu() {
    // Force the GPU renderer explicitly so a silent fallback to software would fail loudly.
    slint::BackendSelector::new().backend_name("winit".into()).renderer_name("femtovg".into()).select().expect("femtovg");
    let ui = A1Window::new().unwrap();
    ui.set_lines(lines());
    ui.show().unwrap();
    let weak = ui.as_weak();
    slint::Timer::single_shot(std::time::Duration::from_millis(1200), move || {
        let ui = weak.unwrap();
        let shot = ui.window().take_snapshot().expect("snapshot");
        let out = format!("{EVIDENCE_DIR}/a1_slint_gpu.png");
        save_snapshot(&shot, &out);
        println!("{out} {}x{} (scale {})", shot.width(), shot.height(), ui.window().scale_factor());
        slint::quit_event_loop().unwrap();
    });
    slint::run_event_loop().unwrap();
}

fn key(win: &slint::Window, text: impl Into<SharedString>) {
    let t: SharedString = text.into();
    win.dispatch_event(WindowEvent::KeyPressed { text: t.clone() });
    win.dispatch_event(WindowEvent::KeyReleased { text: t });
}

fn typing() {
    let p = install_headless();
    let ui = A1Typing::new().unwrap();
    let win = p.windows.borrow()[0].clone();
    win.set_size(size(900, 120));
    ui.show().unwrap();
    ui.invoke_focus_input();
    let mut c = Canvas::new(900, 120);
    let w = ui.window();
    let report = |label: &str, ui: &A1Typing| {
        let s = ui.get_typed();
        let cur = ui.get_cursor() as usize;
        let cps: Vec<String> = s.chars().map(|c| format!("{:04X}", c as u32)).collect();
        println!("{label:<34} text={:?} cps=[{}] cursor_byte={} (= after {} code points)", s.as_str(), cps.join(" "), cur, s[..cur.min(s.len())].chars().count());
    };
    // 1. type each code point as its own key event (what an InScript keyboard layout sends)
    for word in ["ക്ഷ", "ന്റെ", "കൊ"] {
        for ch in word.chars() {
            key(w, ch.to_string());
        }
    }
    report("typed ക്ഷ ന്റെ കൊ per code point", &ui);
    c.draw_full(&win);
    c.save_png(&format!("{EVIDENCE_DIR}/a1_typing_after_input.png"));
    // 2. one Backspace
    key(w, Key::Backspace);
    report("after 1 Backspace", &ui);
    // 3. Left arrow x1 from the end
    key(w, Key::LeftArrow);
    report("after 1 LeftArrow", &ui);
    key(w, Key::LeftArrow);
    report("after 2 LeftArrow", &ui);
    // 4. reset and test Devanagari + Tamil reorder + a committed multi-char string (what an IME commit sends)
    ui.set_typed("".into());
    key(w, "श्री कि");
    report("committed 'श्री कि' in one event", &ui);
    key(w, Key::Backspace);
    report("after 1 Backspace", &ui);
    ui.set_typed("".into());
    key(w, "கொ");
    key(w, Key::LeftArrow);
    report("Tamil கொ then LeftArrow", &ui);
    key(w, Key::Delete);
    report("then Delete", &ui);
    c.draw_full(&win);
}

fn type_ui() {
    let ui = A1Typing::new().unwrap();
    ui.invoke_focus_input();
    let _keep: Rc<()> = Rc::new(());
    ui.run().unwrap();
}
