//! Bundled fonts, compiled into the exe. System fonts are switched off, so every PC
//! draws the same glyphs (proved byte-identical Mac vs Windows in the proof spike).

use slint::fontique_012::fontique;
use std::sync::Arc;

/// (bytes, ISO 15924 script this font is the fallback for, or "" for a UI family)
const FONTS: &[(&[u8], &str)] = &[
    (include_bytes!("../fonts/Inter-Regular.ttf"), ""),
    (include_bytes!("../fonts/Inter-Medium.ttf"), ""),
    (include_bytes!("../fonts/Inter-SemiBold.ttf"), ""),
    (include_bytes!("../fonts/Inter-Bold.ttf"), ""),
    (include_bytes!("../fonts/InterTight-Medium.ttf"), "-"),
    (include_bytes!("../fonts/InterTight-SemiBold.ttf"), "-"),
    (include_bytes!("../fonts/InterTight-Bold.ttf"), "-"),
    // same-width digits (fonts/freeze_tnum.py): "Inter Tnum", "Inter Tight Tnum"
    (include_bytes!("../fonts/InterTnum-Regular.ttf"), "-"),
    (include_bytes!("../fonts/InterTnum-Medium.ttf"), "-"),
    (include_bytes!("../fonts/InterTightTnum-Medium.ttf"), "-"),
    (include_bytes!("../fonts/InterTightTnum-SemiBold.ttf"), "-"),
    (include_bytes!("../fonts/NotoSansMalayalam-Regular.ttf"), "Mlym"),
    (include_bytes!("../fonts/NotoSansMalayalam-Bold.ttf"), "Mlym"),
    (include_bytes!("../fonts/NotoSansDevanagari-Regular.ttf"), "Deva"),
    (include_bytes!("../fonts/NotoSansDevanagari-Bold.ttf"), "Deva"),
];

/// The till's font collection: the bundled fonts, the UI families as the generic
/// sans-serif, and the Indic fonts as per-script fallbacks. Used by the screens (through
/// [`install`]) and by the receipt raster (`raster.rs`), so both draw the same glyphs.
pub fn collection(shared: bool) -> fontique::Collection {
    let mut collection = fontique::Collection::new(fontique::CollectionOptions { shared, system_fonts: false });
    let mut ui_families = Vec::new();
    for (bytes, script) in FONTS {
        let fams = collection.register_fonts(fontique::Blob::new(Arc::new(bytes.to_vec())), None);
        let ids: Vec<_> = fams.iter().map(|f| f.0).collect();
        match *script {
            "" => {
                for id in ids {
                    if !ui_families.contains(&id) {
                        ui_families.push(id);
                    }
                }
            }
            "-" => {} // named family only ("Inter Tight"), reached by font-family
            s => {
                let tag: [u8; 4] = s.as_bytes().try_into().unwrap();
                let mut seen = Vec::new();
                for id in ids {
                    if !seen.contains(&id) {
                        seen.push(id);
                    }
                }
                collection.append_fallbacks(fontique::FallbackKey::new(fontique::Script::from_bytes(tag), None), seen.into_iter());
            }
        }
    }
    for g in [fontique::GenericFamily::SansSerif, fontique::GenericFamily::SystemUi] {
        collection.set_generic_families(g, ui_families.clone().into_iter());
    }
    collection
}

/// Must run before the Slint platform is created. Once per process (a second call, by a
/// test that opens a second window, does nothing).
pub fn install() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        slint::fontique_012::set_shared_collection(collection(true)).expect("fonts must be installed before the platform");
    });
}
