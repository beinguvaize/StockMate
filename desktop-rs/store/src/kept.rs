//! Figures the screens ask for at every key, read once for as long as nothing has been written.
//!
//! What is kept goes with two counts of SQLite's own: rows written by this connection, and
//! commits by any other (the server link's). When either has moved, the figure is read again.
//! So nobody who writes has to know about this, and nothing can be forgotten.
use rusqlite::{Connection, OptionalExtension};
use std::cell::RefCell;

type Written = (u64, i64);

pub(crate) struct Kept<T>(RefCell<Option<(Written, T)>>);

impl<T> Default for Kept<T> {
    fn default() -> Self {
        Kept(RefCell::new(None))
    }
}

impl<T: Clone> Kept<T> {
    /// What was read last if nothing was written since, else `read` now. The counts are taken
    /// before reading: a commit in between is seen the next time. After a reading that failed
    /// (`Reading::failed`) nothing is kept: the next call tries again.
    pub(crate) fn get(&self, c: &Connection, read: impl FnOnce(&mut Reading) -> T) -> T {
        let now = c.query_row("PRAGMA data_version", [], |r| r.get(0)).ok().map(|others| (c.total_changes(), others));
        if let (Some(now), Some((then, v))) = (now, self.0.borrow().as_ref()) {
            if now == *then {
                return v.clone();
            }
        }
        let mut r = Reading { c, failed: false };
        let v = read(&mut r);
        *self.0.borrow_mut() = now.filter(|_| !r.failed).map(|n| (n, v.clone()));
        v
    }
}

pub(crate) struct Reading<'a> {
    c: &'a Connection,
    failed: bool,
}

impl Reading<'_> {
    /// One row; the default when there is none, and when it could not be read.
    pub(crate) fn one<T: Default>(&mut self, sql: &str, args: &[&dyn rusqlite::ToSql], f: impl FnOnce(&rusqlite::Row) -> rusqlite::Result<T>) -> T {
        let v = self.c.prepare_cached(sql).and_then(|mut st| st.query_row(args, f).optional());
        self.failed |= v.is_err();
        v.ok().flatten().unwrap_or_default()
    }
    /// A sum per way of paying: [cash, upi, card, credit].
    pub(crate) fn by_method(&mut self, sql: &str, args: &[&dyn rusqlite::ToSql]) -> [i64; 4] {
        let mut sums = [0i64; 4];
        let done = self.c.prepare_cached(sql).and_then(|mut st| {
            let mut rows = st.query(args)?;
            while let Some(r) = rows.next()? {
                sums[crate::store::method_of(&r.get::<_, String>(0)?) as usize] += r.get::<_, i64>(1)?;
            }
            Ok(())
        });
        self.failed |= done.is_err();
        sums
    }
}
