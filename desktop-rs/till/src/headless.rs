//! Headless software-renderer platform for --selftest and --shots (from the proof spike).
//! Its clock is real time, or a test clock the motion checks step by hand.

use slint::platform::software_renderer::{MinimalSoftwareWindow, PremultipliedRgbaColor, RepaintBufferType};
use slint::platform::{Platform, WindowAdapter};
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

pub struct Headless {
    pub windows: RefCell<Vec<Rc<MinimalSoftwareWindow>>>,
    start: std::time::Instant,
    /// Some: the test clock (stepped by `advance`), None: real time.
    manual: Cell<Option<Duration>>,
    /// How the next window keeps its pixels (NewBuffer: every frame drawn whole).
    next_buffer: Cell<RepaintBufferType>,
}

impl Headless {
    pub fn now(&self) -> Duration {
        self.manual.get().unwrap_or_else(|| self.start.elapsed())
    }
    /// Stops the clock where it is: from now on only `advance` moves it.
    pub fn freeze(&self) {
        if self.manual.get().is_none() {
            self.manual.set(Some(self.start.elapsed()));
        }
    }
    /// Moves the test clock on, then runs what fell due (timers, animations, change handlers).
    pub fn advance(&self, ms: u64) {
        self.freeze();
        self.manual.set(Some(self.now() + Duration::from_millis(ms)));
        slint::platform::update_timers_and_animations();
    }
    pub fn set_next_buffer(&self, b: RepaintBufferType) {
        self.next_buffer.set(b);
    }
}

struct Fwd(Rc<Headless>);
impl Platform for Fwd {
    fn create_window_adapter(&self) -> Result<Rc<dyn WindowAdapter>, slint::PlatformError> {
        let w = MinimalSoftwareWindow::new(self.0.next_buffer.get());
        self.0.windows.borrow_mut().push(w.clone());
        Ok(w)
    }
    fn duration_since_start(&self) -> std::time::Duration {
        self.0.now()
    }
}

thread_local! {
    static PLATFORM: RefCell<Option<Rc<Headless>>> = const { RefCell::new(None) };
}

/// The headless platform (installed on first use; one per process).
pub fn install() -> Rc<Headless> {
    PLATFORM.with(|p| {
        if let Some(h) = p.borrow().as_ref() {
            return h.clone();
        }
        let h = Rc::new(Headless {
            windows: RefCell::new(Vec::new()),
            start: std::time::Instant::now(),
            manual: Cell::new(None),
            next_buffer: Cell::new(RepaintBufferType::NewBuffer),
        });
        slint::platform::set_platform(Box::new(Fwd(h.clone()))).expect("platform set once");
        *p.borrow_mut() = Some(h.clone());
        h
    })
}

/// Draws what changed since the last call into `px` (all of it for a NewBuffer window);
/// returns whether anything was drawn.
pub fn draw(win: &MinimalSoftwareWindow, px: &mut [PremultipliedRgbaColor], w: u32) -> bool {
    win.draw_if_needed(|r| {
        r.render(px, w as usize);
    })
}

/// Renders the whole window and writes a PNG.
pub fn snapshot(win: &MinimalSoftwareWindow, w: u32, h: u32, path: &std::path::Path) -> std::io::Result<()> {
    win.set_size(slint::PhysicalSize::new(w, h));
    slint::platform::update_timers_and_animations();
    let mut px = vec![PremultipliedRgbaColor::default(); (w * h) as usize];
    win.request_redraw();
    draw(win, &mut px, w);
    write_png(&px, w, h, path)
}

/// Writes a frame drawn by `draw` as a PNG.
pub fn write_png(px: &[PremultipliedRgbaColor], w: u32, h: u32, path: &std::path::Path) -> std::io::Result<()> {
    let rgba: Vec<u8> = px.iter().flat_map(|p| [p.red, p.green, p.blue, 255]).collect();
    let f = std::fs::File::create(path)?;
    let mut enc = png::Encoder::new(std::io::BufWriter::new(f), w, h);
    enc.set_color(png::ColorType::Rgba);
    enc.set_depth(png::BitDepth::Eight);
    enc.write_header()?.write_image_data(&rgba)?;
    Ok(())
}

/// Working-set memory line for logs (Windows: GetProcessMemoryInfo; elsewhere: ps).
pub fn mem_line() -> String {
    #[cfg(windows)]
    {
        use windows_sys::Win32::System::ProcessStatus::{GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS};
        use windows_sys::Win32::System::Threading::GetCurrentProcess;
        let mut c: PROCESS_MEMORY_COUNTERS = unsafe { std::mem::zeroed() };
        let cb = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
        c.cb = cb;
        // SAFETY: pseudo-handle needs no closing; `c` is a writable, correctly sized struct.
        let ok = unsafe { GetProcessMemoryInfo(GetCurrentProcess(), &mut c, cb) };
        if ok == 0 {
            return "memory: unavailable".into();
        }
        format!(
            "working_set_kib={} peak_working_set_kib={} private_kib={} (GetProcessMemoryInfo)",
            c.WorkingSetSize / 1024,
            c.PeakWorkingSetSize / 1024,
            c.PagefileUsage / 1024
        )
    }
    #[cfg(not(windows))]
    {
        let out = std::process::Command::new("ps").args(["-o", "rss=", "-p", &std::process::id().to_string()]).output();
        let rss = out.ok().map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string()).unwrap_or_default();
        format!("rss_kib={rss} (ps)")
    }
}
