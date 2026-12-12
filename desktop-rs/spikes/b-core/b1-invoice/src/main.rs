//! B1: A4 GST tax invoice -> PDF + PNG with Typst as a library.
//!
//!   b1-invoice <out_dir>            render invoice.pdf / invoice.png / expected_strings.txt
//!   b1-invoice --shape <out.json>   dump Typst's glyph ids for the hard clusters

mod money;
mod world;

use std::time::Instant;

use money::{amount_in_words, div_round, inr};
use serde_json::json;
use typst::layout::{Frame, FrameItem};
use typst_layout::PagedDocument;
use world::MemWorld;

pub const HARD_STRINGS: &[(&str, &str)] = &[
    ("ml", "ന്റ"), ("ml", "ക്ഷ"), ("ml", "ള്ള"), ("ml", "ൺ"), ("ml", "ൻ"), ("ml", "ർ"), ("ml", "ൽ"), ("ml", "ൾ"),
    ("ml", "എന്റെ കട"), ("ml", "ക്ഷീരസാഗർ നെയ്യ്"), ("ml", "വെള്ളം കുപ്പി"), ("ml", "കൺമഷി"),
    ("ml", "പൂവൻപഴം"), ("ml", "നൂൽ"), ("ml", "പയറുകൾ"), ("ml", "ശ്രീ കൃഷ്ണൻ സ്റ്റോഴ്സ്"),
    ("hi", "क्ष"), ("hi", "त्र"), ("hi", "र्क"), ("hi", "कि"), ("hi", "श्री"),
    ("hi", "श्री गणेश क्षीर बासमती चावल"), ("hi", "त्रिफला चूर्ण"), ("hi", "अर्क गुलाब जल"), ("hi", "किशमिश"),
    ("hi", "श्री त्रिवेणी ट्रेडर्स"),
    ("ta", "கொ"), ("ta", "கை"), ("ta", "ஸ்ரீ"),
    ("ta", "ஸ்ரீ ஆண்டாள் கொத்தமல்லி தூள்"), ("ta", "கைத்தறி துண்டு"),
];

