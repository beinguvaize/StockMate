//! A1 Arabic – does Arabic shape / reorder / edit correctly in Slint 1.19.1 (software renderer)?
//!
//!   a1_arabic --sw       headless software render of data/a1_arabic.tsv:
//!                          evidence/arabic_slint_sans.png   (default font = Inter -> Noto Sans Arabic fallback)
//!                          evidence/arabic_slint_naskh.png  (font-family "Noto Naskh Arabic")
//!                          evidence/arabic_slint_sans_right.png (horizontal-alignment: right)
//!                          evidence/arabic_table_rtl.png / arabic_table_left.png
//!   a1_arabic --typing   synthetic key events into a TextInput; prints text / cursor byte offset / cursor pixel x
use a_screens::*;
use slint::platform::{Key, WindowEvent};
use slint::{ModelRc, SharedString, VecModel};

fn model(v: Vec<SharedString>) -> ModelRc<SharedString> {
    ModelRc::new(VecModel::from(v))
}

fn render(p: &HeadlessPlatform, out: &str, w: u32, h: u32, scale: f32) {
    let win = p.windows.borrow().last().unwrap().clone();
    win.dispatch_event(WindowEvent::ScaleFactorChanged { scale_factor: scale });
    win.set_size(size((w as f32 * scale) as u32, (h as f32 * scale) as u32));
    let mut c = Canvas::new((w as f32 * scale) as u32, (h as f32 * scale) as u32);
    c.draw_full(&win);
    c.save_png(&format!("{EVIDENCE_DIR}/{out}"));
    println!("{out}");
}

fn main() {
    let mode = std::env::args().nth(1).unwrap_or_else(|| "--sw".into());
    install_bundled_fonts();
    match mode.as_str() {
        "--sw" => sw(),
        "--typing" => typing(),
        m => panic!("unknown mode {m}"),
    }
}

fn sw() {
    let p = install_headless();
    let rows = load_a1_arabic();
    let n = rows.len() as u32;
    let h = 32 + n * 44;
    let lines = || model(rows.iter().map(|(_, t)| t.as_str().into()).collect());
    let mut keep: Vec<Box<dyn std::any::Any>> = vec![];
    for (fam, right, out) in [
        ("", false, "arabic_slint_sans.png"),
        ("Noto Naskh Arabic", false, "arabic_slint_naskh.png"),
        ("", true, "arabic_slint_sans_right.png"),
    ] {
        let ui = A1Arabic::new().unwrap();
        ui.set_lines(lines());
        ui.set_fam(fam.into());
        ui.set_right_align(right);
        ui.show().unwrap();
        render(&p, out, 900, h, 2.0);
        keep.push(Box::new(ui));
    }
    // table: name | qty | price
    let trows: Vec<Vec<SharedString>> = [
        ("أرز بسمتي ١ كجم", "٢", "₹٩٠٠٫٠٠"),
        ("سكر 5 كجم", "2", "₹ 450.00"),
        ("حليب طازج", "12", "₹ 1,080.00"),
        ("Basmati أرز 5kg", "1", "₹450.00"),
        ("चावल बासमती 5 किलो", "1", "₹450.00"),
    ]
    .iter()
    .map(|(a, b, c)| vec![(*a).into(), (*b).into(), (*c).into()])
    .collect();
    for (right, out) in [(true, "arabic_table_rtl.png"), (false, "arabic_table_left.png")] {
        let ui = A1ArabicTable::new().unwrap();
        ui.set_rows(ModelRc::new(VecModel::from(trows.iter().map(|r| ModelRc::new(VecModel::from(r.clone()))).collect::<Vec<_>>())));
        ui.set_name_right(right);
        ui.show().unwrap();
        render(&p, out, 900, 32 + trows.len() as u32 * 44, 2.0);
        keep.push(Box::new(ui));
    }
}

fn key(win: &slint::Window, text: impl Into<SharedString>) {
    let t: SharedString = text.into();
    win.dispatch_event(WindowEvent::KeyPressed { text: t.clone() });
    win.dispatch_event(WindowEvent::KeyReleased { text: t });
}

/// x (physical px) of the text cursor: columns that are dark in `cur` but light in `prev` (same text, cursor moved).
fn cursor_x(prev: &Canvas, cur: &Canvas) -> Option<Vec<u32>> {
    let mut xs = vec![];
    for x in 0..cur.w {
        let mut hits = 0;
        for y in 0..cur.h {
            let i = (y * cur.w + x) as usize;
            if cur.px[i].red < 100 && prev.px[i].red > 200 {
                hits += 1;
            }
        }
        if hits > 20 {
            xs.push(x);
        }
    }
    if xs.is_empty() { None } else { Some(xs) }
}

