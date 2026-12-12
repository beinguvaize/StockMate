//! A2 – 50,000-row product table.
//!
//!   a2_table               on-screen window (renderer from SLINT_BACKEND, e.g. winit-software / winit-femtovg)
//!   a2_table --bench       headless software renderer at 1366x768, prints timings (JSON-ish lines)
//!   a2_table --idle N      on-screen, print RSS after N seconds idle, then exit (for A3)
use a_screens::*;
use slint::platform::{Key, PointerEventButton, WindowEvent};
use slint::{ComponentHandle, LogicalPosition, Model, ModelNotify, ModelRc, ModelTracker, SharedString, StandardListViewItem, VecModel};
use std::cell::RefCell;
use std::rc::Rc;
use std::time::{Duration, Instant};

#[derive(Clone)]
struct Product {
    name: SharedString,
    name_lc: String,
    code: SharedString,
    price_paise: i64,
    price: SharedString,
    stock: i32,
    stock_s: SharedString,
}

/// Indian digit grouping: 1,23,456.50
fn inr(paise: i64) -> String {
    let rupees = paise / 100;
    let p = paise % 100;
    let s = rupees.to_string();
    let grouped = if s.len() <= 3 {
        s
    } else {
        let (head, tail) = s.split_at(s.len() - 3);
        let mut parts = Vec::new();
        let hb = head.as_bytes();
        let mut i = hb.len();
        while i > 0 {
            let start = i.saturating_sub(2);
            parts.push(&head[start..i]);
            i = start;
        }
        parts.reverse();
        format!("{},{}", parts.join(","), tail)
    };
    format!("{grouped}.{p:02}")
}

fn generate(n: usize) -> Vec<Product> {
    let brands = ["Aashirvaad", "Tata", "Fortune", "Saffola", "Parle", "Britannia", "Amul", "Nirapara", "Double Horse", "Eastern", "Everest", "MDH", "Haldiram's", "Patanjali", "Dabur", "Brahmins"];
    let items = ["Atta", "Salt", "Sunflower Oil", "Basmati Rice", "Biscuit", "Butter", "Matta Rice", "Puttu Podi", "Chilli Powder", "Garam Masala", "Bhujia", "Honey", "Coconut Oil", "Sambar Powder", "Toor Dal", "Sugar"];
    let indic = ["വെളിച്ചെണ്ണ", "മട്ട അരി", "बासमती चावल", "बिस्कुट", "தேங்காய் எண்ணெய்", "பொன்னி அரிசி", "శ్రీ బియ్యం", "ಅಕ್ಕಿ", "সরিষার তেল", "સિંગતેલ", "ചന്ദ്രൻ പുട്ടുപൊടി", "क्षीर सागर"];
    let sizes = ["100 g", "200 g", "500 g", "1 kg", "5 kg", "1 L", "500 ml", "Pack of 12"];
    // tiny deterministic LCG
    let mut s: u64 = 0x9E3779B97F4A7C15;
    let mut rnd = move || {
        s = s.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
        (s >> 33) as usize
    };
    (0..n)
        .map(|i| {
            let name = if i % 10 == 3 {
                format!("{} {} {}", indic[rnd() % indic.len()], brands[rnd() % brands.len()], sizes[rnd() % sizes.len()])
            } else {
                format!("{} {} {}", brands[rnd() % brands.len()], items[rnd() % items.len()], sizes[rnd() % sizes.len()])
            };
            let price_paise = (rnd() % 250_000_00) as i64 + 500;
            let stock = (rnd() % 2000) as i32 - 50;
            Product {
                name_lc: name.to_lowercase(),
                name: name.into(),
                code: format!("P{:06}", i + 1).into(),
                price_paise,
                price: inr(price_paise).into(),
                stock,
                stock_s: stock.to_string().into(),
            }
        })
        .collect()
}

/// Lazy table model: rows are built on demand from an index vector, so only the rows the
/// ListView actually instantiates (visible ones) ever become Slint values.
struct ProductTable {
    data: Rc<Vec<Product>>,
    view: RefCell<Vec<u32>>,
    notify: ModelNotify,
}

