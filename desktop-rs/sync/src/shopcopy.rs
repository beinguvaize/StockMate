//! Reads the shop's data from the server into the copy on this PC (`shop`).
//!
//! A round asks once what has changed (`phone_sync_probe`), reads what has, a page at a time,
//! and ends with the ids that were deleted (`sync_deletions`). It is done in slices of one page,
//! and the waiting list goes first between two of them. Every page is saved with the place to go
//! on from, so a stop, a kill or a lost connection costs one page. One table that cannot be read
//! does not keep the others from being read.
//!
//! All times to compare are the server's. This PC's clock only says which financial years stay.

use crate::api::Api;
use crate::clock::Stamp;
use crate::pull::{answer, enc, PullError, OVERLAP_SECS};
use crate::shop::{self, Mark, Table, Whole, EPOCH, TABLES};
use crate::store::SqlStore;
use crate::wire::{iso, js, parse_ts};
use serde_json::{Map, Value};
use std::collections::VecDeque;

/// The server gives no more rows than this at a time, whatever it is asked for.
const MOST_ROWS: usize = 1000;
/// The shortest page.
const SHORTEST: usize = 20;
/// Documents of a page that come with their lines: one step on the disk is all of it.
const WITH_LINES: usize = 200;
/// Documents whose lines are asked for in one request (their ids are in the address).
const DOCS: usize = 100;
/// The server forgets deletions after 14 days. Away for longer than this: read whole.
const DELETIONS_KEPT: i64 = 13 * 86_400;
/// The mark of the deletions, beside those of the tables.
const DELETIONS: &str = "_deletions";
const RESTORED: &str = "shop_restored_at";
const FIRST_DAY: &str = "shop_first_day";

#[derive(Debug, PartialEq, Eq)]
pub enum Slice {
    /// There is more to do now.
    More,
    /// The round is done. `problems`: tables that could not be read, and why.
    Done { problems: Vec<String> },
}

/// A round that is going on.
#[derive(Default)]
pub struct ShopCopy {
    round: Option<Round>,
    /// After a lost answer the pages are half as long, and again: a slow line must get one through.
    halved: u32,
}

struct Round {
    now: i64,
    /// What a table that is read to its end goes on from.
    next: String,
    first_day: String,
    queue: VecDeque<&'static Table>,
    problems: Vec<String>,
}

fn db(e: crate::store::StoreError) -> PullError {
    match e {
        crate::store::StoreError::DiskFull => PullError::DiskFull,
        e => PullError::Other(format!("the data file on this PC: {e:?}")),
    }
}

fn text<'a>(v: &'a Value, key: &str) -> &'a str {
    v.get(key).and_then(Value::as_str).unwrap_or("")
}

fn rows_of(v: Value) -> Result<Vec<Value>, PullError> {
    match v {
        Value::Array(rows) => Ok(rows),
        _ => Err(PullError::Other("the answer is not a list".into())),
    }
}

/// `("a","b")` for an `in.` filter.
fn in_list(ids: &[&str]) -> String {
    let quoted: Vec<String> = ids.iter().map(|i| format!("\"{}\"", i.replace('\\', "\\\\").replace('"', "\\\""))).collect();
    enc(&format!("({})", quoted.join(",")))
}

/// The filter of one page: after the cursor, or newer than the mark. A whole read leaves out what
/// is from before the first day that is kept; a document without a day is kept. A read of changes
/// asks for those too: a bill may have been moved to an old day (`too_old`).
fn page_filter(t: &Table, m: &Mark, first_day: &str) -> String {
    let quoted = |i: &str| i.replace('\\', "\\\\").replace('"', "\\\"");
    let from = m.since.as_deref().unwrap_or(EPOCH);
    let place = match &m.cursor {
        _ if m.whole == Whole::Reading => format!("id.gt.\"{}\"", quoted(m.cursor.as_ref().map_or("", |c| &c.1))),
        Some((u, i)) => format!("or(updated_at.gt.\"{u}\",and(updated_at.eq.\"{u}\",id.gt.\"{}\"))", quoted(i)),
        None => format!("updated_at.gt.\"{from}\""),
    };
    match t.day.filter(|_| m.whole == Whole::Reading) {
        None => format!("and={}", enc(&format!("({place})"))),
        Some(day) => format!("and={}", enc(&format!("({place},or({day}.gte.{first_day},{day}.is.null))"))),
    }
}