struct Line { name: &'static str, hsn: &'static str, qty_milli: i64, unit: &'static str, rate_paise: i64, gst: i64 }

fn lines() -> Vec<Line> {
    vec![
        Line { name: "വെള്ളം കുപ്പി 1L (Water bottle)", hsn: "2201", qty_milli: 24_000, unit: "pc", rate_paise: 2000, gst: 18 },
        Line { name: "ക്ഷീരസാഗർ നെയ്യ് 500ml (Ghee)", hsn: "0405", qty_milli: 2_000, unit: "pc", rate_paise: 32500, gst: 12 },
        Line { name: "പൂവൻപഴം (Banana)", hsn: "0803", qty_milli: 3_500, unit: "kg", rate_paise: 6000, gst: 0 },
        Line { name: "കൺമഷി (Kajal)", hsn: "3304", qty_milli: 5_000, unit: "pc", rate_paise: 4500, gst: 18 },
        Line { name: "എന്റെ നൂൽ (Cotton thread)", hsn: "5204", qty_milli: 10_000, unit: "pc", rate_paise: 1500, gst: 5 },
        Line { name: "പയറുകൾ (Pulses)", hsn: "0713", qty_milli: 2_000, unit: "kg", rate_paise: 14000, gst: 5 },
        Line { name: "श्री गणेश क्षीर बासमती चावल 5kg", hsn: "1006", qty_milli: 1_000, unit: "bag", rate_paise: 54000, gst: 5 },
        Line { name: "त्रिफला चूर्ण, अर्क गुलाब जल, किशमिश", hsn: "2008", qty_milli: 2_000, unit: "pc", rate_paise: 12000, gst: 12 },
        Line { name: "ஸ்ரீ ஆண்டாள் கொத்தமல்லி தூள் (Coriander)", hsn: "0909", qty_milli: 4_000, unit: "pc", rate_paise: 4000, gst: 5 },
        Line { name: "கைத்தறி துண்டு (Handloom towel)", hsn: "6302", qty_milli: 2_000, unit: "pc", rate_paise: 18000, gst: 5 },
    ]
}

fn qty_str(milli: i64, unit: &str) -> String {
    if milli % 1000 == 0 { format!("{} {}", milli / 1000, unit) } else { format!("{}.{} {}", milli / 1000, format!("{:03}", milli % 1000).trim_end_matches('0'), unit) }
}

fn build_data() -> (serde_json::Value, Vec<String>, i64, String) {
    let mut out = vec![];
    let mut hsn: std::collections::BTreeMap<(&str, i64), (i64, i64, i64)> = Default::default();
    let (mut t_tax, mut t_c, mut t_s) = (0i64, 0i64, 0i64);
    let mut expect: Vec<String> = vec![];
    for l in lines() {
        let taxable = div_round(l.qty_milli as i128 * l.rate_paise as i128, 1000) as i64;
        let half = div_round(taxable as i128 * l.gst as i128, 200) as i64;
        let (c, s) = (half, half);
        t_tax += taxable; t_c += c; t_s += s;
        let e = hsn.entry((l.hsn, l.gst)).or_default();
        e.0 += taxable; e.1 += c; e.2 += s;
        expect.push(l.name.to_string());
        out.push(json!({
            "name": l.name, "hsn": l.hsn, "qty": qty_str(l.qty_milli, l.unit), "rate": inr(l.rate_paise),
            "taxable": inr(taxable), "gst_rate": format!("{}%", l.gst), "cgst": inr(c), "sgst": inr(s),
            "amount": inr(taxable + c + s),
        }));
    }
    let raw = t_tax + t_c + t_s;
    let grand = div_round(raw as i128, 100) as i64 * 100;
    let words = amount_in_words(grand);
    let hsn_rows: Vec<_> = hsn.iter().map(|((h, r), (t, c, s))| json!({
        "hsn": h, "rate": format!("{}%", r), "taxable": inr(*t), "cgst": inr(*c), "sgst": inr(*s), "tax": inr(c + s)
    })).collect();
    let seller_name = "എന്റെ കട സൂപ്പർമാർക്കറ്റ്";
    let buyer = "ശ്രീ കൃഷ്ണൻ സ്റ്റോഴ്സ്";
    let ship = "श्री त्रिवेणी ट्रेडर्स / ஸ்ரீ கைலாஷ் டிரேடர்ஸ்";
    for s in [seller_name, buyer, ship, words.as_str()] { expect.push(s.to_string()); }
    expect.push(inr(grand));
    let upi = format!("upi://pay?pa=entekada@okaxis&pn=Ente%20Kada&am={}.{:02}&cu=INR&tn=INV-2026-00421", grand / 100, grand % 100);
    let data = json!({
        "number": "INV/2026-27/00421", "date": "12 Dec 2026", "place_of_supply": "32 - Kerala",
        "seller": { "name": seller_name, "name_en": "Ente Kada Supermarket",
            "address": "Near Mananchira, Kozhikode, Kerala 673001", "gstin": "32AAACK1234L1Z5",
            "state": "Kerala", "state_code": "32", "phone": "+91 98470 12345", "upi": "entekada@okaxis",
            "bank": "Federal Bank, A/c 1234 5678 9012, IFSC FDRL0001234" },
        "buyer": { "name": buyer, "address": "Palayam Road, Kozhikode, Kerala 673002",
            "gstin": "32ABCDE1234F1Z5", "state": "Kerala", "state_code": "32" },
        "ship_to": { "name": ship, "address": "Godown 4, Big Bazaar Rd, Kozhikode 673001" },
        "lines": out, "hsn": hsn_rows,
        "taxable": inr(t_tax), "cgst": inr(t_c), "sgst": inr(t_s), "round_off": inr(grand - raw),
        "grand_total": inr(grand), "words": words,
        "footer": "Goods once sold will not be taken back. Subject to Kozhikode jurisdiction. This is a computer generated invoice. (Spike B1 - sample data, not a real business.)"
    });
    (data, expect, grand, upi)
}

fn qr_svg(payload: &str) -> Vec<u8> {
    use qrcode::{EcLevel, QrCode, render::svg};
    let code = QrCode::with_error_correction_level(payload, EcLevel::M).unwrap();
    code.render::<svg::Color>().min_dimensions(200, 200).quiet_zone(true).build().into_bytes()
}

pub fn compile(src: String, files: Vec<(&str, Vec<u8>)>) -> PagedDocument {
    let world = MemWorld::new(src, files);
    let res = typst::compile::<PagedDocument>(&world);
    for w in &res.warnings { eprintln!("typst warning: {}", w.message); }
    match res.output {
        Ok(doc) => doc,
        Err(errs) => {
            for e in errs.iter() { eprintln!("typst error: {} {:?}", e.message, e.hints); }
            panic!("compile failed");
        }
    }
}

fn walk<'a>(f: &'a Frame, out: &mut Vec<(String, String, Vec<u16>)>) {
    for (_, it) in f.items() {
        match it {
            FrameItem::Group(g) => walk(&g.frame, out),
            FrameItem::Text(t) => out.push((t.font.font().info().family.clone(), t.text.to_string(), t.glyphs.iter().map(|g| g.id).collect())),
            _ => {}
        }
    }
}