impl Model for ProductTable {
    type Data = ModelRc<StandardListViewItem>;
    fn row_count(&self) -> usize {
        self.view.borrow().len()
    }
    fn row_data(&self, row: usize) -> Option<Self::Data> {
        let idx = *self.view.borrow().get(row)? as usize;
        let p = &self.data[idx];
        let cells: [StandardListViewItem; 4] = [
            StandardListViewItem::from(p.name.clone()),
            StandardListViewItem::from(p.code.clone()),
            StandardListViewItem::from(p.price.clone()),
            StandardListViewItem::from(p.stock_s.clone()),
        ];
        Some(ModelRc::new(VecModel::from(cells.to_vec())))
    }
    fn model_tracker(&self) -> &dyn ModelTracker {
        &self.notify
    }
}

#[derive(Default, Clone, Copy)]
struct SortState {
    col: i32,
    asc: bool,
}

struct App {
    table: Rc<ProductTable>,
    filter: RefCell<String>,
    sort: RefCell<Option<SortState>>,
}

impl App {
    fn rebuild(&self) {
        let f = self.filter.borrow().to_lowercase();
        let data = &self.table.data;
        let mut v: Vec<u32> = if f.is_empty() {
            (0..data.len() as u32).collect()
        } else {
            (0..data.len() as u32)
                .filter(|&i| {
                    let p = &data[i as usize];
                    p.name_lc.contains(&f) || p.code.to_lowercase().contains(&f)
                })
                .collect()
        };
        if let Some(s) = *self.sort.borrow() {
            match s.col {
                0 => v.sort_by(|a, b| data[*a as usize].name.cmp(&data[*b as usize].name)),
                1 => v.sort_by(|a, b| data[*a as usize].code.cmp(&data[*b as usize].code)),
                2 => v.sort_by_key(|a| data[*a as usize].price_paise),
                _ => v.sort_by_key(|a| data[*a as usize].stock),
            }
            if !s.asc {
                v.reverse();
            }
        }
        *self.table.view.borrow_mut() = v;
        self.table.notify.reset();
    }
}

fn setup(ui: &A2Window) -> Rc<App> {
    let data = Rc::new(generate(50_000));
    let table = Rc::new(ProductTable { data, view: RefCell::new(Vec::new()), notify: ModelNotify::default() });
    let app = Rc::new(App { table: table.clone(), filter: RefCell::new(String::new()), sort: RefCell::new(None) });
    app.rebuild();
    ui.set_rows(ModelRc::from(table.clone() as Rc<dyn Model<Data = ModelRc<StandardListViewItem>>>));
    let status = |ui: &A2Window, app: &App| ui.set_status(format!("{} of {} products", app.table.row_count(), app.table.data.len()).into());
    status(ui, &app);
    {
        let (app, w) = (app.clone(), ui.as_weak());
        ui.on_filter_edited(move |t| {
            *app.filter.borrow_mut() = t.to_string();
            app.rebuild();
            let ui = w.unwrap();
            ui.set_current_row(if app.table.row_count() > 0 { 0 } else { -1 });
            ui.set_viewport_y(0.0);
            status(&ui, &app);
        });
    }
    for asc in [true, false] {
        let (app, w) = (app.clone(), ui.as_weak());
        let f = move |c: i32| {
            *app.sort.borrow_mut() = Some(SortState { col: c, asc });
            app.rebuild();
            let ui = w.unwrap();
            ui.set_viewport_y(0.0);
            ui.set_current_row(0);
        };
        if asc { ui.on_sort_ascending(f) } else { ui.on_sort_descending(f) }
    }
    ui.set_current_row(0);
    app
}

