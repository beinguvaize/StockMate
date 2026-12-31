//! Installing the bundled fonts for the screens. The fonts and the collection live in
//! `bookledger-print` (`print/src/fonts.rs`), so the receipt raster and the screens draw
//! the same glyphs.

pub use bookledger_print::fonts::collection;

/// Must run before the Slint platform is created. Once per process (a second call, by a
/// test that opens a second window, does nothing).
pub fn install() {
    static ONCE: std::sync::Once = std::sync::Once::new();
    ONCE.call_once(|| {
        slint::fontique_012::set_shared_collection(collection(true)).expect("fonts must be installed before the platform");
    });
}
