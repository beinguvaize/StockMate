//! The fonts live in `till/fonts` before the crate split (PR 432) and in `print/fonts`
//! after it. Use whichever is there.
use std::path::Path;

fn main() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let dirs = [root.join("print/fonts"), root.join("till/fonts")];
    let dir = dirs.iter().find(|d| d.join("Inter-Regular.ttf").exists()).expect("no fonts in print/fonts or till/fonts");
    println!("cargo::rustc-env=FONT_DIR={}", dir.display());
    for d in &dirs {
        println!("cargo::rerun-if-changed={}", d.display());
    }
}