fn main() {
    let t0 = Instant::now();
    install_bundled_fonts();
    let mode = std::env::args().nth(1).unwrap_or_default();
    match mode.as_str() {
        "--bench" => bench(t0),
        "--idle" => {
            let secs: u64 = std::env::args().nth(2).and_then(|s| s.parse().ok()).unwrap_or(5);
            let ui = A2Window::new().unwrap();
            let _app = setup(&ui);
            ui.window().set_size(slint::LogicalSize::new(1366.0, 768.0));
            slint::Timer::single_shot(Duration::from_secs(secs), || {
                println!("idle_rss_kib={}", rss_kib());
                slint::quit_event_loop().unwrap();
            });
            ui.run().unwrap();
        }
        _ => {
            let ui = A2Window::new().unwrap();
            let _app = setup(&ui);
            ui.window().set_size(slint::LogicalSize::new(1366.0, 768.0));
            // time to first paint in the real window: the timer fires on the first loop turn after show
            slint::Timer::single_shot(Duration::ZERO, move || eprintln!("on-screen first loop turn after start: {:?}", t0.elapsed()));
            // A2_AUTOSCROLL=1: scroll one row every 4 ms for 10 s (pair with SLINT_DEBUG_PERFORMANCE=console)
            let _t = slint::Timer::default();
            if std::env::var("A2_AUTOSCROLL").is_ok() {
                let w = ui.as_weak();
                let start = Instant::now();
                _t.start(slint::TimerMode::Repeated, Duration::from_millis(4), move || {
                    let ui = w.unwrap();
                    ui.set_viewport_y(ui.get_viewport_y() - 33.0);
                    if start.elapsed() > Duration::from_secs(10) {
                        println!("autoscroll done, viewport_y={} rss_kib={}", ui.get_viewport_y(), rss_kib());
                        slint::quit_event_loop().unwrap();
                    }
                });
            }
            ui.run().unwrap();
        }
    }
}

fn ms(d: Duration) -> f64 {
    d.as_secs_f64() * 1000.0
}
fn stats(v: &mut Vec<f64>) -> (f64, f64, f64) {
    v.sort_by(|a, b| a.partial_cmp(b).unwrap());
    let med = v[v.len() / 2];
    let p95 = v[(v.len() as f64 * 0.95) as usize];
    (med, p95, *v.last().unwrap())
}