/// Is this document from before the first day that is kept?
fn too_old(t: &Table, row: &Value, first_day: &str) -> bool {
    t.day.map(|d| text(row, d)).is_some_and(|d| !d.is_empty() && d < first_day)
}

impl ShopCopy {
    /// Does one step. After a lost answer the next call does the same step again. After a stop of
    /// the till a new round begins and goes on where the saved marks say.
    pub async fn slice(&mut self, api: &Api, token: &str, store: &mut SqlStore, tenant: &str, page: usize, today: &Stamp) -> Result<Slice, PullError> {
        let r = self.step(api, token, store, tenant, (page.min(MOST_ROWS) >> self.halved).max(SHORTEST.min(page)), today).await;
        self.halved = match &r {
            Ok(_) => self.halved.saturating_sub(1),
            Err(PullError::Transport(_)) => (self.halved + 1).min(5),
            Err(_) => self.halved,
        };
        r
    }

    async fn step(&mut self, api: &Api, token: &str, store: &mut SqlStore, tenant: &str, page: usize, today: &Stamp) -> Result<Slice, PullError> {
        let mut round = match self.round.take() {
            Some(r) => r,
            None => begin(api, token, store, tenant, today).await?,
        };
        if let Some(t) = round.queue.front().copied() {
            let page = if t.lines.is_some() { page.min(WITH_LINES) } else { page };
            match read_page(api, token, store, tenant, t, page, &round).await {
                Ok(true) => drop(round.queue.pop_front()),
                Ok(false) => {}
                Err(PullError::Other(why)) => {
                    round.problems.push(format!("{}: {why}", t.name));
                    round.queue.pop_front();
                }
                // no answer: the round goes on from here when there is one
                Err(e) => {
                    self.round = Some(round);
                    return Err(e);
                }
            }
            self.round = Some(round);
            return Ok(Slice::More);
        }
        match deletions(api, token, store, tenant, &round).await {
            Ok(()) => {}
            Err(PullError::Other(why)) => round.problems.push(format!("deleted rows: {why}")),
            Err(e) => {
                self.round = Some(round);
                return Err(e);
            }
        }
        Ok(Slice::Done { problems: round.problems })
    }
}

async fn begin(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, today: &Stamp) -> Result<Round, PullError> {
    let mut since = Map::new();
    let mut marks = Vec::new();
    for t in TABLES {
        let m = shop::mark(store, t.name).map_err(db)?;
        if t.probed {
            since.insert(t.name.into(), Value::String(m.since.clone().unwrap_or_else(|| EPOCH.into())));
        }
        marks.push((t, m));
    }
    let probe = answer(api.rpc(token, "phone_sync_probe", &format!("{{\"p_tenant_id\":{},\"p_since\":{}}}", js(tenant), Value::Object(since))).await)?;
    let now = probe.get("now").and_then(Value::as_str).and_then(parse_ts).ok_or_else(|| PullError::Other("the probe gave no server time".into()))?;

    // A restore puts rows back as they were and takes newer ones away. Nothing marks that.
    let restored = text(&probe, "restored_at").to_string();
    let is_restored = store.setting(RESTORED).is_some_and(|was| was != restored);
    // In a new financial year the first day moves on: older rows go with the next whole read.
    let first_day = shop::first_day(today);
    let new_year = store.setting(FIRST_DAY).is_some_and(|was| was < first_day);

    let next = iso(now - OVERLAP_SECS, 0);
    // From the first read on: a row that was read and then deleted must not stay.
    let deleted = shop::mark(store, DELETIONS).map_err(db)?;
    if deleted.since.is_none() {
        shop::save_mark(store, DELETIONS, &Mark { since: Some(next.clone()), ..Mark::default() }).map_err(db)?;
    }
    let deleted = deleted.since.as_deref().and_then(parse_ts).unwrap_or(now);
    let forgotten = |m: &Mark| now - m.whole_unix.unwrap_or(0).max(deleted) > DELETIONS_KEPT;
    let again: Vec<&Table> = marks
        .iter()
        .filter(|(t, m)| {
            let never = m.since.is_none() && m.whole == Whole::No;
            let stale = m.whole == Whole::No && t.whole_every.is_some_and(|every| m.whole_unix.is_none_or(|w| now - w >= every || w > now));
            never || is_restored || stale || (new_year && t.day.is_some()) || (t.deletions && forgotten(m))
        })
        .map(|(t, _)| *t)
        .collect();
    shop::read_whole(store, &again, now).map_err(db)?;
    // after the marks: a stop between the two only does it once more
    store.set_setting(RESTORED, &restored).map_err(db)?;
    store.set_setting(FIRST_DAY, &first_day).map_err(db)?;

    let mut queue = VecDeque::new();
    for (t, m) in &marks {
        let unchanged = t.probed && probe.pointer(&format!("/t/{}/c", t.name)).and_then(Value::as_i64) == Some(0);
        if unchanged && !again.contains(t) && m.whole == Whole::No && m.cursor.is_none() {
            shop::save_mark(store, t.name, &Mark { since: Some(next.clone()), ..m.clone() }).map_err(db)?;
        } else {
            queue.push_back(*t);
        }
    }
    Ok(Round { now, next, first_day, queue, problems: Vec::new() })
}

