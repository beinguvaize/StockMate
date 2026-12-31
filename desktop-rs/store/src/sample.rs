//! Sample data, seeded into the till's database on first run (real products and
//! customers come from the server later): a kirana catalogue of 200+ items (some with
//! Malayalam and Hindi names, some sold loose by weight), three till users and a few
//! customers. All made up.
//! Sample PINs are for the demo only; real PINs come with the sign-in design.

use crate::store::{Cashier, Customer, Product, Role};

/// (name, code, price incl. tax in paise, tax basis points, stock, cost in paise)
/// The first rows are the items on the approved mockup.
const FIXED: &[(&str, &str, i64, u32, i64, i64)] = &[
    ("Wheat atta 5 kg", "ATTA-5", 28_500, 500, 40, 24_000),
    ("बासमती चावल 5 kg", "RICE-BS5", 64_500, 500, 22, 56_000),
    ("വെളിച്ചെണ്ണ 1L", "OIL-CN1", 21_000, 500, 18, 16_800),
    ("Toor dal 1 kg", "DAL-TR1", 16_500, 500, 35, 14_200),
    ("Sugar 1 kg", "SUG-1", 4_600, 500, 80, 4_000),
    ("Iodised salt 1 kg", "SALT-1", 2_800, 0, 60, 2_100),
    ("Tea powder 250 g", "TEA-250", 14_500, 500, 25, 12_000),
    ("Glucose biscuits 250 g", "BIS-GL", 2_500, 500, 90, 2_000),
    ("Detergent powder 1 kg", "DET-1", 12_000, 1800, 30, 9_800),
    ("Sunflower oil 1 L", "OIL-SF1", 15_500, 500, 31, 13_600),
    ("Sunflower oil 5 L", "OIL-SF5", 72_000, 500, 6, 65_000),
    ("Sunflower seeds 100 g", "SNK-SS1", 4_000, 500, 4, 3_000),
    ("Sunrise cream biscuit", "BIS-SC", 3_000, 1800, 0, 2_300),
    ("ചായപ്പൊടി 250 g", "TEA-ML250", 13_500, 500, 20, 11_000),
    ("പഞ്ചസാര 1 kg", "SUG-ML1", 4_700, 500, 50, 4_000),
    ("ശർക്കര 500 g", "JAG-ML5", 6_000, 0, 15, 4_800),
    ("ഉപ്പ് 1 kg", "SALT-ML1", 2_600, 0, 44, 2_000),
    ("മട്ട അരി 5 kg", "RICE-MT5", 32_000, 0, 12, 28_000),
    ("तूर दाल 1 kg", "DAL-HI1", 16_800, 500, 26, 14_500),
    ("मसूर दाल 1 kg", "DAL-MS1", 11_000, 500, 18, 9_400),
    ("आटा 10 kg", "ATTA-HI10", 52_000, 500, 9, 46_000),
    ("हल्दी पाउडर 100 g", "SPC-HL1", 3_800, 500, 3, 2_900),
    ("शक्कर 1 kg", "SUG-HI1", 4_700, 500, 70, 4_000),
];

/// Loose items, priced per kg and sold by weight (0.5, 1.250 ...):
/// (name, code, price per kg in paise, tax bp, stock in grams, cost per kg in paise)
const LOOSE: &[(&str, &str, i64, u32, i64, i64)] = &[
    ("Onion loose (kg)", "VEG-ONION", 4_000, 0, 25_000, 3_000),
    ("Potato loose (kg)", "VEG-POTATO", 3_500, 0, 40_000, 2_600),
    ("Tomato loose (kg)", "VEG-TOMATO", 4_525, 0, 12_500, 3_400),
    ("Sugar loose (kg)", "SUG-LOOSE", 4_400, 500, 50_000, 3_900),
    ("Raw rice loose (kg)", "RICE-LOOSE", 5_200, 0, 80_000, 4_500),
    ("ഉള്ളി loose (kg)", "VEG-ML-ONION", 4_000, 0, 9_000, 3_000),
];

