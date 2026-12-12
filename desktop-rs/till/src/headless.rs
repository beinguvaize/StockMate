//! Headless software-renderer platform for --selftest and --shots (from the proof spike).

use slint::platform::software_renderer::{MinimalSoftwareWindow, PremultipliedRgbaColor, RepaintBufferType};
use slint::platform::{Platform, WindowAdapter};
use std::cell::RefCell;
use std::rc::Rc;

pub struct Headless {
    pub windows: RefCell<Vec<Rc<MinimalSoftwareWindow>>>,
    start: std::time::Instant,
}

struct Fwd(Rc<Headless>);
impl Platform for Fwd {
    fn create_window_adapter(&self) -> Result<Rc<dyn WindowAdapter>, slint::PlatformError> {
        let w = MinimalSoftwareWindow::new(RepaintBufferType::NewBuffer);
        self.0.windows.borrow_mut().push(w.clone());
        Ok(w)
    }
    fn duration_since_start(&self) -> std::time::Duration {
        self.0.start.elapsed()
    }
}

pub fn install() -> Rc<Headless> {
    let p = Rc::new(Headless { windows: RefCell::new(Vec::new()), start: std::time::Instant::now() });
    slint::platform::set_platform(Box::new(Fwd(p.clone()))).expect("platform set once");
    p
}

/// Renders the whole window and writes a PNG.
pub fn snapshot(win: &MinimalSoftwareWindow, w: u32, h: u32, path: &std::path::Path) -> std::io::Result<()> {
    win.set_size(slint::PhysicalSize::new(w, h));
    slint::platform::update_timers_and_animations();
    let mut px = vec![PremultipliedRgbaColor::default(); (w * h) as usize];
    win.request_redraw();
    win.draw_if_needed(|r| {
        r.render(&mut px, w as usize);
    });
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
