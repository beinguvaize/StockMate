//! Motion checks for --selftest, frame times, and (debug builds) --motion-frames.
//!
//! These run the real window with motion ON on the headless platform's test clock, so
//! every instant is chosen, not raced: a key is sent with no time passing, frames are
//! stepped 16 ms apart. What they prove:
//! - keys work from a dialog's first frame, and type-ahead across a dialog opening
//!   lands where it would with motion off (the same state after every key);
//! - the hot path is final on the next frame (Qty has no motion; any key finishes a
//!   running enter);
//! - every animation ends exactly on the static design (pixel-equal to motion off);
//! - an idle till runs no animation.

use crate::drive::{sample_clock, start, Driver};
use crate::headless::{self, Headless};
use crate::motion::{set_test_mode, TestMode};
use crate::store::MemoryStore;
use crate::Motion;
use slint::platform::software_renderer::{PremultipliedRgbaColor, RepaintBufferType};
use slint::platform::Key as SK;
use slint::{ComponentHandle, Model};
use std::rc::Rc;
use std::time::Instant;

const FRAME: u64 = 16;

fn platform() -> Rc<Headless> {
    crate::fonts::install();
    let p = headless::install();
    p.freeze();
    p
}

/// A fresh till on the sample shop with motion on, at billing.
fn billing(buffer: RepaintBufferType, w: u32, h: u32) -> Driver {
    set_test_mode(TestMode::On);
    let p = platform();
    p.set_next_buffer(buffer);
    let mut d = start(Box::new(MemoryStore::sample()), sample_clock());
    p.set_next_buffer(RepaintBufferType::NewBuffer);
    d.size(w, h);
    d.text("1");
    d.typ("1111");
    d.key(SK::Return);
    d.key(SK::Escape); // skip the count: billing
    settle(&p, &d);
    d
}

/// Settles every running motion (longest: 280 ms washes after a 400 ms hold), drawing
/// each frame as the real window does (a binding nobody draws is never evaluated).
fn settle(p: &Headless, d: &Driver) {
    for _ in 0..50 {
        p.advance(FRAME);
        let _ = frame_buf(d);
    }
}

fn frame_buf(d: &Driver) -> Vec<PremultipliedRgbaColor> {
    let mut px = vec![PremultipliedRgbaColor::default(); (d.w * d.h_px) as usize];
    d.win.request_redraw();
    headless::draw(&d.win, &mut px, d.w);
    px
}

fn same(a: &[PremultipliedRgbaColor], b: &[PremultipliedRgbaColor]) -> usize {
    a.iter().zip(b).filter(|(x, y)| (x.red, x.green, x.blue, x.alpha) != (y.red, y.green, y.blue, y.alpha)).count()
}

/// The frame as it stands with motion on, against the same state with motion off
/// (every animation jumps to its end): number of differing pixels.
fn settled_differs(d: &Driver) -> usize {
    let on = frame_buf(d);
    d.ui.global::<Motion>().set_on(false);
    let off = frame_buf(d);
    d.ui.global::<Motion>().set_on(true);
    same(&on, &off)
}

/// What the cashier can see and use after a key: compared between motion off and on.
fn fingerprint(d: &Driver) -> String {
    let s = d.s();
    let lines: Vec<String> = s.get_lines().iter().map(|l| format!("{}x{}={}", l.name, l.qty, l.amount)).collect();
    format!(
        "screen={} dialog={} lines={:?} total={} cur={} search='{}' sfocus={} sink={} toast={}/{}/{}/{} msg={} qe={}:{} pin={} p_in='{}' p_m={} held={} drop={}:{} cust={} q={}",
        s.get_screen(),
        s.get_dialog(),
        lines,
        s.get_total(),
        s.get_cart_cur(),
        s.get_search_text(),
        d.ui.get_search_has_focus(),
        d.ui.get_sink_has_focus(),
        s.get_toast(),
        s.get_toast_kind(),
        s.get_toast_bill(),
        s.get_toast_msg(),
        s.get_msg(),
        s.get_qe_active(),
        s.get_qe_text(),
        s.get_pin_len(),
        s.get_p_input(),
        s.get_p_method(),
        s.get_held_count(),
        s.get_drop_open(),
        s.get_drop_cur(),
        s.get_cust_name(),
        s.get_q_qty(),
    )
}

