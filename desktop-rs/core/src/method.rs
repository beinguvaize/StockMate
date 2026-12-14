//! How a bill (or a refund) is paid. Moved from the till's `store.rs` unchanged
//! (`code` is now `pub` so the till's store can still write it).

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Method {
    Cash = 0,
    Upi = 1,
    Card = 2,
    Credit = 3,
}

impl Method {
    pub fn from_index(i: i32) -> Method {
        match i {
            1 => Method::Upi,
            2 => Method::Card,
            3 => Method::Credit,
            _ => Method::Cash,
        }
    }
    pub fn code(self) -> &'static str {
        match self {
            Method::Cash => "cash",
            Method::Upi => "upi",
            Method::Card => "card",
            Method::Credit => "credit",
        }
    }
}
