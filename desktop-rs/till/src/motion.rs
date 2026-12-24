//! Motion (rust-desktop-plan/till-motion-spec.md): the one switch, and the few motions
//! Rust has to step (washes, pulses, the PIN shake, the key-cap echo, arrivals).
//!
//! Every `animate` in `ui/*.slint` has `enabled: Motion.on`. Rust decides `on`:
//! the Animations choice (Auto / On / Off, a local setting) and Windows' "Show
//! animations in Windows"; Auto also turns it off for the session (and on this PC) when
//! the first dialog enters draw slowly. Tests force it off, so every screenshot is the
//! settled frame. With it off nothing here ever sets a property: every motion property
//! keeps its resting value and the screens look exactly as they did before motion.
//!
//! Nothing here sits between a key and its result. The till handles the key, the
//! screens are redrawn with the final state, and only then does this file add
//! decoration that starts from that final state (or a dialog's enter, which the next key
//! finishes at once through `S.snap`).

use crate::{Motion, TillWindow, S};
use slint::{ComponentHandle, SharedString};
use std::cell::{Cell, RefCell};
use std::rc::{Rc, Weak};
use std::sync::atomic::{AtomicU8, Ordering};
use std::time::{Duration, Instant};

/// How the switch is decided in this process.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TestMode {
    /// The real till: setting, Windows, auto probe.
    Real = 0,
    /// Tests (--selftest, --shots, unit tests): always off.
    Off = 1,
    /// The motion checks and frame captures: always on, no probe.
    On = 2,
}

static TEST_MODE: AtomicU8 = AtomicU8::new(0);

pub fn set_test_mode(m: TestMode) {
    TEST_MODE.store(m as u8, Ordering::SeqCst);
}

pub fn test_mode() -> TestMode {
    match TEST_MODE.load(Ordering::SeqCst) {
        1 => TestMode::Off,
        2 => TestMode::On,
        _ => TestMode::Real,
    }
}

/// Windows' "Show animations in Windows" (SPI_GETCLIENTAREAANIMATION). Slint already
/// obeys it for every `animate`; Rust reads it too so its own stepped motion obeys.
/// Elsewhere: true (Slint reads no such setting off Windows).
pub fn os_allows() -> bool {
    #[cfg(windows)]
    {
        use windows_sys::Win32::UI::WindowsAndMessaging::{SystemParametersInfoW, SPI_GETCLIENTAREAANIMATION};
        let mut on: i32 = 1;
        // SAFETY: SPI_GETCLIENTAREAANIMATION writes one BOOL to the pointer given.
        let ok = unsafe { SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, (&mut on as *mut i32).cast(), 0) };
        ok == 0 || on != 0
    }
    #[cfg(not(windows))]
    {
        true
    }
}

/// The switch. `pref`: 0 auto, 1 on, 2 off. `slow_ms`: auto measured slow drawing.
pub fn decide(mode: TestMode, pref: u8, slow_ms: u32, os: bool) -> bool {
    match mode {
        TestMode::Off => false,
        TestMode::On => true,
        TestMode::Real => os && pref != 2 && (pref == 1 || slow_ms == 0),
    }
}

/// Auto mode's verdict over the probed enters: `Some(ms)` = too slow (median ms a frame).
/// Slow = the median gap between frames is over 40 ms (under 25 a second), or the enters
/// drew fewer than 4 frames each on average.
pub fn verdict(runs: &[Vec<Duration>]) -> Option<u32> {
    let mut gaps: Vec<Duration> = runs.iter().flat_map(|r| r.windows(2).map(|w| w[1].saturating_sub(w[0]))).collect();
    let frames: usize = runs.iter().map(|r| r.len()).sum();
    if runs.is_empty() {
        return None;
    }
    gaps.sort();
    let median = gaps.get(gaps.len() / 2).copied().unwrap_or(Duration::from_millis(1000));
    let ms = median.as_millis().min(u32::MAX as u128) as u32;
    if median > Duration::from_millis(40) || frames < 4 * runs.len() {
        Some(ms.max(1))
    } else {
        None
    }
}

/// What the screens showed after the last redraw (to see what just changed).
#[derive(Clone, Default, PartialEq)]
struct Seen {
    screen: i32,
    dialog: i32,
    banner: i32,
    sync_state: i32,
    printer_bad: bool,
    drawer_bad: bool,
    held: i32,
    msg: i32,
    pins: i32,
    flash_seq: u64,
    change_known: bool,
}

