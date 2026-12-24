//! Page documents of the desktop app: the A4 invoice and price labels, as PDFs.
//!
//! The four designs are the web's approved invoice models (`src/components/invoice/
//! invoiceModels.jsx`), and the words and the order of them are held against the web's own output
//! (`tests/web_words.rs`). **No figure is worked out here**: the caller hands over an invoice whose
//! figures are settled, and this crate only lays them out.
//!
//! Everything a shop typed goes to the template as data, never as template text. Nothing is read
//! from the disk or the network, and only the fonts that come with the app are used, so the same
//! invoice looks the same on every PC.

pub mod barcode;
mod invoice;
pub mod labels;
mod world;

pub use invoice::{pdf, words, Buyer, By, DocKind, Invoice, Line, Model, Parts, Pdf, Rate, Row, Shop, TaxTable, Totals};
