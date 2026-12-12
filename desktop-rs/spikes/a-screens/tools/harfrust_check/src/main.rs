use harfrust::*;
fn main() {
    let dir = "desktop-rs/spikes/a-screens/fonts/";
    for (f, texts) in [("NotoSansBengali-Regular.ttf", vec!["শ্রী", "ত্র", "ক্ষ", "র্ক", "ন্দ্র"]), ("NotoSansDevanagari-Regular.ttf", vec!["श्री", "त्र"])] {
        let data = std::fs::read(format!("{dir}{f}")).unwrap();
        let font = Font::new(data, 0).unwrap();
        let shaper = ShaperFont::new(&font);
        for t in texts {
            let mut b = Buffer::new();
            b.push_str(t);
            b.guess_segment_properties();
            shape(&shaper, &mut b, ShapeOptions::default()).unwrap();
            let ids: Vec<u32> = b.glyph_infos().iter().map(|i| i.glyph_id).collect();
            println!("0.16.2 {f:32} {t:6} glyphs={ids:?}");
        }
    }
}