#[derive(Clone, Copy)]
enum A {
    K(SK),
    T(&'static str),
    Shift(SK),
}

/// A fast cashier: sign in, bill with qty edits, pay, hold, recall, customer, discount,
/// returns list, close shift and back. Every key with no pause after it.
const SCRIPT: &[A] = &[
    A::T("1"),
    A::T("1111"),
    A::K(SK::Return),
    A::K(SK::Escape),
    A::T("sugar 1"),
    A::K(SK::Return),
    A::T("2*toor dal 1"),
    A::K(SK::Return),
    A::T("tea"),
    A::K(SK::DownArrow),
    A::K(SK::Return),
    A::K(SK::UpArrow),
    A::K(SK::F4),
    A::T("3"),
    A::K(SK::Return),
    A::K(SK::Tab),
    A::T("2"),
    A::K(SK::Tab),
    A::T("+"),
    A::K(SK::F10),
    A::T("2000"),
    A::K(SK::Return),
    A::T("sugar 1"),
    A::K(SK::Return),
    A::K(SK::F8),
    A::T("milk 1"),
    A::K(SK::Return),
    A::K(SK::F7),
    A::K(SK::Return),
    A::K(SK::F3),
    A::T("ram"),
    A::K(SK::Return),
    A::K(SK::F6),
    A::T("10"),
    A::K(SK::Return),
    A::K(SK::F10),
    A::K(SK::Escape),
    A::K(SK::F9),
    A::K(SK::Escape),
    A::K(SK::F12),
    A::K(SK::Escape),
    A::Shift(SK::F11),
    A::T("x"),
    A::K(SK::F10),
    A::K(SK::Return),
];

fn act(d: &Driver, a: A) {
    match a {
        A::K(k) => d.key(k),
        A::T(t) => d.typ(t),
        A::Shift(k) => d.shift_key(k),
    }
}

fn run_script(on: bool) -> Vec<String> {
    set_test_mode(if on { TestMode::On } else { TestMode::Off });
    let p = platform();
    let d = start(Box::new(MemoryStore::sample()), sample_clock());
    let mut out = Vec::new();
    for a in SCRIPT {
        act(&d, *a);
        out.push(fingerprint(&d));
        p.advance(FRAME);
    }
    out
}

/// The motion checks. `c(name, ok, detail)`.
pub fn checks(c: &mut dyn FnMut(&str, bool, String)) {
    let p = platform();

    // ---- type-ahead parity: the same keys with motion off and on, one frame apart
    let off = run_script(false);
    let on = run_script(true);
    let first_diff = off.iter().zip(&on).position(|(a, b)| a != b);
    c(
        "motion: a fast key script leaves the same state after every key, motion on or off",
        first_diff.is_none() && off.len() == SCRIPT.len(),
        match first_diff {
            Some(i) => format!("key {i}: off {} / on {}", off[i], on[i]),
            None => format!("{} keys", off.len()),
        },
    );

    let d = billing(RepaintBufferType::NewBuffer, 1366, 768);
    let s = d.s();

    // ---- hot path: a scan is final on the next frame; the wash only decorates it
    d.typ("sugar 1");
    d.key(SK::Return);
    let row = s.get_lines().row_count();
    c(
        "motion: a line added is on screen at once, the wash starts on it",
        row == 1 && s.get_flash_on() && s.get_flash_line() == 0 && d.ui.get_stage_opacity() == 1.0,
        format!("rows={row} flash={} line={}", s.get_flash_on(), s.get_flash_line()),
    );
    settle(&p, &d);
    c("motion: the wash is gone by itself", !s.get_flash_on(), String::new());

    // ---- Qty (F4): hot path, no motion at all
    d.key(SK::F4);
    c(
        "motion: F4 opens Qty fully on its first frame (dim at once, no fade)",
        s.get_dialog() == 1 && d.ui.get_dim_opacity() == 1.0,
        format!("dialog={} dim={}", s.get_dialog(), d.ui.get_dim_opacity()),
    );
    d.typ("3");
    d.key(SK::Return);
    c(
        "motion: Qty closes with its dim on the same frame",
        s.get_dialog() == 0 && d.ui.get_dim_opacity() == 0.0 && s.get_lines().row_data(0).map(|l| l.qty == "3").unwrap_or(false),
        format!("dialog={} dim={}", s.get_dialog(), d.ui.get_dim_opacity()),
    );

    // ---- Pay (F10): the panel in the rail's place, never a dim; keys from frame one;
    // the first digit finishes the fade-in
    settle(&p, &d); // Qty's dim has gone
    d.key(SK::F10);
    let pay0 = d.ui.get_pay_opacity();
    c(
        "motion: the payment panel is readable on its first frame (half, no movement, no dim)",
        s.get_dialog() == 2 && (0.45..0.55).contains(&pay0) && d.ui.get_dim_opacity() == 0.0,
        format!("pay={pay0} dim={}", d.ui.get_dim_opacity()),
    );
    d.typ("500");
    c(
        "motion: digits typed on the panel's first frame are taken and show it fully",
        s.get_p_input() == "500" && d.ui.get_pay_opacity() == 1.0 && d.ui.get_dim_opacity() == 0.0,
        format!("input='{}' pay={} dim={}", s.get_p_input(), d.ui.get_pay_opacity(), d.ui.get_dim_opacity()),
    );
    settle(&p, &d);
    let px = settled_differs(&d);
    c("motion: the payment panel (change glow included) ends pixel-equal to motion off", px == 0, format!("{px} px differ"));
    d.key(SK::Escape);
    p.advance(60);
    c("motion: Esc closes the panel at once, nothing to fade", s.get_dialog() == 0 && d.ui.get_dim_opacity() == 0.0, format!("dim={}", d.ui.get_dim_opacity()));
    settle(&p, &d);
    // a dialog's dim fading out (was shown after Pay; now after the customer dialog)
    d.key(SK::F3);
    settle(&p, &d);
    d.key(SK::Escape);
    p.advance(60);
    let dim = d.ui.get_dim_opacity();
    c("motion: the dim fades out behind the live bill", dim > 0.0 && dim < 1.0, format!("dim={dim}"));
    d.text("x");
    c("motion: a key during the dim's fade-out ends it at once", d.ui.get_dim_opacity() == 0.0 && s.get_search_text() == "x", format!("dim={}", d.ui.get_dim_opacity()));
    d.key(SK::Escape);
    settle(&p, &d);

    // ---- an occasional dialog: rises and fades; Esc mid-enter closes now
    d.key(SK::F8);
    settle(&p, &d);
    d.key(SK::F7);
    let (o0, dim0) = (d.ui.get_occ_opacity(), d.ui.get_dim_opacity());
    p.advance(60);
    let (o60, dim60) = (d.ui.get_occ_opacity(), d.ui.get_dim_opacity());
    c(
        "motion: F7 held bills rises and fades in, on a fading-in dim",
        s.get_dialog() == 3 && o0 < 0.05 && o60 > o0 && o60 < 1.0 && dim60 > dim0 && dim60 < 1.0,
        format!("card {o0:.2}->{o60:.2} dim {dim0:.2}->{dim60:.2}"),
    );
    d.key(SK::Escape);
    c("motion: Esc 60 ms into the enter closes it on that frame", s.get_dialog() == 0 && d.ui.get_occ_opacity() == 0.0, format!("dialog={}", s.get_dialog()));
    settle(&p, &d);
    c("motion: the dim is gone after the fade", d.ui.get_dim_opacity() == 0.0, String::new());
    d.key(SK::F7);
    d.key(SK::Return);
    c(
        "motion: Enter on the held list's first frame recalls the bill",
        s.get_dialog() == 0 && s.get_lines().row_count() == 1,
        format!("dialog={} lines={}", s.get_dialog(), s.get_lines().row_count()),
    );
    settle(&p, &d);

    // ---- every animation ends on the static design
    d.key(SK::F9);
    settle(&p, &d);
    let px = settled_differs(&d);
    c("motion: an entered dialog ends pixel-equal to motion off", px == 0, format!("{px} px differ"));
    d.key(SK::Escape);
    d.text("x"); // hides the recall toast: the next one arrives afresh
    d.key(SK::Escape);
    settle(&p, &d);
    d.key(SK::F10);
    d.key(SK::Return);
    let t0 = d.ui.get_toast_opacity();
    settle(&p, &d);
    let px = settled_differs(&d);
    c("motion: the saved toast arrives and ends pixel-equal to motion off", s.get_toast() && t0 < 0.05 && px == 0, format!("start {t0:.2}, {px} px differ"));
    d.text("x");
    c("motion: the next key hides the toast (state at once)", !s.get_toast(), String::new());
    p.advance(60);
    let mid = d.ui.get_toast_opacity();
    settle(&p, &d);
    c("motion: the toast fades out, then is gone", mid > 0.0 && mid < 1.0 && d.ui.get_toast_opacity() == 0.0, format!("mid={mid:.2}"));
    d.key(SK::Escape);
    d.key(SK::F11); // demo: offline banner
    let b0 = d.ui.get_banner_opacity();
    settle(&p, &d);
    let px = settled_differs(&d);
    c("motion: the offline banner fades in and ends pixel-equal to motion off", s.get_banner() == 1 && b0 < 0.05 && px == 0, format!("start {b0:.2}, {px} px differ"));

    // ---- the sending arc runs only while sending; idle runs nothing
    d.key(SK::F11); // sending
    p.advance(FRAME);
    let _ = frame_buf(&d);
    p.advance(FRAME);
    let _ = frame_buf(&d);
    let busy = d.ui.window().has_active_animations();
    for _ in 0..3 {
        d.key(SK::F11); // checking, needs owner, back to quiet
    }
    settle(&p, &d);
    let _ = frame_buf(&d);
    p.advance(FRAME);
    let _ = frame_buf(&d);
    let idle = d.ui.window().has_active_animations();
    c("motion: the sending arc animates while sending; an idle till runs no animation", busy && !idle, format!("sending={busy} idle={idle}"));

    // ---- auto mode's probe: its handler runs once per drawn frame, only while probing
    let seen0 = d.h.fx.frames_seen.get();
    for _ in 0..5 {
        p.advance(FRAME);
        let _ = frame_buf(&d);
    }
    let idle_calls = d.h.fx.frames_seen.get() - seen0;
    s.set_motion_probe(true);
    let seen1 = d.h.fx.frames_seen.get();
    for _ in 0..10 {
        p.advance(FRAME);
        let _ = frame_buf(&d);
    }
    let calls = d.h.fx.frames_seen.get() - seen1;
    s.set_motion_probe(false);
    p.advance(FRAME);
    c(
        "motion: the auto-off probe sees one call per frame (10 frames), none when idle",
        calls == 10 && idle_calls == 0,
        format!("probing={calls} idle={idle_calls}"),
    );

    // ---- a refused PIN shakes the dots, the next digit is taken at once
    d.key(SK::F9);
    d.key(SK::Delete);
    d.typ("2222");
    d.key(SK::Return);
    let (shake, msg) = (s.get_shake_x(), s.get_msg());
    d.text("9");
    c(
        "motion: a refused PIN shakes the row; the next digit is taken on the same frame",
        s.get_dialog() == 8 && msg == 30 && shake != 0.0 && s.get_v_pin_len() == 1,
        format!("dialog={} msg={msg} shake={shake} pin={}", s.get_dialog(), s.get_v_pin_len()),
    );
    settle(&p, &d);
    c("motion: the shake ends where it started", s.get_shake_x() == 0.0, format!("x={}", s.get_shake_x()));

    set_test_mode(TestMode::Off);
}

/// Frame time of the software renderer, during a dialog enter and a toast enter, at the
/// till's two sizes. Prints INFO lines (no pass/fail: it depends on the machine).
pub fn timing() {
    for (w, h) in [(1366u32, 768u32), (1920, 1080)] {
        for (label, buffer) in [("whole frame", RepaintBufferType::NewBuffer), ("changed area", RepaintBufferType::ReusedBuffer)] {
            let d = billing(buffer, w, h);
            let p = platform();
            for q in ["sugar 1", "toor dal 1", "tea", "milk 1", "bread"] {
                d.add(q);
            }
            d.key(SK::F8);
            d.add("sugar 1");
            settle(&p, &d);
            let mut px = vec![PremultipliedRgbaColor::default(); (w * h) as usize];
            d.win.request_redraw();
            headless::draw(&d.win, &mut px, w);
            d.key(SK::F7);
            measure(&d, &p, &mut px, label, "dialog enter (F7, rise + dim)");
            d.key(SK::Escape);
            settle(&p, &d);
            let _ = headless::draw(&d.win, &mut px, w);
            d.key(SK::F10);
            d.key(SK::Return);
            measure(&d, &p, &mut px, label, "toast enter (bill saved)");
        }
    }
    set_test_mode(TestMode::Off);
}

fn measure(d: &Driver, p: &Headless, px: &mut [PremultipliedRgbaColor], label: &str, what: &str) {
    let mut times = Vec::new();
    for _ in 0..18 {
        p.advance(FRAME);
        let t = Instant::now();
        if headless::draw(&d.win, px, d.w) {
            times.push(t.elapsed().as_secs_f64() * 1000.0);
        }
    }
    let n = times.len().max(1) as f64;
    let avg = times.iter().sum::<f64>() / n;
    let max = times.iter().cloned().fold(0.0, f64::max);
    println!("INFO motion frame time {}x{} {label}: {what} avg {avg:.1} ms, max {max:.1} ms ({} frames drawn)", d.w, d.h_px, times.len());
}

/// --motion-frames DIR (debug builds): a few frames of each motion as PNGs.
#[cfg(debug_assertions)]
pub fn frames(dir: &std::path::Path) -> i32 {
    std::fs::create_dir_all(dir).expect("frames dir");
    let p = platform();
    let shoot = |d: &Driver, name: &str| {
        let px = frame_buf(d);
        let path = dir.join(format!("{name}.png"));
        headless::write_png(&px, d.w, d.h_px, &path).expect("png");
    };
    // step the clock to each instant (ms after the trigger) and shoot
    let seq = |d: &Driver, name: &str, at: &[u64]| {
        let mut t = 0;
        for &ms in at {
            while t < ms {
                let step = FRAME.min(ms - t);
                p.advance(step);
                let _ = frame_buf(d); // drawn as the real window draws every frame
                t += step;
            }
            shoot(d, &format!("{name}-{ms:03}ms"));
        }
    };

    // arrival: sign in -> open shift
    set_test_mode(TestMode::On);
    let d = start(Box::new(MemoryStore::sample()), sample_clock());
    p.advance(100);
    d.text("1");
    d.typ("2222");
    d.key(SK::Return);
    seq(&d, "a-pin-shake", &[0, 40, 75, 115, 150, 230]);
    d.typ("1111");
    d.key(SK::Return);
    seq(&d, "b-arrive-open-shift", &[0, 60, 120, 240, 400]);
    d.key(SK::Escape);
    p.advance(600);
    drop(d);

    let d = billing(RepaintBufferType::NewBuffer, 1366, 768);
    for q in ["wheat atta 5", "toor dal 1", "2*sugar 1"] {
        d.add(q);
    }
    p.advance(800);
    d.add("tea powder 250");
    seq(&d, "c-row-wash", &[0, 100, 140, 200, 300, 450]);
    d.key(SK::F8);
    seq(&d, "d-held-wash", &[0, 140, 300, 450]);
    d.add("sugar 1");
    p.advance(800);
    d.key(SK::F7);
    seq(&d, "e-dialog-enter", &[0, 30, 60, 120, 220, 400]);
    d.key(SK::Escape);
    seq(&d, "f-dialog-esc", &[0, 60, 120, 200]);
    d.key(SK::F10);
    seq(&d, "g-pay-enter", &[0, 60, 120, 200]);
    d.typ("200");
    seq(&d, "h-change-glow", &[0, 80, 140, 220, 320, 450]);
    d.key(SK::Return);
    seq(&d, "i-toast-tick", &[0, 60, 120, 200, 260, 400]);
    d.text("x");
    seq(&d, "j-toast-out", &[0, 60, 120, 200]);
    d.key(SK::Escape);
    p.advance(600);
    d.key(SK::F11);
    seq(&d, "k-offline-banner", &[0, 60, 120, 200, 400]);
    d.key(SK::F11);
    let s = d.s();
    s.set_sync_waiting(12);
    s.set_sync_sent(3);
    p.advance(400);
    let _ = frame_buf(&d);
    s.set_sync_sent(9);
    seq(&d, "l-sending-bar", &[0, 60, 140, 280, 400]);
    for _ in 0..3 {
        d.key(SK::F11);
    }
    // the sample shop has never reached a server, so "all sent" is pulsed by hand here
    p.advance(600);
    s.set_sync_done(true);
    seq(&d, "m-all-sent", &[0, 200]);
    s.set_sync_done(false);
    seq(&d, "m-all-sent-out", &[0, 100, 200, 300]);
    d.shift_key(SK::F11);
    seq(&d, "n-problem-pulse", &[0, 160, 280, 440, 560, 720, 840, 1000, 1200]);
    d.shift_key(SK::F11);
    p.advance(600);
    s.set_motion_probe(false);
    set_test_mode(TestMode::Off);
    println!("frames in {}", dir.display());
    0
}
