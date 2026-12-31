//! Stage 0 proof (a): an A4 tax invoice in Malayalam + English, made by Typst used as a
//! library, with the same Noto/Inter fonts the till already ships (`print/fonts`, or `till/fonts` before the crate split).
//!
//! Usage: proof-typst-invoice <out.pdf>
//! Writes the PDF and prints how long compile and PDF export took. No network, no
//! system fonts: only the fonts embedded below are visible to Typst, so a missing glyph
//! shows up as a warning instead of silently falling back to a Mac font.

use std::time::Instant;

use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime, Duration};
use typst_layout::PagedDocument;
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Library, LibraryExt, World};

const FONTS: &[&[u8]] = &[
    include_bytes!(concat!(env!("FONT_DIR"), "/Inter-Regular.ttf")),
    include_bytes!(concat!(env!("FONT_DIR"), "/Inter-SemiBold.ttf")),
    include_bytes!(concat!(env!("FONT_DIR"), "/Inter-Bold.ttf")),
    include_bytes!(concat!(env!("FONT_DIR"), "/NotoSansMalayalam-Regular.ttf")),
    include_bytes!(concat!(env!("FONT_DIR"), "/NotoSansMalayalam-Bold.ttf")),
    include_bytes!(concat!(env!("FONT_DIR"), "/NotoSansDevanagari-Regular.ttf")),
];

const TEMPLATE: &str = include_str!("invoice.typ");

struct ProofWorld {
    library: LazyHash<Library>,
    book: LazyHash<FontBook>,
    fonts: Vec<Font>,
    main: Source,
}

impl ProofWorld {
    fn new() -> Self {
        let fonts: Vec<Font> = FONTS
            .iter()
            .flat_map(|b| Font::iter(Bytes::new(b.to_vec())))
            .collect();
        let book = FontBook::from_fonts(fonts.iter());
        let id = RootedPath::new(VirtualRoot::Project, VirtualPath::new("/invoice.typ").unwrap()).intern();
        Self {
            library: LazyHash::new(Library::default()),
            book: LazyHash::new(book),
            fonts,
            main: Source::new(id, TEMPLATE.to_string()),
        }
    }
}

impl World for ProofWorld {
    fn library(&self) -> &LazyHash<Library> {
        &self.library
    }
    fn book(&self) -> &LazyHash<FontBook> {
        &self.book
    }
    fn main(&self) -> FileId {
        self.main.id()
    }
    fn source(&self, id: FileId) -> FileResult<Source> {
        if id == self.main.id() {
            Ok(self.main.clone())
        } else {
            Err(FileError::AccessDenied)
        }
    }
    fn file(&self, _id: FileId) -> FileResult<Bytes> {
        Err(FileError::AccessDenied)
    }
    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.get(index).cloned()
    }
    fn today(&self, _offset: Option<Duration>) -> Option<Datetime> {
        Datetime::from_ymd(2026, 12, 17)
    }
}

fn main() {
    let out = std::env::args().nth(1).expect("usage: proof-typst-invoice <out.pdf>");
    let t0 = Instant::now();
    let world = ProofWorld::new();
    let t_world = t0.elapsed();

    let t1 = Instant::now();
    let warned = typst::compile::<PagedDocument>(&world);
    let t_compile = t1.elapsed();
    for w in &warned.warnings {
        eprintln!("typst warning: {}", w.message);
    }
    let doc = match warned.output {
        Ok(d) => d,
        Err(errs) => {
            for e in errs.iter() {
                eprintln!("typst error: {}", e.message);
            }
            std::process::exit(1);
        }
    };

    let t2 = Instant::now();
    let pdf = typst_pdf::pdf(&doc, &typst_pdf::PdfOptions::default()).expect("pdf export");
    let t_pdf = t2.elapsed();
    std::fs::write(&out, &pdf).expect("write pdf");

    // Second compile in the same world: what a shop printing its next invoice would see.
    let t3 = Instant::now();
    let again = typst::compile::<PagedDocument>(&world).output.expect("second compile");
    let _ = typst_pdf::pdf(&again, &typst_pdf::PdfOptions::default()).expect("pdf export 2");
    let t_again = t3.elapsed();

    println!("pages: {}", doc.pages().len());
    println!("pdf bytes: {}", pdf.len());
    println!("font load: {:.1} ms", t_world.as_secs_f64() * 1e3);
    println!("first compile: {:.1} ms", t_compile.as_secs_f64() * 1e3);
    println!("first pdf export: {:.1} ms", t_pdf.as_secs_f64() * 1e3);
    println!("second compile + export: {:.1} ms", t_again.as_secs_f64() * 1e3);
    println!("warnings: {}", warned.warnings.len());
}