/// One page. true = the table is read to its end.
async fn read_page(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, t: &'static Table, page: usize, round: &Round) -> Result<bool, PullError> {
    let m = shop::mark(store, t.name).map_err(db)?;
    if m.whole == Whole::Sweeping {
        return sweep(api, token, store, tenant, t, m, round).await;
    }
    let select = enc(&shop::columns(store, t.name).map_err(db)?.join(","));
    let filter = page_filter(t, &m, &round.first_day);
    let order = if m.whole == Whole::Reading { "id.asc" } else { "updated_at.asc,id.asc" };
    let q = format!("{}?select={select}&tenant_id=eq.{}&{filter}&order={order}&limit={page}", t.name, enc(tenant));
    // Once, with the first page: counting is work for the server.
    let (reply, total) = if m.whole == Whole::Reading && m.cursor.is_none() { api.get_counted(token, &q).await } else { (api.get(token, &q).await, m.total) };
    let rows = rows_of(answer(reply)?)?;
    let seen = m.seen + rows.len() as i64;
    let (old, keep): (Vec<Value>, Vec<Value>) = rows.iter().cloned().partition(|r| too_old(t, r, &round.first_day));
    let lines = match &t.lines {
        Some(l) => read_lines(api, token, store, tenant, l, &keep).await?,
        None => Vec::new(),
    };
    let end = rows.len() < page;
    let next = if end {
        Mark {
            // a whole read may have begun many rounds ago
            since: Some(if m.whole == Whole::Reading { iso(m.whole_unix.unwrap_or(0) - OVERLAP_SECS, 0) } else { round.next.clone() }),
            cursor: None,
            gen: m.gen,
            whole: if m.whole == Whole::Reading { Whole::Sweeping } else { Whole::No },
            whole_unix: m.whole_unix,
            seen,
            total,
        }
    } else {
        let last = &rows[rows.len() - 1];
        Mark { cursor: Some((text(last, "updated_at").into(), text(last, "id").into())), seen, total, ..m }
    };
    let sweeping = next.whole == Whole::Sweeping;
    // first: a stop between the two reads this page again
    let old: Vec<String> = old.iter().map(|r| text(r, "id").to_string()).collect();
    if !old.is_empty() {
        shop::remove(store, t, &old).map_err(db)?;
    }
    shop::save_page(store, t, &keep, &lines, &next).map_err(db)?;
    store.fold_in_when_long();
    Ok(end && !sweeping)
}

/// Some of the rows that a whole read did not see: gone from the server, or from before the first
/// day. The server is asked for each of them, and then whether this login may still read at all:
/// one that was switched off gets empty lists. true = the table is done.
async fn sweep(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, t: &'static Table, m: Mark, round: &Round) -> Result<bool, PullError> {
    let ids = shop::unseen(store, t, m.gen, DOCS).map_err(db)?;
    if ids.is_empty() {
        // Begun in an earlier round: what changed since then is still to be read, now.
        let read = m.whole_unix.is_some_and(|began| began >= round.now);
        shop::save_mark(store, t.name, &Mark { whole: Whole::No, ..m }).map_err(db)?;
        return Ok(read);
    }
    let day = t.day.map(|d| format!("&and={}", enc(&format!("(or({d}.gte.{},{d}.is.null))", round.first_day)))).unwrap_or_default();
    let there = there(api, token, tenant, t, &ids, &day).await?;
    answer(api.rpc(token, "phone_sync_probe", &format!("{{\"p_tenant_id\":{},\"p_since\":{{}}}}", js(tenant))).await)?;
    if !there.is_empty() {
        // The whole read was not whole. Again, in the next round.
        shop::read_whole(store, &[t], round.now).map_err(db)?;
        return Err(PullError::Other(format!("{} rows were missing in the answers", there.len())));
    }
    shop::remove(store, t, &ids).map_err(db)?;
    Ok(false)
}

