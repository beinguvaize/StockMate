//! A small ESC/POS decoder written for this spike: turns a byte stream back into a
//! human-readable dump and a simulated paper PNG (text mode drawn with a Latin font,
//! raster images blitted 1:1, QR and EAN-13 re-drawn from their data).
//! Unknown commands are reported, never skipped silently.

use crate::render::{self, Align, Bitmap};

pub struct Decoded {
    pub dump: Vec<String>,
    pub paper: Bitmap,
    pub unknown: usize,
    pub cut: bool,
    pub drawer: bool,
    pub qr_data: Option<String>,
    pub barcode: Option<String>,
    pub non_ascii_text_bytes: usize,
}

fn ean13_bits(d12: &str) -> (String, Vec<bool>) {
    let d: Vec<u32> = d12.chars().map(|c| c.to_digit(10).unwrap()).collect();
    let s: u32 = d.iter().enumerate().map(|(i, v)| if i % 2 == 0 { *v } else { 3 * v }).sum();
    let check = (10 - s % 10) % 10;
    let mut all = d.clone(); all.push(check);
    const L: [&str; 10] = ["0001101","0011001","0010011","0111101","0100011","0110001","0101111","0111011","0110111","0001011"];
    const G: [&str; 10] = ["0100111","0110011","0011011","0100001","0011101","0111001","0000101","0010001","0001001","0010111"];
    const R: [&str; 10] = ["1110010","1100110","1101100","1000010","1011100","1001110","1010000","1000100","1001000","1110100"];
    const PAR: [&str; 10] = ["LLLLLL","LLGLGG","LLGGLG","LLGGGL","LGLLGG","LGGLLG","LGGGLL","LGLGLG","LGLGGL","LGGLGL"];
    let mut bits = String::from("101");
    for i in 0..6 { let dg = all[i + 1] as usize; bits += if PAR[all[0] as usize].as_bytes()[i] == b'L' { L[dg] } else { G[dg] }; }
    bits += "01010";
    for i in 7..13 { bits += R[all[i] as usize]; }
    bits += "101";
    (all.iter().map(|v| char::from_digit(*v, 10).unwrap()).collect(), bits.chars().map(|c| c == '1').collect())
}