/// Families sold in several sizes: (name, code prefix, tax bp, [(size, price paise)])
const FAMILIES: &[(&str, &str, u32, &[(&str, i64)])] = &[
    ("Basmati rice", "RICE-B", 500, &[("1 kg", 14_000), ("5 kg", 64_000), ("10 kg", 1_24_000), ("25 kg", 3_00_000)]),
    ("Sona masoori rice", "RICE-S", 0, &[("1 kg", 6_200), ("5 kg", 29_500), ("10 kg", 57_000), ("25 kg", 1_38_000)]),
    ("Matta rice", "RICE-M", 0, &[("1 kg", 6_800), ("5 kg", 33_000), ("10 kg", 64_000)]),
    ("Wheat atta", "ATTA", 500, &[("1 kg", 6_200), ("2 kg", 12_000), ("10 kg", 52_000)]),
    ("Maida", "MAIDA", 500, &[("500 g", 2_800), ("1 kg", 5_200)]),
    ("Rava", "RAVA", 500, &[("500 g", 3_200), ("1 kg", 6_000)]),
    ("Besan", "BESAN", 500, &[("500 g", 5_800), ("1 kg", 11_000)]),
    ("Moong dal", "DAL-MG", 500, &[("500 g", 7_200), ("1 kg", 14_000)]),
    ("Chana dal", "DAL-CH", 500, &[("500 g", 5_400), ("1 kg", 10_400)]),
    ("Urad dal", "DAL-UR", 500, &[("500 g", 7_800), ("1 kg", 15_200)]),
    ("Masoor dal", "DAL-MS", 500, &[("500 g", 5_600), ("1 kg", 10_800)]),
    ("Groundnut oil", "OIL-GN", 500, &[("500 ml", 9_800), ("1 L", 19_000), ("5 L", 92_000)]),
    ("Mustard oil", "OIL-MU", 500, &[("500 ml", 8_800), ("1 L", 17_000), ("5 L", 82_000)]),
    ("Coconut oil", "OIL-CO", 500, &[("200 ml", 5_200), ("500 ml", 11_500), ("1 L", 22_000)]),
    ("Palm oil", "OIL-PA", 500, &[("1 L", 11_000), ("5 L", 52_000)]),
    ("Ghee", "GHEE", 1200, &[("200 ml", 14_500), ("500 ml", 34_000), ("1 L", 65_000)]),
    ("Tea powder", "TEA", 500, &[("100 g", 6_000), ("500 g", 27_500), ("1 kg", 52_000)]),
    ("Filter coffee", "COF", 500, &[("100 g", 9_000), ("200 g", 17_000), ("500 g", 40_000)]),
    ("Instant coffee", "COF-I", 1800, &[("50 g", 17_500), ("100 g", 33_000)]),
    ("Jaggery", "JAG", 0, &[("500 g", 5_800), ("1 kg", 11_000)]),
    ("Turmeric powder", "SPC-TU", 500, &[("100 g", 3_600), ("200 g", 6_800), ("500 g", 16_000)]),
    ("Chilli powder", "SPC-CH", 500, &[("100 g", 4_200), ("200 g", 8_000), ("500 g", 19_000)]),
    ("Coriander powder", "SPC-CO", 500, &[("100 g", 3_200), ("200 g", 6_000), ("500 g", 14_000)]),
    ("Garam masala", "SPC-GM", 500, &[("50 g", 4_800), ("100 g", 9_000)]),
    ("Cumin seeds", "SPC-CU", 500, &[("100 g", 6_500), ("200 g", 12_500)]),
    ("Mustard seeds", "SPC-MS", 500, &[("100 g", 2_600), ("200 g", 5_000)]),
    ("Black pepper", "SPC-BP", 500, &[("50 g", 7_000), ("100 g", 13_500)]),
    ("Cardamom", "SPC-CA", 500, &[("25 g", 9_500), ("50 g", 18_500)]),
    ("Tamarind", "TAM", 0, &[("250 g", 4_500), ("500 g", 8_600)]),
    ("Poha", "POHA", 0, &[("500 g", 4_200), ("1 kg", 8_000)]),
    ("Vermicelli", "VERM", 1200, &[("200 g", 3_000), ("500 g", 7_000)]),
    ("Glucose biscuits", "BIS-G", 500, &[("100 g", 1_000), ("500 g", 4_800)]),
    ("Marie biscuits", "BIS-M", 1800, &[("100 g", 1_500), ("250 g", 3_500)]),
    ("Cream biscuits", "BIS-C", 1800, &[("75 g", 1_000), ("150 g", 2_000)]),
    ("Salted chips", "SNK-CH", 1200, &[("25 g", 1_000), ("50 g", 2_000), ("90 g", 3_500)]),
    ("Mixture", "SNK-MX", 1200, &[("200 g", 5_000), ("400 g", 9_500)]),
    ("Banana chips", "SNK-BC", 1200, &[("200 g", 7_000), ("500 g", 16_500)]),
    ("Toilet soap", "SOAP", 1800, &[("75 g", 3_500), ("100 g", 4_500), ("4 x 100 g", 17_000)]),
    ("Washing soap", "SOAP-W", 1800, &[("150 g", 1_200), ("4 x 150 g", 4_500)]),
    ("Detergent powder", "DET", 1800, &[("500 g", 6_200), ("2 kg", 23_500), ("4 kg", 45_000)]),
    ("Dishwash bar", "DISH", 1800, &[("125 g", 1_000), ("3 x 125 g", 2_800)]),
    ("Toothpaste", "TPASTE", 1800, &[("100 g", 5_500), ("200 g", 10_500)]),
    ("Shampoo", "SHAMP", 1800, &[("8 ml sachet", 200), ("180 ml", 16_500), ("340 ml", 29_000)]),
    ("Hair oil", "HOIL", 1800, &[("100 ml", 6_800), ("300 ml", 18_500)]),
    ("Milk", "MILK", 0, &[("500 ml", 2_700), ("1 L", 5_400)]),
    ("Curd", "CURD", 0, &[("200 g", 2_000), ("400 g", 3_800)]),
    ("Paneer", "PANEER", 500, &[("200 g", 9_000), ("500 g", 21_500)]),
    ("Butter", "BUTTER", 1200, &[("100 g", 5_800), ("500 g", 27_500)]),
    ("Bread", "BREAD", 0, &[("400 g", 4_500), ("800 g", 8_000)]),
    ("Eggs", "EGG", 0, &[("6 pcs", 4_200), ("12 pcs", 8_200), ("30 pcs", 19_500)]),
    ("Matchbox", "MATCH", 1200, &[("1 pc", 200), ("10 pcs", 1_800)]),
    ("Candles", "CANDLE", 1200, &[("6 pcs", 3_000), ("12 pcs", 5_500)]),
    ("Agarbatti", "AGAR", 500, &[("20 sticks", 2_500), ("100 sticks", 11_000)]),
];

