//! Reads the shop's data from the server into the copy on this PC (`shop`).
//!
//! A round asks once what has changed (`phone_sync_probe`), reads what has, a page at a time,
//! and ends with the ids that were deleted (`sync_deletions`). It is done in slices of one page,
//! and the waiting list goes first between two of them. Every page is saved with the place to go
//! on from, so a stop, a kill or a lost connection costs one page. One table that cannot be read
//! does not keep the others from being read.
//!
//! All times are the server's, also the day that says which financial years stay. This PC's clock is
//! not asked: one that ran ahead for a moment would throw the bills away.

use crate::api::Api;
use crate::clock::Stamp;
use crate::pull::{answer, enc, PullError, OVERLAP_SECS};
use crate::shop::{self, Mark, Mixed, Table, Whole, EPOCH, TABLES};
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
/// Rows that are left out and named one by one.
const NAMED: usize = 10;
/// The server forgets deletions after 14 days. Away for longer than this: read whole.
const DELETIONS_KEPT: i64 = 13 * 86_400;
/// The mark of the deletions, beside those of the tables.
const DELETIONS: &str = "_deletions";
const RESTORED: &str = "shop_restored_at";
pub(crate) const FIRST_DAY: &str = "shop_first_day";

#[derive(Debug, PartialEq, Eq)]
pub enum Slice {
    /// There is more to do now.
    More,
    /// The round is done. `problems`: tables that could not be read and rows that are left out, and why.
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
    let place = match (&m.cursor, m.whole == Whole::Reading) {
        // No id to go on from: not `gt.""`, a uuid cannot be compared with that.
        (None, true) => None,
        (Some((_, i)), true) => Some(format!("id.gt.\"{}\"", quoted(i))),
        (Some((u, i)), false) => Some(format!("or(updated_at.gt.\"{u}\",and(updated_at.eq.\"{u}\",id.gt.\"{}\"))", quoted(i))),
        (None, false) => Some(format!("updated_at.gt.\"{from}\"")),
    };
    let day = t.day.filter(|_| m.whole == Whole::Reading).map(|day| format!("or({day}.gte.{first_day},{day}.is.null)"));
    let all: Vec<String> = place.into_iter().chain(day).collect();
    if all.is_empty() { String::new() } else { format!("&and={}", enc(&format!("({})", all.join(",")))) }
}

/// Is this document from before the first day that is kept?
fn too_old(t: &Table, row: &Value, first_day: &str) -> bool {
    t.day.map(|d| text(row, d)).is_some_and(|d| !d.is_empty() && d < first_day)
}

impl ShopCopy {
    /// Does one step. After a lost answer the next call does the same step again. After a stop of
    /// the till a new round begins and goes on where the saved marks say.
    pub async fn slice(&mut self, api: &Api, token: &str, store: &mut SqlStore, tenant: &str, page: usize, offset_minutes: i64) -> Result<Slice, PullError> {
        let r = self.step(api, token, store, tenant, (page.min(MOST_ROWS) >> self.halved).max(SHORTEST.min(page)), offset_minutes).await;
        self.halved = match &r {
            Ok(_) => self.halved.saturating_sub(1),
            Err(PullError::Transport(_)) => (self.halved + 1).min(5),
            Err(_) => self.halved,
        };
        r
    }

