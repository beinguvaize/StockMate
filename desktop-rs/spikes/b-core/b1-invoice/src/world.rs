//! A minimal in-memory Typst `World`: one main source, a few virtual files
//! (data.json, qr.svg), and fonts bundled into the binary with include_bytes!.
//! Nothing is read from disk and nothing touches the network.

use std::collections::HashMap;

use typst::diag::{FileError, FileResult};
use typst::foundations::{Bytes, Datetime, Duration};
use typst::syntax::{FileId, RootedPath, Source, VirtualPath, VirtualRoot};
use typst::text::{Font, FontBook};
use typst::utils::LazyHash;
use typst::{Library, LibraryExt, World};

pub static FONT_FILES: &[(&str, &[u8])] = &[
    ("Inter-Regular", include_bytes!("../../fonts/Inter-Regular.ttf")),
    ("Inter-Bold", include_bytes!("../../fonts/Inter-Bold.ttf")),
    ("NotoSans-Regular", include_bytes!("../../fonts/NotoSans-Regular.ttf")),
    ("NotoSans-Bold", include_bytes!("../../fonts/NotoSans-Bold.ttf")),
    ("NotoSansMalayalam-Regular", include_bytes!("../../fonts/NotoSansMalayalam-Regular.ttf")),
    ("NotoSansMalayalam-Bold", include_bytes!("../../fonts/NotoSansMalayalam-Bold.ttf")),
    ("NotoSansDevanagari-Regular", include_bytes!("../../fonts/NotoSansDevanagari-Regular.ttf")),
    ("NotoSansDevanagari-Bold", include_bytes!("../../fonts/NotoSansDevanagari-Bold.ttf")),
    ("NotoSansTamil-Regular", include_bytes!("../../fonts/NotoSansTamil-Regular.ttf")),
    ("NotoSansTamil-Bold", include_bytes!("../../fonts/NotoSansTamil-Bold.ttf")),
];

pub struct MemWorld {
    library: LazyHash<Library>,
    book: LazyHash<FontBook>,
    fonts: Vec<Font>,
    main: FileId,
    source: Source,
    files: HashMap<FileId, Bytes>,
}

fn fid(path: &str) -> FileId {
    RootedPath::new(VirtualRoot::Project, VirtualPath::new(path).expect("vpath")).intern()
}

impl MemWorld {
    pub fn new(main_src: String, files: Vec<(&str, Vec<u8>)>) -> Self {
        let fonts: Vec<Font> = FONT_FILES
            .iter()
            .flat_map(|(_, data)| Font::iter(Bytes::new(*data)))
            .collect();
        let book = FontBook::from_fonts(&fonts);
        let main = fid("/main.typ");
        let source = Source::new(main, main_src);
        let files = files.into_iter().map(|(p, b)| (fid(p), Bytes::new(b))).collect();
        Self {
            library: LazyHash::new(Library::default()),
            book: LazyHash::new(book),
            fonts,
            main,
            source,
            files,
        }
    }
}

impl World for MemWorld {
    fn library(&self) -> &LazyHash<Library> {
        &self.library
    }
    fn book(&self) -> &LazyHash<FontBook> {
        &self.book
    }
    fn main(&self) -> FileId {
        self.main
    }
    fn source(&self, id: FileId) -> FileResult<Source> {
        if id == self.main {
            Ok(self.source.clone())
        } else {
            Err(FileError::NotFound(std::path::PathBuf::from("?")))
        }
    }
    fn file(&self, id: FileId) -> FileResult<Bytes> {
        if id == self.main {
            return Ok(Bytes::from_string(self.source.clone()));
        }
        self.files
            .get(&id)
            .cloned()
            .ok_or_else(|| FileError::NotFound(std::path::PathBuf::from("?")))
    }
    fn font(&self, index: usize) -> Option<Font> {
        self.fonts.get(index).cloned()
    }
    fn today(&self, _offset: Option<Duration>) -> Option<Datetime> {
        Datetime::from_ymd(2026, 12, 12)
    }
}
