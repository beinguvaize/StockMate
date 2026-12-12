//! A3 – renderer selection and GPU-failure fallback.
//!
//!   a3_fallback default        let Slint pick (FemtoVG first, software if FemtoVG's factory fails)
//!   a3_fallback software       code path: BackendSelector::renderer_name("software")
//!   a3_fallback impossible-gl  ask for OpenGL 9.9, which no driver has, to simulate a GPU init failure
//!   a3_fallback app-fallback   the pattern the app would ship: try GPU, on error retry with software
//! The env var SLINT_BACKEND=winit-software also works with "default".
//! Prints which renderer actually drew: the software renderer refuses rendering notifiers.
use a_screens::*;
use slint::ComponentHandle;
use std::time::Duration;

fn renderer_kind(ui: &A1Window) -> &'static str {
    match ui.window().set_rendering_notifier(|_, _| {}) {
        Ok(()) => "GPU (FemtoVG/OpenGL)",
        Err(slint::SetRenderingNotifierError::Unsupported) => "software",
        Err(_) => "unknown",
    }
}

fn run() -> Result<String, slint::PlatformError> {
    let ui = A1Window::new()?;
    ui.set_lines(slint::ModelRc::new(slint::VecModel::from(vec![slint::SharedString::from("renderer probe ₹1,23,456.50 മലയാളം")])));
    ui.show()?;
    let w = ui.as_weak();
    let out = std::rc::Rc::new(std::cell::RefCell::new(String::new()));
    let o2 = out.clone();
    slint::Timer::single_shot(Duration::from_millis(600), move || {
        let ui = w.unwrap();
        let snap = ui.window().take_snapshot().map(|s| format!("{}x{}", s.width(), s.height())).unwrap_or_else(|e| format!("snapshot error: {e}"));
        *o2.borrow_mut() = format!("renderer={} snapshot={snap} {}", renderer_kind(&ui), mem_line());
        slint::quit_event_loop().unwrap();
    });
    slint::run_event_loop()?;
    let s = out.borrow().clone();
    Ok(s)
}

fn main() {
    install_bundled_fonts();
    let mode = std::env::args().nth(1).unwrap_or_else(|| "default".into());
    let sel = match mode.as_str() {
        "default" => Ok(()),
        "software" => slint::BackendSelector::new().renderer_name("software".into()).select(),
        "impossible-gl" => slint::BackendSelector::new().require_opengl_with_version(9, 9).select(),
        "app-fallback" => slint::BackendSelector::new().require_opengl_with_version(9, 9).select(),
        m => panic!("unknown mode {m}"),
    };
    println!("mode={mode} SLINT_BACKEND={:?} select={sel:?}", std::env::var("SLINT_BACKEND").ok());
    match run() {
        Ok(s) => println!("{s}"),
        Err(e) if mode == "app-fallback" => {
            // NOTE: Slint allows set_platform/select only once per process, so the in-process retry
            // is not possible; the app must relaunch itself with SLINT_BACKEND=winit-software.
            println!("GPU path failed: {e}; relaunching with SLINT_BACKEND=winit-software");
            let st = std::process::Command::new(std::env::current_exe().unwrap())
                .arg("default")
                .env("SLINT_BACKEND", "winit-software")
                .status()
                .unwrap();
            println!("child exit: {st}");
        }
        Err(e) => println!("FAILED: {e}"),
    }
}