pub fn products() -> Vec<Product> {
    let mut v = Vec::new();
    let mut id = 1u32;
    // stock is given in whole units (or grams for loose items) and kept in thousandths
    let mut push_any = |name: String, code: String, rate: i64, tax_bp: u32, stock_milli: i64, cost: i64, loose: bool| {
        // 13-digit barcode starting 890 (India's GS1 prefix), made up from the id.
        let barcode = format!("890{:010}", 4_100_000_000u64 + id as u64 * 37);
        v.push(Product { id, name, code, barcode, rate, tax_bp, stock: stock_milli, cost, loose, unit: loose.then_some(crate::units::Unit::Kg) });
        id += 1;
    };
    let mut push = |name: String, code: String, rate: i64, tax_bp: u32, stock: i64, cost: i64| push_any(name, code, rate, tax_bp, stock * 1000, cost, false);
    for (name, code, rate, bp, stock, cost) in FIXED {
        push(name.to_string(), code.to_string(), *rate, *bp, *stock, *cost);
    }
    for (fi, (name, prefix, bp, sizes)) in FAMILIES.iter().enumerate() {
        for (si, (size, rate)) in sizes.iter().enumerate() {
            let stock = ((fi * 7 + si * 13) % 60) as i64; // some at 0 (out) and some under 5 (low)
            push(format!("{name} {size}"), format!("{prefix}{}", si + 1), *rate, *bp, stock, rate * 85 / 100);
        }
    }
    // A premium line of the first 30 families, so the catalogue passes 200 items.
    for (fi, (name, prefix, bp, sizes)) in FAMILIES.iter().take(30).enumerate() {
        for (si, (size, rate)) in sizes.iter().enumerate() {
            let rate = rate * 125 / 100;
            let stock = ((fi * 11 + si * 5) % 45) as i64;
            push(format!("{name} premium {size}"), format!("P{prefix}{}", si + 1), rate, *bp, stock, rate * 85 / 100);
        }
    }
    for (name, code, rate, bp, grams, cost) in LOOSE {
        push_any(name.to_string(), code.to_string(), *rate, *bp, *grams, *cost, true);
    }
    v
}

pub fn cashiers() -> Vec<(Cashier, String)> {
    vec![
        (Cashier { id: 1, name: "Anil".into(), role: Role::Cashier }, "1111".into()),
        (Cashier { id: 2, name: "Shabna".into(), role: Role::Cashier }, "2222".into()),
        (Cashier { id: 3, name: "Owner".into(), role: Role::Owner }, "9999".into()),
    ]
}

pub fn customers() -> Vec<Customer> {
    vec![
        Customer { id: 1, name: "Ramesh K.".into(), phone_last4: "4417".into(), gstin: String::new(), owes: 235_000 },
        Customer { id: 2, name: "Rajan P.".into(), phone_last4: "0921".into(), gstin: String::new(), owes: 0 },
        Customer { id: 3, name: "Radha Stores".into(), phone_last4: "3380".into(), gstin: "32ABCDE1234F1Z5".into(), owes: 1_280_000 },
        Customer { id: 4, name: "Meena S.".into(), phone_last4: "5562".into(), gstin: String::new(), owes: 0 },
        Customer { id: 5, name: "സുധ ടി.".into(), phone_last4: "7781".into(), gstin: String::new(), owes: 45_000 },
    ]
}