pub fn decode(b: &[u8], width: usize) -> Decoded {
    let mut dump = vec![];
    let mut strips: Vec<Bitmap> = vec![];
    let (mut align, mut bold, mut big) = (Align::Left, false, false);
    let mut text = Vec::<u8>::new();
    let mut d = Decoded { dump: vec![], paper: Bitmap::new(width, 1), unknown: 0, cut: false, drawer: false, qr_data: None, barcode: None, non_ascii_text_bytes: 0 };
    let (mut qr_size, mut pending_qr): (usize, Option<String>) = (6, None);
    let mut i = 0;
    let flush = |text: &mut Vec<u8>, strips: &mut Vec<Bitmap>, dump: &mut Vec<String>, align: Align, bold: bool, big: bool, nonascii: &mut usize| {
        // Printer text mode: one byte = one character of the active code page (PC437 here).
        let shown: String = text.iter().map(|&c| if (0x20..0x7f).contains(&c) { c as char } else { *nonascii += 1; '\u{FFFD}' }).collect();
        dump.push(format!("TEXT {:?}{}{} \"{}\"", align as u8, if bold { " bold" } else { "" }, if big { " 2x" } else { "" }, shown));
        // Monospace like the printer's Font A: 12x24 cells (24x48 at double size).
        let (cw, ch) = if big { (24usize, 48usize) } else { (12, 24) };
        let n = shown.chars().count();
        let line_w = n * cw;
        let x0 = match align { Align::Left => 0, Align::Center => width.saturating_sub(line_w) / 2, Align::Right => width.saturating_sub(line_w) };
        let mut strip = Bitmap::new(width, ch + 6);
        for (k, c) in shown.chars().enumerate() {
            let g = render::line(&c.to_string().replace('\u{FFFD}', "?"), ch as f32 * 0.78, cw + 8, Align::Center, bold);
            for y in 0..g.h.min(ch + 6) { for x in 0..g.w { if g.get(x, y) { let xx = x0 + k * cw + x; if xx >= 4 { strip.set(xx - 4, y, true); } } } }
        }
        strips.push(strip);
        text.clear();
    };
    while i < b.len() {
        let c = b[i];
        match c {
            0x0A => { flush(&mut text, &mut strips, &mut dump, align, bold, big, &mut d.non_ascii_text_bytes); i += 1; }
            0x1B => {
                let n = b.get(i + 1).copied().unwrap_or(0);
                match n {
                    b'@' => { dump.push("ESC @  initialise".into()); i += 2; }
                    b'a' => { align = match b[i + 2] { 1 | 49 => Align::Center, 2 | 50 => Align::Right, _ => Align::Left }; dump.push(format!("ESC a {}  justify", b[i + 2])); i += 3; }
                    b'E' => { bold = b[i + 2] & 1 == 1; dump.push(format!("ESC E {}  bold", b[i + 2])); i += 3; }
                    b'd' => {
                        // ESC d n: print the buffer, then feed n lines (the buffer's own line counts as the first).
                        let n = b[i + 2];
                        let had = !text.is_empty();
                        if had { flush(&mut text, &mut strips, &mut dump, align, bold, big, &mut d.non_ascii_text_bytes); }
                        dump.push(format!("ESC d {n}  print + feed {n} line(s)"));
                        for _ in 0..(n as usize).saturating_sub(had as usize) { strips.push(Bitmap::new(width, 30)); }
                        i += 3;
                    }
                    b'p' => { d.drawer = true; dump.push(format!("ESC p m={} t1={} t2={}  CASH DRAWER KICK (pin {}, on {} ms, off {} ms)", b[i + 2], b[i + 3], b[i + 4], if b[i + 2] == 0 { 2 } else { 5 }, b[i + 3] as u32 * 2, b[i + 4] as u32 * 2)); i += 5; }
                    b'!' | b'-' | b'G' | b'M' | b't' | b'2' => { dump.push(format!("ESC {} {}  (style)", n as char, b[i + 2])); i += 3; }
                    _ => { d.unknown += 1; dump.push(format!("UNKNOWN ESC 0x{n:02x}")); i += 2; }
                }
            }
            0x18 => { dump.push("CAN  cancel".into()); i += 1; }
            0x1D => {
                let n = b[i + 1];
                match n {
                    b'!' => { big = b[i + 2] != 0; dump.push(format!("GS ! 0x{:02x}  char size", b[i + 2])); i += 3; }
                    b'V' => {
                        d.cut = true;
                        let m = b[i + 2];
                        let len = if m >= 65 { 4 } else { 3 };
                        dump.push(format!("GS V {m}  CUT ({})", if m == 0 || m == 48 || m == 65 { "full" } else { "partial" }));
                        strips.push(Bitmap::new(width, 4)); // cut line marker below
                        let mut cutline = Bitmap::new(width, 6); for x in (0..width).step_by(6) { for k in 0..3 { cutline.set(x + k, 3, true); } } strips.push(cutline);
                        i += len;
                    }
                    b'v' if b[i + 2] == b'0' => {
                        let wb = b[i + 4] as usize | (b[i + 5] as usize) << 8;
                        let h = b[i + 6] as usize | (b[i + 7] as usize) << 8;
                        let data = &b[i + 8..i + 8 + wb * h];
                        let mut bm = Bitmap::new(wb * 8, h);
                        for y in 0..h { for x in 0..wb * 8 { if data[y * wb + x / 8] & (0x80 >> (x % 8)) != 0 { bm.set(x, y, true); } } }
                        dump.push(format!("GS v 0  RASTER {}x{} dots ({} bytes)", wb * 8, h, wb * h));
                        let mut strip = Bitmap::new(width, h); strip.blit(&bm, 0, 0); strips.push(strip);
                        i += 8 + wb * h;
                    }
                    b'(' if b[i + 2] == b'k' => {
                        let len = b[i + 3] as usize | (b[i + 4] as usize) << 8;
                        let (cn, fnc) = (b[i + 5], b[i + 6]);
                        let p = &b[i + 7..i + 5 + len];
                        match (cn, fnc) {
                            (49, 67) => { qr_size = p[0] as usize; dump.push(format!("GS ( k  QR module size {}", p[0])); }
                            (49, 80) => { let s = String::from_utf8_lossy(&p[1..]).to_string(); dump.push(format!("GS ( k  QR store \"{s}\"")); pending_qr = Some(s); }
                            (49, 81) => {
                                let s = pending_qr.clone().unwrap_or_default();
                                dump.push("GS ( k  QR PRINT".into());
                                let q = qrcode::QrCode::with_error_correction_level(s.as_bytes(), qrcode::EcLevel::M).unwrap();
                                let n = q.width(); let cells = q.to_colors();
                                let sz = (n + 8) * qr_size;
                                let mut bm = Bitmap::new(width, sz);
                                let ox = (width.saturating_sub(sz)) / 2;
                                for y in 0..n { for x in 0..n { if cells[y * n + x] == qrcode::Color::Dark { for dy in 0..qr_size { for dx in 0..qr_size { bm.set(ox + (x + 4) * qr_size + dx, (y + 4) * qr_size + dy, true); } } } } }
                                strips.push(bm);
                                d.qr_data = Some(s);
                            }
                            _ => dump.push(format!("GS ( k  QR fn {cn}/{fnc}")),
                        }
                        i += 5 + len;
                    }
                    b'k' => {
                        let m = b[i + 2];
                        let (data, adv) = if m >= 65 { let n = b[i + 3] as usize; (b[i + 4..i + 4 + n].to_vec(), 4 + n) } else { let e = b[i + 3..].iter().position(|x| *x == 0).unwrap(); (b[i + 3..i + 3 + e].to_vec(), 4 + e) };
                        let s = String::from_utf8_lossy(&data).to_string();
                        dump.push(format!("GS k {m}  BARCODE \"{s}\""));
                        if m == 67 || m == 2 {
                            let (full, bits) = ean13_bits(&s[..12]);
                            let mw = 3; let bw = bits.len() * mw; let h = 120;
                            let mut bm = Bitmap::new(width, h + 30); let ox = (width.saturating_sub(bw)) / 2;
                            for (k, on) in bits.iter().enumerate() { if *on { for dx in 0..mw { for y in 0..h { bm.set(ox + k * mw + dx, y, true); } } } }
                            let hri = render::line(&full, 22.0, width, Align::Center, false); bm.blit(&hri, 0, h - 2);
                            strips.push(bm);
                            d.barcode = Some(full);
                        }
                        i += adv;
                    }
                    b'h' | b'w' | b'H' | b'f' | b'L' | b'W' => { dump.push(format!("GS {} {}  (barcode/layout setting)", n as char, b[i + 2])); i += 3; }
                    _ => { d.unknown += 1; dump.push(format!("UNKNOWN GS 0x{n:02x}")); i += 2; }
                }
            }
            _ => { text.push(c); i += 1; }
        }
    }
    if !text.is_empty() { flush(&mut text, &mut strips, &mut dump, align, bold, big, &mut d.non_ascii_text_bytes); }
    d.paper = Bitmap::vstack(&strips, width);
    d.dump = dump;
    d
}