/// Which of these rows (at most `DOCS`) the server has.
async fn there(api: &Api, token: &str, tenant: &str, t: &Table, ids: &[String], and: &str) -> Result<Vec<String>, PullError> {
    let ask: Vec<&str> = ids.iter().map(String::as_str).collect();
    let q = format!("{}?select=id&tenant_id=eq.{}&id=in.{}{and}&limit={MOST_ROWS}", t.name, enc(tenant), in_list(&ask));
    Ok(rows_of(answer(api.get(token, &q).await)?)?.iter().map(|r| text(r, "id").to_string()).collect())
}

/// All lines of these documents.
async fn read_lines(api: &Api, token: &str, store: &SqlStore, tenant: &str, l: &shop::Lines, docs: &[Value]) -> Result<Vec<Value>, PullError> {
    let select = enc(&shop::columns(store, l.name).map_err(db)?.join(","));
    let ids: Vec<&str> = docs.iter().map(|d| text(d, "id")).collect();
    let mut all = Vec::new();
    for some in ids.chunks(DOCS) {
        let mut after = String::new();
        loop {
            let place = if after.is_empty() { String::new() } else { format!("&id=gt.{}", enc(&after)) };
            let q = format!("{}?select={select}&tenant_id=eq.{}&{}=in.{}{place}&order=id.asc&limit={MOST_ROWS}", l.name, enc(tenant), l.of, in_list(some));
            let rows = rows_of(answer(api.get(token, &q).await)?)?;
            let n = rows.len();
            after = rows.last().map(|r| text(r, "id").to_string()).unwrap_or_default();
            all.extend(rows);
            if n < MOST_ROWS {
                break;
            }
        }
    }
    Ok(all)
}

/// Rows that were deleted for good since the last time. A row can be deleted and written again
/// under the same id, so the server is asked which of them are really gone.
async fn deletions(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, round: &Round) -> Result<(), PullError> {
    let m = shop::mark(store, DELETIONS).map_err(db)?;
    let next = Mark { since: Some(round.next.clone()), ..Mark::default() };
    let since = m.since.unwrap_or_else(|| round.next.clone());
    let tables: Vec<&'static Table> = TABLES.iter().filter(|t| t.deletions).collect();
    let names: Vec<String> = tables.iter().map(|t| js(t.name)).collect();
    let v = answer(api.rpc(token, "sync_deletions", &format!("{{\"p_since\":{},\"p_tables\":[{}]}}", js(&since), names.join(","))).await)?;
    let rows = v.get("rows").and_then(Value::as_array).cloned().ok_or_else(|| PullError::Other("no list of deleted rows".into()))?;
    if v.get("more").and_then(Value::as_bool).unwrap_or(false) {
        // too many to be told one by one
        shop::read_whole(store, &tables, round.now).map_err(db)?;
        return shop::save_mark(store, DELETIONS, &next).map_err(db);
    }
    for t in tables {
        let ids: Vec<&str> = rows.iter().filter(|r| r[0].as_str() == Some(t.name)).filter_map(|r| r[1].as_str()).collect();
        let held = shop::held(store, t, &ids).map_err(db)?;
        for some in held.chunks(DOCS) {
            let there = there(api, token, tenant, t, some, "").await?;
            let gone: Vec<String> = some.iter().filter(|id| !there.contains(id)).cloned().collect();
            shop::remove(store, t, &gone).map_err(db)?;
        }
    }
    shop::save_mark(store, DELETIONS, &next).map_err(db)
}

#[cfg(test)]
#[path = "shopcopy_tests.rs"]
mod tests;