/// From the till, after a redraw.
pub struct Observed {
    pub flash_seq: u64,
    pub flash_line: usize,
    /// Pay dialog, cash, change to give above zero.
    pub change_known: bool,
}

/// Dialogs by their motion: 0 none, 1 Qty (none: hot path), 2 Pay (quick), 3 others.
fn dialog_class(screen: i32, dialog: i32) -> u8 {
    match (screen, dialog) {
        (_, 6) => 3,
        (_, 0) => 0,
        (2, 1) => 1,
        (2, 2) => 2,
        (2, _) => 3,
        _ => 0,
    }
}

const PROBE_RUNS: usize = 3;
const PROBE_FOR: Duration = Duration::from_millis(260);

pub struct Fx {
    win: slint::Weak<TillWindow>,
    on: Cell<bool>,
    os: Cell<bool>,
    seen: RefCell<Option<Seen>>,
    flash: slint::Timer,
    glow: slint::Timer,
    echo: slint::Timer,
    sync_done: slint::Timer,
    held: slint::Timer,
    device: slint::Timer,
    device_step: Cell<u8>,
    shake: slint::Timer,
    shake_step: Cell<u8>,
    probe: slint::Timer,
    probe_frames: RefCell<Vec<Duration>>,
    probe_runs: RefCell<Vec<Vec<Duration>>>,
    probe_t0: Cell<Option<Instant>>,
    /// Auto mode turned motion off this session: (ms a frame). Taken by `Ui` to keep it.
    pub slow: Cell<Option<u32>>,
    /// Auto is the setting and has not judged this PC slow (only then does the probe run).
    auto: Cell<bool>,
    /// Calls of the probe's frame handler (the self-test counts them against drawn frames).
    pub frames_seen: Cell<u32>,
}

impl Fx {
    pub fn new(win: &TillWindow) -> Rc<Fx> {
        let fx = Rc::new(Fx {
            win: win.as_weak(),
            on: Cell::new(false),
            os: Cell::new(os_allows()),
            seen: RefCell::new(None),
            flash: slint::Timer::default(),
            glow: slint::Timer::default(),
            echo: slint::Timer::default(),
            sync_done: slint::Timer::default(),
            held: slint::Timer::default(),
            device: slint::Timer::default(),
            device_step: Cell::new(0),
            shake: slint::Timer::default(),
            shake_step: Cell::new(0),
            probe: slint::Timer::default(),
            probe_frames: RefCell::new(Vec::new()),
            probe_runs: RefCell::new(Vec::new()),
            probe_t0: Cell::new(None),
            slow: Cell::new(None),
            auto: Cell::new(false),
            frames_seen: Cell::new(0),
        });
        let me = Rc::downgrade(&fx);
        win.global::<S>().on_frame(move || {
            if let Some(me) = me.upgrade() {
                me.frame();
            }
        });
        win.global::<Motion>().set_on(false);
        fx
    }

    pub fn on(&self) -> bool {
        self.on.get()
    }

    /// Windows' setting changed (read again when the window gets focus).
    pub fn reread_os(&self) {
        self.os.set(os_allows());
    }

    /// Sets the switch from the setting; returns it.
    pub fn set_switch(&self, pref: u8, slow_ms: u32) -> bool {
        let on = decide(test_mode(), pref, slow_ms, self.os.get());
        self.auto.set(pref == 0 && slow_ms == 0);
        if on != self.on.get() {
            self.on.set(on);
            if let Some(w) = self.win.upgrade() {
                w.global::<Motion>().set_on(on);
                if !on {
                    self.rest(&w);
                }
            }
        }
        on
    }

    /// Every motion property back to rest, every timer stopped.
    fn rest(&self, w: &TillWindow) {
        for t in [&self.flash, &self.glow, &self.echo, &self.sync_done, &self.held, &self.device, &self.shake, &self.probe] {
            t.stop();
        }
        let s = w.global::<S>();
        s.set_snap(false);
        s.set_arrive(true);
        s.set_banner_in(true);
        s.set_flash_on(false);
        s.set_change_glow(false);
        s.set_key_echo(SharedString::new());
        s.set_shake_x(0.0);
        s.set_sync_done(false);
        s.set_device_pulse(false);
        s.set_held_pulse(false);
        s.set_motion_probe(false);
        self.probe_frames.borrow_mut().clear();
    }

