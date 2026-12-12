//! B2: thermal receipt bytes (80 mm and 58 mm), decoded back to a dump + PNG preview.
mod decode;
mod receipt;
mod render;
pub mod transport;

use receipt::{Mode, P58, P80};

fn main() {
    let out = std::path::PathBuf::from(std::env::args().nth(1).unwrap_or_else(|| "../evidence".into()));
    std::fs::create_dir_all(&out).unwrap();
    let mut rep = String::from("paper  mode       bytes  raster_rows  text_lines  paper_mm  est. print time by link (paper speed 200 mm/s)\n");
    let mut failures = vec![];
    for paper in [P80, P58] {
        for mode in [Mode::Hybrid, Mode::Raster, Mode::NaiveText] {
            let tag = format!("b2_{}_{:?}", paper.name, mode).to_lowercase();
            let t = std::time::Instant::now();
            let built = receipt::build(&paper, mode, &out.join(format!("{tag}.bin")));
            let build_time = t.elapsed();
            let d = decode::decode(&built.bytes, paper.dots);
            std::fs::write(out.join(format!("{tag}_dump.txt")), d.dump.join("\n")).unwrap();
            std::fs::write(out.join(format!("{tag}_preview.png")), d.paper.to_png()).unwrap();
            // Paper length from the preview (1 dot = 0.125 mm at 203 dpi).
            let mm = d.paper.h as f64 * 0.125;
            let mech = mm / 200.0;
            let est = |bps: f64| (built.bytes.len() as f64 / bps).max(mech);
            rep.push_str(&format!("{:<6} {:<10} {:>6}  {:>11}  {:>10}  {:>8.0}  USB/LAN {:.2}s | BT-SPP 20KB/s {:.2}s | serial 115200 {:.2}s | serial 9600 {:.1}s   (built in {:?})\n",
                paper.name, format!("{mode:?}"), built.bytes.len(), built.raster_rows, built.text_lines, mm,
                est(1_000_000.0), est(20_000.0), est(11_520.0), est(960.0), build_time));
            if d.unknown != 0 { failures.push(format!("{tag}: {} unknown commands", d.unknown)); }
            if !d.cut { failures.push(format!("{tag}: no cut")); }
            if !d.drawer { failures.push(format!("{tag}: no drawer kick")); }
            if !d.qr_data.as_deref().unwrap_or("").starts_with("upi://pay?pa=entekada@okaxis") { failures.push(format!("{tag}: QR data wrong {:?}", d.qr_data)); }
            if d.barcode.as_deref() != Some("8901000042132") { failures.push(format!("{tag}: barcode {:?}", d.barcode)); }
            if mode != Mode::NaiveText && d.non_ascii_text_bytes != 0 { failures.push(format!("{tag}: {} non-ASCII bytes in text mode", d.non_ascii_text_bytes)); }
            if mode == Mode::NaiveText { rep.push_str(&format!("       ^ naive text mode sent {} non-ASCII bytes (UTF-8 Indian script) the printer prints as code-page garbage\n", d.non_ascii_text_bytes)); }
        }
    }
    // Shaping check: rustybuzz glyph ids vs CoreText (from B1 evidence), same font files, per word.
    let ct: serde_json::Value = serde_json::from_str(&std::fs::read_to_string(out.join("b1_coretext_glyphs.json")).unwrap()).unwrap();
    let (mut ok, mut n) = (0, 0);
    for e in ct.as_array().unwrap() {
        let text = e["text"].as_str().unwrap();
        let want: Vec<u16> = e["gids"].as_array().unwrap().iter().map(|v| v.as_u64().unwrap() as u16).collect();
        let got: Vec<u16> = text.split(' ').flat_map(|w| render::shape_ids(w).into_iter().flat_map(|s| s.gids)).collect();
        n += 1;
        if got == want { ok += 1 } else { failures.push(format!("shaping differs for {text}: {got:?} vs {want:?}")); }
    }
    rep.push_str(&format!("\nraster shaping (rustybuzz) vs CoreText glyph ids: {ok}/{n} strings identical\n"));
    rep.push_str(&format!("checks: {}\n", if failures.is_empty() { "PASS (no unknown commands, cut + drawer kick + UPI QR + EAN-13 decoded in every stream)".to_string() } else { failures.join("\n") }));
    print!("{rep}");
    std::fs::write(out.join("b2_report.txt"), &rep).unwrap();
    if !failures.is_empty() { std::process::exit(1); }
}
