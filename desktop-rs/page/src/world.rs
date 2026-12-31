//! What Typst may see: the template, its data, the shop's pictures and the app's fonts.

use std::sync::OnceLock;
use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime, Duration};
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::layout::Abs;
use typst::text::{Font, FontBook, FontInstance, FontVariations};
use typst::utils::LazyHash;
use typst::{Library, LibraryExt, World};

macro_rules! fonts {
    ($($f:literal),* $(,)?) => { &[$(include_bytes!(concat!("../../print/fonts/", $f))),*] };
}

const FONTS: &[&[u8]] = fonts![
    "Inter-Regular.ttf",
    "Inter-Medium.ttf",
    "Inter-SemiBold.ttf",
    "Inter-Bold.ttf",
    "InterTight-Medium.ttf",
    "InterTight-SemiBold.ttf",
    "InterTight-Bold.ttf",
    "InterTightTnum-Medium.ttf",
    "InterTightTnum-SemiBold.ttf",
    "NotoSansMalayalam-Regular.ttf",
    "NotoSansMalayalam-Bold.ttf",
    "NotoSansDevanagari-Regular.ttf",
    "NotoSansDevanagari-Bold.ttf",
];

struct Fixed {
    library: LazyHash<Library>,
    book: LazyHash<FontBook>,
    fonts: Vec<Font>,
    /// The same fonts, to measure letters with.
    faces: Vec<FontInstance>,
}

/// Read once in a run of the app.
fn fixed() -> &'static Fixed {
    static FIXED: OnceLock<Fixed> = OnceLock::new();
    FIXED.get_or_init(|| {
        let fonts: Vec<Font> = FONTS.iter().flat_map(|b| Font::iter(Bytes::new(*b))).collect();
        let faces = fonts.iter().map(|f| f.clone().instantiate(f.info().variant, Abs::pt(10.0), &FontVariations::default())).collect();
        Fixed { library: LazyHash::new(Library::default()), book: LazyHash::new(FontBook::from_fonts(fonts.iter())), fonts, faces }
    })
}

/// Can the app's fonts show this character?
pub fn can_show(c: char) -> bool {
    c.is_whitespace() || c.is_control() || matches!(c, '\u{200b}'..='\u{200f}' | '\u{feff}') || fixed().fonts.iter().any(|f| f.info().coverage.contains(c as u32))
}

/// How wide a letter is at most, in parts of the text's size: in the widest of the weights that
/// may print it. The Noto fonts print only what the others do not have.
pub fn width(c: char) -> f64 {
    let widest = |of: &[FontInstance]| of.iter().filter_map(|f| f.x_advance(f.ttf().glyph_index(c)?.0)).map(|w| w.get()).reduce(f64::max);
    let (latin, noto) = fixed().faces.split_at(9);
    widest(latin).or_else(|| widest(noto)).unwrap_or(1.0)
}

fn id(name: &str) -> FileId {
    RootedPath::new(VirtualRoot::Project, VirtualPath::new(name).expect("a plain name")).intern()
}

pub struct Page {
    main: Source,
    files: Vec<(FileId, Bytes)>,
}

impl Page {
    pub fn new(template: &str, files: Vec<(&str, Vec<u8>)>) -> Page {
        Page { main: Source::new(id("/main.typ"), template.into()), files: files.into_iter().map(|(n, b)| (id(n), Bytes::new(b))).collect() }
    }
}

impl World for Page {
    fn library(&self) -> &LazyHash<Library> {
        &fixed().library
    }
    fn book(&self) -> &LazyHash<FontBook> {
        &fixed().book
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
    fn file(&self, id: FileId) -> FileResult<Bytes> {
        self.files.iter().find(|f| f.0 == id).map(|f| f.1.clone()).ok_or(FileError::AccessDenied)
    }
    fn font(&self, index: usize) -> Option<Font> {
        fixed().fonts.get(index).cloned()
    }
    fn today(&self, _offset: Option<Duration>) -> Option<Datetime> {
        None // a date on a document is the document's, never this PC's
    }
}