fn shape_dump(path: &str) {
    let mut src = String::from("#set page(width: 400mm, height: auto, margin: 5mm)\n#set text(font: (\"Inter\", \"Noto Sans Malayalam\", \"Noto Sans Devanagari\", \"Noto Sans Tamil\", \"Noto Sans\"), size: 12pt)\n");
    for (_, s) in HARD_STRINGS { src.push_str(&format!("{}\n\n", s)); }
    let doc = compile(src, vec![]);
    let mut items = vec![];
    for p in doc.pages() { walk(&p.frame, &mut items); }
    // One paragraph per string; group text items by matching back to strings in order.
    let mut res = vec![];
    let mut idx = 0;
    for (lang, s) in HARD_STRINGS {
        let mut acc_text = String::new();
        let mut glyphs: Vec<serde_json::Value> = vec![];
        while idx < items.len() && acc_text.replace(' ', "") != s.replace(' ', "") {
            let (fam, txt, g) = &items[idx];
            acc_text.push_str(txt);
            glyphs.push(json!({"font": fam, "text": txt, "gids": g}));
            idx += 1;
        }
        res.push(json!({"lang": lang, "text": s, "runs": glyphs}));
    }
    std::fs::write(path, serde_json::to_string_pretty(&res).unwrap()).unwrap();
    println!("wrote {path} ({} strings)", res.len());
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(|s| s.as_str()) == Some("--shape") {
        return shape_dump(&args[2]);
    }
    let out = std::path::PathBuf::from(args.get(1).cloned().unwrap_or_else(|| "../evidence".into()));
    let (data, expect, grand, upi) = build_data();
    let src = include_str!("invoice.typ").to_string();
    let t0 = Instant::now();
    let files = vec![("/data.json", serde_json::to_vec(&data).unwrap()), ("/qr.svg", qr_svg(&upi))];
    let doc = compile(src.clone(), files.clone());
    let t_compile = t0.elapsed();
    let t1 = Instant::now();
    let pdf = typst_pdf::pdf(&doc, &typst_pdf::PdfOptions::default()).expect("pdf");
    let t_pdf = t1.elapsed();
    let t2 = Instant::now();
    let pix = typst_render::render(&doc.pages()[0], &typst_render::RenderOptions { pixel_per_pt: typst::utils::Scalar::new(150.0 / 72.0), render_bleed: false });
    let png = pix.encode_png().unwrap();
    let t_png = t2.elapsed();
    // Warm second run: the cost a running app pays per invoice (comemo caches fonts/layout of the static parts).
    let t3 = Instant::now();
    let doc2 = compile(src, files);
    let _ = typst_pdf::pdf(&doc2, &typst_pdf::PdfOptions::default()).unwrap();
    let t_warm = t3.elapsed();
    std::fs::create_dir_all(&out).unwrap();
    std::fs::write(out.join("b1_invoice.pdf"), &pdf).unwrap();
    std::fs::write(out.join("b1_invoice.png"), &png).unwrap();
    std::fs::write(out.join("b1_expected_strings.txt"), expect.join("\n")).unwrap();
    std::fs::write(out.join("b1_upi_payload.txt"), &upi).unwrap();
    let report = format!(
        "pages={} grand_total_paise={grand}\ncold compile={:?} pdf_export={:?} png_render(150dpi)={:?} warm compile+pdf={:?}\npdf_bytes={} png_bytes={}\n",
        doc.pages().len(), t_compile, t_pdf, t_png, t_warm, pdf.len(), png.len());
    print!("{report}");
    std::fs::write(out.join("b1_timing.txt"), report).unwrap();
}