    /// A key the till used: the button that owns it echoes it for 100 ms.
    pub fn key_echo(self: &Rc<Self>, id: &str) {
        let Some(w) = self.win.upgrade() else { return };
        if !self.on.get() || id.is_empty() {
            return;
        }
        w.global::<S>().set_key_echo(id.into());
        let me = Rc::downgrade(self);
        self.echo.start(slint::TimerMode::SingleShot, Duration::from_millis(100), move || {
            if let Some(w) = me.upgrade().and_then(|m| m.win.upgrade()) {
                w.global::<S>().set_key_echo(SharedString::new());
            }
        });
    }

    fn pulse(self: &Rc<Self>, timer: &slint::Timer, ms: u64, set: fn(&S<'_>, bool)) {
        let Some(w) = self.win.upgrade() else { return };
        set(&w.global::<S>(), true);
        let me: Weak<Fx> = Rc::downgrade(self);
        timer.start(slint::TimerMode::SingleShot, Duration::from_millis(ms), move || {
            if let Some(w) = me.upgrade().and_then(|m| m.win.upgrade()) {
                set(&w.global::<S>(), false);
            }
        });
    }

    /// After every redraw: what changed, and the motion that goes with it.
    /// `from_key`: this redraw follows a key (or a click acting as one).
    pub fn after_render(self: &Rc<Self>, o: &Observed, from_key: bool) {
        let Some(w) = self.win.upgrade() else { return };
        let s = w.global::<S>();
        let now = Seen {
            screen: s.get_screen(),
            dialog: s.get_dialog(),
            banner: s.get_banner(),
            sync_state: s.get_sync_state(),
            printer_bad: s.get_printer_bad(),
            drawer_bad: s.get_drawer_bad(),
            held: s.get_held_count(),
            msg: s.get_msg(),
            pins: s.get_pin_len() + s.get_v_pin_len() + s.get_ns_pin_len() + s.get_pf1_len() + s.get_pf2_len() + s.get_ask_len(),
            flash_seq: o.flash_seq,
            change_known: o.change_known,
        };
        let prev = self.seen.borrow_mut().replace(now.clone());
        if !self.on.get() {
            return;
        }
        let Some(p) = prev else { return };

        // ---- enters and exits: dialogs, screens, banner
        let (was, is) = (dialog_class(p.screen, p.dialog), dialog_class(now.screen, now.dialog));
        // opening Pay or an occasional dialog, or closing one (the dim fades out); Qty and
        // dialog-to-dialog moves have none
        let dialog_motion = was != is && (is >= 2 || (is == 0 && was >= 2));
        let arrival = matches!((p.screen, now.screen), (0, 1) | (1, 2) | (0, 2) | (5, 0));
        if arrival {
            s.set_snap(false);
            s.set_arrive(false);
            // read it so the drop is taken (bindings are lazy), then rise from there
            let _ = w.get_stage_opacity();
            s.set_arrive(true);
        }
        if dialog_motion {
            s.set_snap(false);
            if is >= 2 {
                self.probe_start();
            }
        } else if from_key && !arrival {
            // any other key finishes whatever enter / exit is still running
            s.set_snap(true);
        }
        if p.banner == 0 && now.banner != 0 {
            s.set_banner_in(false);
            let _ = w.get_banner_opacity();
            s.set_banner_in(true);
        }

        // ---- decoration that starts from the final state
        if o.flash_seq != p.flash_seq {
            s.set_flash_line(o.flash_line as i32);
            self.pulse(&self.flash, 140, |s, v| s.set_flash_on(v));
        }
        if now.change_known && !p.change_known {
            self.pulse(&self.glow, 140, |s, v| s.set_change_glow(v));
        }
        if now.held > p.held {
            self.pulse(&self.held, 140, |s, v| s.set_held_pulse(v));
        }
        if p.sync_state != 0 && now.sync_state == 0 && s.get_sync_ever() {
            self.pulse(&self.sync_done, 400, |s, v| s.set_sync_done(v));
        }
        if (now.printer_bad && !p.printer_bad) || (now.drawer_bad && !p.drawer_bad) {
            self.device_pulse();
        }
        let refused = matches!(now.msg, 1 | 30 | 70 | 71 | 77 | 82 | 83);
        if from_key && refused && (p.msg != now.msg || (p.pins > 0 && now.pins == 0)) {
            self.shake();
        }
    }

    /// A problem arrived: the pill blinks softly twice (4 steps of 280 ms), then stays.
    fn device_pulse(self: &Rc<Self>) {
        let Some(w) = self.win.upgrade() else { return };
        w.global::<S>().set_device_pulse(true);
        self.device_step.set(1);
        let me = Rc::downgrade(self);
        self.device.start(slint::TimerMode::Repeated, Duration::from_millis(280), move || {
            let Some(me) = me.upgrade() else { return };
            let Some(w) = me.win.upgrade() else { return };
            let n = me.device_step.get();
            w.global::<S>().set_device_pulse(n == 2);
            me.device_step.set(n + 1);
            if n >= 3 {
                me.device.stop();
            }
        });
    }

    /// Wrong PIN: the dots go -4, +4, 0 px, 75 ms each.
    fn shake(self: &Rc<Self>) {
        let Some(w) = self.win.upgrade() else { return };
        w.global::<S>().set_shake_x(-4.0);
        self.shake_step.set(0);
        let me = Rc::downgrade(self);
        self.shake.start(slint::TimerMode::Repeated, Duration::from_millis(75), move || {
            let Some(me) = me.upgrade() else { return };
            let Some(w) = me.win.upgrade() else { return };
            let n = me.shake_step.get();
            w.global::<S>().set_shake_x(if n == 0 { 4.0 } else { 0.0 });
            me.shake_step.set(n + 1);
            if n >= 1 {
                me.shake.stop();
            }
        });
    }

    // ---- auto mode's probe (spec 8)

    fn probing(&self) -> bool {
        self.probe.running()
    }

    fn probe_start(self: &Rc<Self>) {
        if test_mode() != TestMode::Real || self.slow.get().is_some() || self.probe_runs.borrow().len() >= PROBE_RUNS || self.probing() {
            return;
        }
        let Some(w) = self.win.upgrade() else { return };
        if !self.auto.get() {
            return;
        }
        self.probe_frames.borrow_mut().clear();
        self.probe_t0.set(Some(Instant::now()));
        w.global::<S>().set_motion_probe(true);
        let me = Rc::downgrade(self);
        self.probe.start(slint::TimerMode::SingleShot, PROBE_FOR, move || {
            if let Some(me) = me.upgrade() {
                me.probe_end();
            }
        });
    }

    /// The probe binding re-read the animation clock: one drawn frame.
    fn frame(&self) {
        self.frames_seen.set(self.frames_seen.get() + 1);
        if let Some(t0) = self.probe_t0.get() {
            self.probe_frames.borrow_mut().push(t0.elapsed());
        }
    }

    fn probe_end(&self) {
        if let Some(w) = self.win.upgrade() {
            w.global::<S>().set_motion_probe(false);
        }
        self.probe_t0.set(None);
        let run = std::mem::take(&mut *self.probe_frames.borrow_mut());
        let mut runs = self.probe_runs.borrow_mut();
        runs.push(run);
        if runs.len() == PROBE_RUNS {
            if let Some(ms) = verdict(&runs) {
                eprintln!("bookledger till: motion auto-off: median {ms} ms/frame (software renderer)");
                self.slow.set(Some(ms));
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_switch() {
        // tests: always off / on, whatever the setting
        assert!(!decide(TestMode::Off, 1, 0, true));
        assert!(decide(TestMode::On, 2, 50, false));
        // real: Off wins; Windows' "no animations" wins; Auto obeys the probe, On ignores it
        assert!(!decide(TestMode::Real, 2, 0, true));
        assert!(!decide(TestMode::Real, 1, 0, false));
        assert!(decide(TestMode::Real, 0, 0, true));
        assert!(!decide(TestMode::Real, 0, 46, true));
        assert!(decide(TestMode::Real, 1, 46, true));
    }

    #[test]
    fn the_probe_verdict() {
        let run = |gap: u64, n: u64| (0..n).map(|i| Duration::from_millis(i * gap)).collect::<Vec<_>>();
        // 60 a second: fine
        assert_eq!(verdict(&[run(16, 16), run(17, 15), run(16, 16)]), None);
        // 22 a second: off, with the figure
        assert_eq!(verdict(&[run(46, 6), run(45, 6), run(47, 6)]), Some(46));
        // too few frames to see the enter at all
        assert!(verdict(&[run(20, 2), run(20, 2), run(20, 3)]).is_some());
        assert_eq!(verdict(&[]), None);
    }
}