fn typing() {
    let p = install_headless();
    let ui = A1Typing::new().unwrap();
    let win = p.windows.borrow()[0].clone();
    let (w, h) = (900u32, 120u32);
    win.set_size(size(w, h));
    ui.show().unwrap();
    ui.invoke_focus_input();
    let mut c = Canvas::new(w, h);
    let mut prev = Canvas::new(w, h);
    let wd = ui.window();
    let report = |label: &str, ui: &A1Typing, c: &mut Canvas, prev: &mut Canvas, save: Option<&str>| {
        std::mem::swap(c, prev);
        c.draw_full(&win);
        let s = ui.get_typed();
        let cur = ui.get_cursor() as usize;
        let cps: Vec<String> = s.chars().map(|c| format!("{:04X}", c as u32)).collect();
        let cx = cursor_x(prev, c).map(|v| format!("{:?}", v)).unwrap_or("-".into());
        println!("{label:<44} text={:?} cps=[{}] cursor_byte={} (after {} code points) cursor_px_x={cx}", s.as_str(), cps.join(" "), cur, s[..cur.min(s.len())].chars().count());
        if let Some(n) = save {
            c.save_png(&format!("{EVIDENCE_DIR}/{n}"));
        }
    };
    // 1. pure Arabic typed one code point at a time (what a keyboard sends): بسمتي
    for ch in "حليب طازج".chars() {
        key(wd, ch.to_string());
    }
    report("typed 'حليب طازج' per code point", &ui, &mut c, &mut prev, Some("arabic_typing_1_typed.png"));
    // 2. Left / Right at the end of the text
    for i in 1..=3 {
        key(wd, Key::LeftArrow);
        report(&format!("LeftArrow #{i}"), &ui, &mut c, &mut prev, if i == 3 { Some("arabic_typing_2_left3.png") } else { None });
    }
    for i in 1..=2 {
        key(wd, Key::RightArrow);
        report(&format!("RightArrow #{i}"), &ui, &mut c, &mut prev, None);
    }
    key(wd, Key::Home);
    report("Home", &ui, &mut c, &mut prev, None);
    key(wd, Key::RightArrow);
    report("RightArrow from Home", &ui, &mut c, &mut prev, None);
    key(wd, Key::End);
    report("End", &ui, &mut c, &mut prev, None);
    // 3. Backspace twice, Delete
    key(wd, Key::Backspace);
    report("Backspace #1 (at end)", &ui, &mut c, &mut prev, None);
    key(wd, Key::Backspace);
    report("Backspace #2", &ui, &mut c, &mut prev, None);
    key(wd, Key::LeftArrow);
    key(wd, Key::LeftArrow);
    report("LeftArrow x2 then", &ui, &mut c, &mut prev, None);
    key(wd, Key::Delete);
    report("Delete (forward)", &ui, &mut c, &mut prev, None);
    key(wd, Key::Backspace);
    report("Backspace mid-string", &ui, &mut c, &mut prev, None);
    // 4. combining marks: harakat typed as separate code points, Backspace / arrows
    ui.set_typed("".into());
    for ch in "مُحَمَّد".chars() {
        key(wd, ch.to_string());
    }
    report("typed 'مُحَمَّد' (with harakat)", &ui, &mut c, &mut prev, Some("arabic_typing_3_harakat.png"));
    key(wd, Key::Backspace);
    report("Backspace after harakat word", &ui, &mut c, &mut prev, None);
    key(wd, Key::LeftArrow);
    report("LeftArrow", &ui, &mut c, &mut prev, None);
    key(wd, Key::LeftArrow);
    report("LeftArrow", &ui, &mut c, &mut prev, None);
    key(wd, Key::LeftArrow);
    report("LeftArrow", &ui, &mut c, &mut prev, None);
    // 5. lam-alef typed as two code points
    ui.set_typed("".into());
    for ch in "لا".chars() {
        key(wd, ch.to_string());
    }
    report("typed lam + alef", &ui, &mut c, &mut prev, None);
    key(wd, Key::Backspace);
    report("Backspace after lam-alef", &ui, &mut c, &mut prev, None);
    key(wd, Key::LeftArrow);
    // 6. mixed Arabic + Latin + digits typed per code point
    ui.set_typed("".into());
    for ch in "أرز Basmati 5kg ₹450".chars() {
        key(wd, ch.to_string());
    }
    report("typed mixed 'أرز Basmati 5kg ₹450'", &ui, &mut c, &mut prev, Some("arabic_typing_4_mixed.png"));
    for i in 1..=8 {
        key(wd, Key::LeftArrow);
        report(&format!("mixed LeftArrow #{i}"), &ui, &mut c, &mut prev, if i == 8 { Some("arabic_typing_5_mixed_left8.png") } else { None });
    }
    key(wd, Key::Home);
    report("mixed Home", &ui, &mut c, &mut prev, None);
    for i in 1..=8 {
        key(wd, Key::RightArrow);
        report(&format!("mixed RightArrow #{i}"), &ui, &mut c, &mut prev, if i == 8 { Some("arabic_typing_6_mixed_right8.png") } else { None });
    }
    key(wd, Key::Backspace);
    report("mixed Backspace", &ui, &mut c, &mut prev, None);
    // 7. a whole committed string (what an IME / paste sends)
    ui.set_typed("".into());
    key(wd, "سكر 5 كجم");
    report("committed 'سكر 5 كجم' in one event", &ui, &mut c, &mut prev, None);
}