fn bench(t0: Instant) {
    let p = install_headless();
    let ui = A2Window::new().unwrap();
    let app = setup(&ui);
    let t_data = t0.elapsed();
    let win = p.windows.borrow()[0].clone();
    let (w, h) = (1366u32, 768u32);
    win.set_size(size(w, h));
    ui.show().unwrap();
    let mut c = Canvas::new(w, h);
    c.draw(&win);
    let ttfp = t0.elapsed();
    println!("first_paint_ms={:.1} (data generated+model set at {:.1} ms, 50,000 rows)", ms(ttfp), ms(t_data));
    c.save_png(&format!("{EVIDENCE_DIR}/a2_first_paint_sw.png"));
    let frame = |c: &mut Canvas| -> f64 {
        slint::platform::update_timers_and_animations();
        let t = Instant::now();
        c.draw(&win);
        ms(t.elapsed())
    };
    let ui_w = ui.as_weak();
    let type_key = |s: &str| {
        win.dispatch_event(WindowEvent::KeyPressed { text: s.into() });
        win.dispatch_event(WindowEvent::KeyReleased { text: s.into() });
    };

    // --- scrolling: mouse wheel, 3 rows (~3*row height) per tick, 300 frames
    let mut fr = Vec::new();
    win.dispatch_event(WindowEvent::PointerMoved { position: LogicalPosition::new(600.0, 400.0) });
    for _ in 0..300 {
        win.dispatch_event(WindowEvent::PointerScrolled { position: LogicalPosition::new(600.0, 400.0), delta_x: 0.0, delta_y: -96.0 });
        // let the scroll animation (if any) settle into this frame
        fr.push(frame(&mut c));
    }
    let (m, p95, worst) = stats(&mut fr);
    println!("scroll_wheel_frame_ms median={m:.2} p95={p95:.2} worst={worst:.2} (300 frames, viewport_y={:.0})", ui.get_viewport_y());
    c.save_png(&format!("{EVIDENCE_DIR}/a2_after_scroll_sw.png"));

    // --- also measure a "kinetic" scroll: many small deltas
    let mut fr = Vec::new();
    for _ in 0..300 {
        win.dispatch_event(WindowEvent::PointerScrolled { position: LogicalPosition::new(600.0, 400.0), delta_x: 0.0, delta_y: 12.0 });
        fr.push(frame(&mut c));
    }
    let (m, p95, worst) = stats(&mut fr);
    println!("scroll_smallstep_frame_ms median={m:.2} p95={p95:.2} worst={worst:.2} (300 frames of 12px)");

    // --- keyboard: click a row to focus the table, then Down x50, PageDown x50, Ctrl+End, Ctrl+Home
    ui.invoke_page(0);
    win.dispatch_event(WindowEvent::PointerPressed { position: LogicalPosition::new(300.0, 140.0), button: PointerEventButton::Left });
    win.dispatch_event(WindowEvent::PointerReleased { position: LogicalPosition::new(300.0, 140.0), button: PointerEventButton::Left });
    frame(&mut c);
    let start_row = ui.get_current_row();
    let mut fr = Vec::new();
    for _ in 0..50 {
        type_key(&SharedString::from(Key::DownArrow));
        fr.push(frame(&mut c));
    }
    let after_down = ui.get_current_row();
    for _ in 0..50 {
        type_key(&SharedString::from(Key::PageDown));
        fr.push(frame(&mut c));
    }
    let after_pgdn = ui.get_current_row();
    let (m, p95, worst) = stats(&mut fr);
    println!("keyboard_frame_ms median={m:.2} p95={p95:.2} worst={worst:.2}; row {start_row} -> Down x50 -> {after_down} -> PageDown x50 -> {after_pgdn}");
    c.save_png(&format!("{EVIDENCE_DIR}/a2_keyboard_sw.png"));

    // --- sort each column asc + desc (Rust sort + model reset + frame)
    for col in 0..4 {
        for asc in [true, false] {
            let t = Instant::now();
            if asc { ui.invoke_sort_ascending(col) } else { ui.invoke_sort_descending(col) }
            let t_sort = t.elapsed();
            let f = frame(&mut c);
            println!("sort col={col} asc={asc}: model {:.1} ms + frame {:.1} ms = {:.1} ms", ms(t_sort), f, ms(t.elapsed()));
        }
    }
    c.save_png(&format!("{EVIDENCE_DIR}/a2_sorted_sw.png"));
    ui.invoke_sort_ascending(0);
    frame(&mut c);

    // --- filter as you type: per keystroke = callback (filter 50k + sort) + frame
    let ui2 = ui_w.unwrap();
    for word in ["basmati", "അരി", "p0123"] {
        ui2.set_filter_text("".into());
        ui2.invoke_filter_edited("".into());
        frame(&mut c);
        let mut acc = String::new();
        let mut lat = Vec::new();
        for ch in word.chars() {
            acc.push(ch);
            let t = Instant::now();
            ui2.set_filter_text(acc.clone().into());
            ui2.invoke_filter_edited(acc.clone().into());
            frame(&mut c);
            lat.push(ms(t.elapsed()));
        }
        let rows = app.table.row_count();
        let lats: Vec<String> = lat.iter().map(|x| format!("{x:.1}")).collect();
        let worst = lat.iter().cloned().fold(0.0, f64::max);
        println!("filter '{word}' per-keystroke ms [{}] worst={worst:.1} -> {rows} rows", lats.join(", "));
    }
    c.save_png(&format!("{EVIDENCE_DIR}/a2_filtered_sw.png"));
    // filter typed through real key events into the LineEdit (focus it first)
    ui2.set_filter_text("".into());
    ui2.invoke_filter_edited("".into());
    win.dispatch_event(WindowEvent::PointerPressed { position: LogicalPosition::new(200.0, 24.0), button: PointerEventButton::Left });
    win.dispatch_event(WindowEvent::PointerReleased { position: LogicalPosition::new(200.0, 24.0), button: PointerEventButton::Left });
    frame(&mut c);
    let mut lat = Vec::new();
    for ch in "tata".chars() {
        let t = Instant::now();
        type_key(&ch.to_string());
        frame(&mut c);
        lat.push(ms(t.elapsed()));
    }
    println!("filter via key events into LineEdit 'tata' ms {:?} -> {} rows, field='{}'", lat.iter().map(|x| (x * 10.0).round() / 10.0).collect::<Vec<_>>(), app.table.row_count(), ui2.get_filter_text());
    // --- worst case: full-window repaint (no partial rendering), 50 frames
    let mut fr = Vec::new();
    for _ in 0..50 {
        let t = Instant::now();
        c.draw_full(&win);
        fr.push(ms(t.elapsed()));
    }
    let (m, p95, worst) = stats(&mut fr);
    println!("full_repaint_1366x768_ms median={m:.2} p95={p95:.2} worst={worst:.2}");
    println!("rss_kib={}", rss_kib());
}