    async fn step(&mut self, api: &Api, token: &str, store: &mut SqlStore, tenant: &str, page: usize, offset_minutes: i64) -> Result<Slice, PullError> {
        let mut round = match self.round.take() {
            Some(r) => r,
            None => begin(api, token, store, tenant, offset_minutes).await?,
        };
        if let Some(t) = round.queue.front().copied() {
            let page = if t.lines.is_some() { page.min(WITH_LINES) } else { page };
            let mut r = read_page(api, token, store, tenant, t, page, &round).await;
            // At once and not at the end of the round, which can be long: until then it is not complete.
            if r == Ok(true) && shop::mark(store, t.name).map_err(db)?.mixed == Mixed::Deletions {
                r = deletions(api, token, store, tenant, &round, &[t]).await.map(|()| true);
            }
            match r {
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
        match everything_deleted(api, token, store, tenant, &round).await {
            Ok(()) => {}
            Err(PullError::Other(why)) => round.problems.push(format!("deleted rows: {why}")),
            Err(e) => {
                self.round = Some(round);
                return Err(e);
            }
        }
        // Said every round, not only when the row comes.
        let out = shop::left_out(store).map_err(db)?;
        round.problems.extend(out.iter().take(NAMED).map(|(table, id, why)| format!("{table} {id} is left out: {why}")));
        if out.len() > NAMED {
            round.problems.push(format!("{} more rows are left out", out.len() - NAMED));
        }
        Ok(Slice::Done { problems: round.problems })
    }
}

async fn begin(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, offset_minutes: i64) -> Result<Round, PullError> {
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
    // In a new financial year the first day moves on: older rows go with the next whole read. If
    // it was ever wrong the other way, rows are missing: any other day is a reason to read.
    let first_day = shop::first_day(&Stamp::from_unix(now, offset_minutes));
    let new_year = store.setting(FIRST_DAY).is_some_and(|was| was != first_day);

    let next = iso(now - OVERLAP_SECS, 0);
    // From the first read on: a row that was read and then deleted must not stay.
    let deleted = shop::mark(store, DELETIONS).map_err(db)?;
    if deleted.since.is_none() {
        shop::save_mark(store, DELETIONS, &Mark { since: Some(next.clone()), ..Mark::default() }).map_err(db)?;
    }
    let deleted = deleted.since.as_deref().and_then(parse_ts).unwrap_or(now);
    // This till keeps other columns than the one that read the rows: they are not complete.
    let mut other_columns = Vec::new();
    // Nothing tells whether an empty table is empty or not for this login: all of it is asked for,
    // so that a right that is given later brings the old rows too.
    let mut empty = Vec::new();
    for (t, m) in &marks {
        if m.since.is_some() && m.layout != shop::layout(store, t).map_err(db)? {
            other_columns.push(t.name);
        }
        if !t.probed && m.whole == Whole::No && !shop::any(store, t).map_err(db)? {
            empty.push(t.name);
        }
    }
    let forgotten = |m: &Mark| now - m.whole_unix.unwrap_or(0).max(deleted) > DELETIONS_KEPT;
    let again: Vec<&Table> = marks
        .iter()
        .filter(|(t, m)| {
            let never = m.since.is_none() && m.whole == Whole::No;
            let stale = m.whole == Whole::No && t.whole_every.is_some_and(|every| m.whole_unix.is_none_or(|w| now - w >= every || w > now));
            // asked again every round: a right that is given later brings the old rows too
            never || m.denied || is_restored || other_columns.contains(&t.name) || empty.contains(&t.name) || stale || (new_year && t.day.is_some()) || (t.deletions && forgotten(m))
        })
        .map(|(t, _)| *t)
        .collect();
    let (untrue, true_yet): (Vec<&Table>, Vec<&Table>) = again.iter().partition(|t| is_restored || other_columns.contains(&t.name));
    shop::read_whole(store, &untrue, now, true).map_err(db)?;
    shop::read_whole(store, &true_yet, now, false).map_err(db)?;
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
    let q = format!("{}?select={select}&tenant_id=eq.{}{filter}&order={order}&limit={page}", t.name, enc(tenant));
    // Counting is work for the server. A whole read is counted once, with its first page; changes
    // are few, and what is still to come is counted with each page.
    let whole = m.whole == Whole::Reading;
    let (reply, counted) = if !whole || m.cursor.is_none() { api.get_counted(token, &q).await } else { (api.get(token, &q).await, None) };
    let rows = rows_of(answer(reply)?)?;
    let n = rows.len() as i64;
    let seen = m.seen + n;
    let total = if whole { counted.or(m.total) } else { m.total };
    if rows.is_empty() && taken_away(api, token, store, tenant, t, &m).await? {
        return Ok(true);
    }
    let (old, keep): (Vec<Value>, Vec<Value>) = rows.iter().cloned().partition(|r| too_old(t, r, &round.first_day));
    let lines = match &t.lines {
        Some(l) => read_lines(api, token, store, tenant, l, &keep).await?,
        None => Vec::new(),
    };
    // The server may give fewer rows than were asked for (its own limit), so a short answer is the
    // end only if the count that came with it agrees; else an empty one is. Not the count of the
    // first page: rows that were added since would make up for old ones that were not read yet.
    let end = rows.is_empty() || (rows.len() < page && counted.is_some_and(|left| n >= left));
    // One page that is all there is goes in in one step. Else rows of two times are side by side.
    let mixed = if rows.is_empty() { m.mixed } else { Mixed::Reading };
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
            denied: false,
            mixed: if whole { mixed } else { read_to_its_end(t, mixed) },
            layout: m.layout,
        }
    } else {
        let last = &rows[rows.len() - 1];
        Mark { cursor: Some((text(last, "updated_at").into(), text(last, "id").into())), seen, total, denied: false, mixed, ..m }
    };
    let sweeping = next.whole == Whole::Sweeping;
    let old: Vec<String> = old.iter().map(|r| text(r, "id").to_string()).collect();
    shop::save_page(store, t, &keep, &lines, &old, &next).map_err(db)?;
    store.fold_in_when_long();
    Ok(end && !sweeping)
}

