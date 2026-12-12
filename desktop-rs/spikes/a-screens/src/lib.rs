//! Shared helpers for the group-A screen spikes: bundled fonts, a headless
//! software-renderer platform, and PNG output.

use slint::fontique_012::fontique;
use slint::platform::software_renderer::{MinimalSoftwareWindow, RepaintBufferType, Rgb565Pixel};
use slint::platform::{Platform, WindowAdapter};
use slint::{PhysicalSize, Rgba8Pixel, SharedPixelBuffer};
use std::cell::RefCell;
use std::rc::Rc;
use std::sync::Arc;

slint::include_modules!();

pub const FONT_DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/fonts");
pub const EVIDENCE_DIR: &str = concat!(env!("CARGO_MANIFEST_DIR"), "/evidence");

/// (file, ISO 15924 script tag or "" for the base UI fonts)
const FONTS: &[(&str, &str)] = &[
    ("Inter-Regular.ttf", ""),
    ("Inter-SemiBold.ttf", ""),
    ("NotoSans-Regular.ttf", ""),
    ("NotoSansMalayalam-Regular.ttf", "Mlym"),
    ("NotoSansDevanagari-Regular.ttf", "Deva"),
    ("NotoSansTamil-Regular.ttf", "Taml"),
    ("NotoSansTelugu-Regular.ttf", "Telu"),
    ("NotoSansKannada-Regular.ttf", "Knda"),
    ("NotoSansBengali-Regular.ttf", "Beng"),
    ("NotoSansGujarati-Regular.ttf", "Gujr"),
    ("NotoSansArabic-Regular.ttf", "Arab"),
    // "-" = registered by family name only (selectable with font-family), no fallback role
    ("NotoNaskhArabic-Regular.ttf", "-"),
];

/// Builds a font collection that contains ONLY the bundled fonts (no system fonts),
/// makes Inter (then Noto Sans) the default sans-serif/system-ui family, and routes
/// each Indic script to its bundled Noto font. Must run before the platform is initialised.
/// Set A_SYSTEM_FONTS=1 to keep system fonts (for comparing against the OS fallback).
pub fn install_bundled_fonts() {
    let system_fonts = std::env::var("A_SYSTEM_FONTS").is_ok();
    let mut collection = fontique::Collection::new(fontique::CollectionOptions {
        shared: true,
        system_fonts,
    });
    let mut base = Vec::new();
    for (file, script) in FONTS {
        let data = std::fs::read(format!("{FONT_DIR}/{file}")).expect("font file");
        let fams = collection.register_fonts(fontique::Blob::new(Arc::new(data)), None);
        let ids: Vec<_> = fams.iter().map(|f| f.0).collect();
        if *script == "-" {
            continue;
        }
        if script.is_empty() {
            for id in ids {
                if !base.contains(&id) {
                    base.push(id);
                }
            }
        } else {
            let tag: [u8; 4] = script.as_bytes().try_into().unwrap();
            collection.append_fallbacks(
                fontique::FallbackKey::new(fontique::Script::from_bytes(tag), None),
                ids.into_iter(),
            );
        }
    }
    for g in [fontique::GenericFamily::SansSerif, fontique::GenericFamily::SystemUi] {
        collection.set_generic_families(g, base.clone().into_iter());
    }
    slint::fontique_012::set_shared_collection(collection).expect("set collection before platform init");
}

// ---------------------------------------------------------------- headless platform

pub struct HeadlessPlatform {
    pub windows: RefCell<Vec<Rc<MinimalSoftwareWindow>>>,
    start: std::time::Instant,
}

impl Platform for HeadlessPlatform {
    fn create_window_adapter(&self) -> Result<Rc<dyn WindowAdapter>, slint::PlatformError> {
        let w = MinimalSoftwareWindow::new(RepaintBufferType::ReusedBuffer);
        self.windows.borrow_mut().push(w.clone());
        Ok(w)
    }
    fn duration_since_start(&self) -> std::time::Duration {
        self.start.elapsed()
    }
}

/// Installs the headless software platform; returns a handle to the created windows.
pub fn install_headless() -> Rc<HeadlessPlatform> {
    let p = Rc::new(HeadlessPlatform { windows: RefCell::new(Vec::new()), start: std::time::Instant::now() });
    struct Fwd(Rc<HeadlessPlatform>);
    impl Platform for Fwd {
        fn create_window_adapter(&self) -> Result<Rc<dyn WindowAdapter>, slint::PlatformError> {
            self.0.create_window_adapter()
        }
        fn duration_since_start(&self) -> std::time::Duration {
            self.0.duration_since_start()
        }
    }
    slint::platform::set_platform(Box::new(Fwd(p.clone()))).unwrap();
    p
}

/// A reusable RGB target for one headless window.
pub struct Canvas {
    pub w: u32,
    pub h: u32,
    pub px: Vec<slint::platform::software_renderer::PremultipliedRgbaColor>,
}