/// All changes of a table are here. Of some tables, rows that were deleted have to go too, and that
/// is asked at the end of the round.
fn read_to_its_end(t: &Table, mixed: Mixed) -> Mixed {
    if t.deletions && mixed != Mixed::No { Mixed::Deletions } else { Mixed::No }
}

/// Some of the rows that a whole read did not see: gone from the server, or from before the first
/// day. The server is asked for each of them, and then whether this login may still read at all:
/// one that was switched off gets empty lists. true = the table is done.
async fn sweep(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, t: &'static Table, m: Mark, round: &Round) -> Result<bool, PullError> {
    let ids = shop::unseen(store, t, m.gen, DOCS).map_err(db)?;
    if ids.is_empty() {
        shop::forget_left_out(store, t, m.gen).map_err(db)?;
        // Begun in an earlier round: what changed since then is still to be read, now.
        let read = m.whole_unix.is_some_and(|began| began >= round.now);
        // what was deleted was not in the answers either
        let mixed = if read { Mixed::No } else { m.mixed };
        shop::save_mark(store, t.name, &Mark { whole: Whole::No, mixed, ..m }).map_err(db)?;
        return Ok(read);
    }
    let day = t.day.map(|d| format!("&and={}", enc(&format!("(or({d}.gte.{},{d}.is.null))", round.first_day)))).unwrap_or_default();
    let there = there(api, token, tenant, t, &ids, &day).await?;
    answer(api.rpc(token, "phone_sync_probe", &format!("{{\"p_tenant_id\":{},\"p_since\":{{}}}}", js(tenant))).await)?;
    if !there.is_empty() {
        // The whole read was not whole. Again, in the next round.
        shop::read_whole(store, &[t], round.now, true).map_err(db)?;
        return Err(PullError::Other(format!("{} rows were missing in the answers", there.len())));
    }
    if taken_away(api, token, store, tenant, t, &m).await? {
        return Ok(true);
    }
    shop::remove(store, t, &ids, &Mark { mixed: Mixed::Reading, ..m }).map_err(db)?;
    Ok(false)
}

/// Which of these rows (at most `DOCS`) the server has.
async fn there(api: &Api, token: &str, tenant: &str, t: &Table, ids: &[String], and: &str) -> Result<Vec<String>, PullError> {
    let mut found: Vec<String> = Vec::new();
    loop {
        let ask: Vec<&str> = ids.iter().filter(|i| !found.contains(i)).map(String::as_str).collect();
        if ask.is_empty() {
            return Ok(found);
        }
        let q = format!("{}?select=id&tenant_id=eq.{}&id=in.{}{and}&limit={MOST_ROWS}", t.name, enc(tenant), in_list(&ask));
        let (reply, counted) = api.get_counted(token, &q).await;
        let rows = rows_of(answer(reply)?)?;
        found.extend(rows.iter().map(|r| text(r, "id").to_string()));
        // What is not found is removed here, so the answer must be all of it.
        if rows.is_empty() || counted.is_some_and(|all| rows.len() as i64 >= all) {
            return Ok(found);
        }
    }
}

/// No rows came, or not those that are here. If this login is given no row of the table at all, it
/// may have lost the right to read it: the server says so with no error. Then nothing is removed,
/// and what is here is not called complete. true = that is so, and the mark says it.
async fn taken_away(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, t: &Table, m: &Mark) -> Result<bool, PullError> {
    if !t.probed && !shop::any(store, t).map_err(db)? {
        return Ok(false); // nothing here, and nothing can tell
    }
    let any = rows_of(answer(api.get(token, &format!("{}?select=id&tenant_id=eq.{}&limit=1", t.name, enc(tenant))).await)?)?;
    if !any.is_empty() {
        return Ok(false);
    }
    let has_rows = if t.probed {
        // The probe counts all rows, whoever asks. (At the time of writing no table of the shop
        // has such a rule for a role.)
        let probe = answer(api.rpc(token, "phone_sync_probe", &format!("{{\"p_tenant_id\":{},\"p_since\":{{{}:{}}}}}", js(tenant), js(t.name), js(EPOCH))).await)?;
        probe.pointer(&format!("/t/{}/c", t.name)).and_then(Value::as_i64).unwrap_or(0) > 0
    } else {
        // Nothing tells. But rows are here, and a deleted one is still given out with its
        // `deleted_at`, or is named in `sync_deletions`: they do not all go without a word.
        true
    };
    if has_rows {
        shop::save_mark(store, t.name, &Mark { cursor: None, whole: Whole::No, denied: true, ..m.clone() }).map_err(db)?;
    }
    Ok(has_rows)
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
            let (reply, counted) = api.get_counted(token, &q).await;
            let rows = rows_of(answer(reply)?)?;
            let end = rows.is_empty() || counted.is_some_and(|left| rows.len() as i64 >= left);
            after = rows.last().map(|r| text(r, "id").to_string()).unwrap_or_default();
            all.extend(rows);
            if end {
                break;
            }
        }
    }
    Ok(all)
}

/// The deleted rows of all tables; the next round asks from here on.
async fn everything_deleted(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, round: &Round) -> Result<(), PullError> {
    let tables: Vec<&'static Table> = TABLES.iter().filter(|t| t.deletions).collect();
    deletions(api, token, store, tenant, round, &tables).await?;
    shop::save_mark(store, DELETIONS, &Mark { since: Some(round.next.clone()), ..Mark::default() }).map_err(db)
}

/// Rows of these tables that were deleted for good since the last round. A row can be deleted and
/// written again under the same id, so the server is asked which of them are really gone.
async fn deletions(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, round: &Round, tables: &[&'static Table]) -> Result<(), PullError> {
    let since = shop::mark(store, DELETIONS).map_err(db)?.since.unwrap_or_else(|| round.next.clone());
    let names: Vec<String> = tables.iter().map(|t| js(t.name)).collect();
    let v = answer(api.rpc(token, "sync_deletions", &format!("{{\"p_since\":{},\"p_tables\":[{}]}}", js(&since), names.join(","))).await)?;
    let rows = v.get("rows").and_then(Value::as_array).cloned().ok_or_else(|| PullError::Other("no list of deleted rows".into()))?;
    if v.get("more").and_then(Value::as_bool).unwrap_or(false) {
        // too many to be told one by one
        return shop::read_whole(store, tables, round.now, true).map_err(db);
    }
    for t in tables {
        let ids: Vec<&str> = rows.iter().filter(|r| r[0].as_str() == Some(t.name)).filter_map(|r| r[1].as_str()).collect();
        let held = shop::held(store, t, &ids).map_err(db)?;
        for some in held.chunks(DOCS) {
            let there = there(api, token, tenant, t, some, "").await?;
            let gone: Vec<String> = some.iter().filter(|id| !there.contains(id)).cloned().collect();
            if !gone.is_empty() {
                let m = shop::mark(store, t.name).map_err(db)?;
                shop::remove(store, t, &gone, &Mark { mixed: m.mixed.max(Mixed::Deletions), ..m }).map_err(db)?;
            }
        }
        let m = shop::mark(store, t.name).map_err(db)?;
        if m.mixed == Mixed::Deletions {
            shop::save_mark(store, t.name, &Mark { mixed: Mixed::No, ..m }).map_err(db)?;
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "shopcopy_tests.rs"]
mod tests;