impl Canvas {
    pub fn new(w: u32, h: u32) -> Self {
        Self { w, h, px: vec![Default::default(); (w * h) as usize] }
    }
    /// Renders if needed; returns true if a frame was drawn.
    pub fn draw(&mut self, win: &MinimalSoftwareWindow) -> bool {
        let w = self.w as usize;
        let px = &mut self.px;
        win.draw_if_needed(|r| {
            r.render(px, w);
        })
    }
    /// Forces a full repaint (marks the whole window dirty) and renders.
    pub fn draw_full(&mut self, win: &MinimalSoftwareWindow) {
        win.request_redraw();
        let w = self.w as usize;
        let px = &mut self.px;
        win.draw_if_needed(|r| {
            r.set_repaint_buffer_type(RepaintBufferType::NewBuffer);
            r.render(px, w);
            r.set_repaint_buffer_type(RepaintBufferType::ReusedBuffer);
        });
    }
    pub fn save_png(&self, path: &str) {
        let rgba: Vec<u8> = self
            .px
            .iter()
            .flat_map(|p| {
                // un-premultiply against opaque output; window backgrounds are opaque so alpha==255
                [p.red, p.green, p.blue, 255]
            })
            .collect();
        write_png(path, self.w, self.h, &rgba);
    }
}

#[allow(dead_code)]
fn _unused(_: Rgb565Pixel) {}

pub fn write_png(path: &str, w: u32, h: u32, rgba: &[u8]) {
    let f = std::fs::File::create(path).expect("create png");
    let mut enc = png::Encoder::new(std::io::BufWriter::new(f), w, h);
    enc.set_color(png::ColorType::Rgba);
    enc.set_depth(png::BitDepth::Eight);
    enc.write_header().unwrap().write_image_data(rgba).unwrap();
}

pub fn save_snapshot(buf: &SharedPixelBuffer<Rgba8Pixel>, path: &str) {
    write_png(path, buf.width(), buf.height(), buf.as_bytes());
}

pub fn size(w: u32, h: u32) -> PhysicalSize {
    PhysicalSize::new(w, h)
}

/// Current resident memory of this process in KiB.
/// Windows: working set from GetProcessMemoryInfo (what Task Manager calls "Memory
/// (private working set)" is smaller; this is the full working set, like `Get-Process`'s WS).
/// macOS/Linux: RSS via `ps`.
#[cfg(windows)]
pub fn rss_kib() -> u64 {
    win_mem().0
}
#[cfg(not(windows))]
pub fn rss_kib() -> u64 {
    let out = std::process::Command::new("ps")
        .args(["-o", "rss=", "-p", &std::process::id().to_string()])
        .output()
        .ok();
    out.and_then(|o| String::from_utf8_lossy(&o.stdout).trim().parse().ok()).unwrap_or(0)
}

/// Peak resident memory in KiB where the OS reports it cheaply (Windows: PeakWorkingSetSize).
/// Returns None elsewhere.
pub fn peak_rss_kib() -> Option<u64> {
    #[cfg(windows)]
    {
        Some(win_mem().1)
    }
    #[cfg(not(windows))]
    {
        None
    }
}

/// (working set KiB, peak working set KiB, private bytes KiB) of the current process.
#[cfg(windows)]
pub fn win_mem() -> (u64, u64, u64) {
    use windows_sys::Win32::System::ProcessStatus::{GetProcessMemoryInfo, PROCESS_MEMORY_COUNTERS};
    use windows_sys::Win32::System::Threading::GetCurrentProcess;
    let mut c: PROCESS_MEMORY_COUNTERS = unsafe { std::mem::zeroed() };
    let cb = std::mem::size_of::<PROCESS_MEMORY_COUNTERS>() as u32;
    c.cb = cb;
    // SAFETY: GetCurrentProcess returns a pseudo-handle that needs no closing; `c` is a
    // properly sized, writable PROCESS_MEMORY_COUNTERS.
    let ok = unsafe { GetProcessMemoryInfo(GetCurrentProcess(), &mut c, cb) };
    if ok == 0 {
        return (0, 0, 0);
    }
    ((c.WorkingSetSize / 1024) as u64, (c.PeakWorkingSetSize / 1024) as u64, (c.PagefileUsage / 1024) as u64)
}

/// One line for logs: "rss_kib=… [peak_kib=… private_kib=…]".
pub fn mem_line() -> String {
    #[cfg(windows)]
    {
        let (ws, peak, private) = win_mem();
        format!("rss_kib={ws} peak_working_set_kib={peak} private_kib={private} (GetProcessMemoryInfo)")
    }
    #[cfg(not(windows))]
    {
        format!("rss_kib={} (ps)", rss_kib())
    }
}

pub fn load_a1_strings() -> Vec<(String, String)> {
    include_str!("../data/a1_strings.tsv")
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| {
            let (a, b) = l.split_once('\t').unwrap();
            (a.to_string(), b.to_string())
        })
        .collect()
}

pub fn load_a1_arabic() -> Vec<(String, String)> {
    include_str!("../data/a1_arabic.tsv")
        .lines()
        .filter(|l| !l.trim().is_empty())
        .map(|l| {
            let (a, b) = l.split_once('\t').unwrap();
            (a.to_string(), b.to_string())
        })
        .collect()
}
