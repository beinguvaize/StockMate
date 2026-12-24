//! Staff on one PC: who they are, what they may see, and their PINs. Works without internet.
//! No screen uses it yet; the till still has its sample cashiers.
//!
//! * The people come from the shop's users ([`take_list`]). Who is switched off or removed there
//!   loses the PIN here at the next list, and nothing else: their name stays for old bills.
//! * A PIN is kept scrambled and cannot be shown to anybody. An owner can only have a new one set.
//! * The rules are the ones of the server's design for till PINs (`set_till_pin`): 4 to 8 digits,
//!   6 to 8 for a person who approves; 5 wrong ones in a row = a wait of 15 minutes, and after
//!   that every wrong one again. An owner can choose another wait ([`set_wait`]).
//! * A try is counted BEFORE the PIN is looked at, so closing the program at the right moment
//!   gives no free tries.
//!
//! What it does not do: hold up someone who has the decrypted data file. There are so few PINs
//! that all can be tried, whatever the scrambling. The file is encrypted for that. And who may set
//! the PC's clock forward can end a wait.

use crate::clock::Stamp;
use crate::store::SqlStore;
use hmac::{Hmac, KeyInit, Mac};
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde_json::Value;
use sha2::Sha256;

/// Digits of a PIN.
pub const DIGITS: std::ops::RangeInclusive<usize> = 4..=8;
/// The fewest for a person who approves (voids, "No sale").
pub const APPROVER_DIGITS: usize = 6;
/// Wrong ones in a row, then a wait.
pub const TRIES: i64 = 5;
/// The wait, if the owner chose no other.
pub const WAIT_MINUTES: i64 = 15;
pub const WAITS: std::ops::RangeInclusive<i64> = 1..=60;
const WAIT_KEY: &str = "staff_wait_minutes";
/// Numbers below are the sample cashiers'.
const FIRST_ID: i64 = 101;

/// A login of the shop, as the server has it.
#[derive(Clone, Debug)]
pub struct Person {
    pub user_id: String,
    pub name: String,
    pub roles: Vec<String>,
    pub permissions: Option<Value>,
    /// Not switched off and not removed.
    pub on: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Staff {
    /// What bills and shifts keep as `cashier_id`.
    pub id: u32,
    pub user_id: String,
    pub name: String,
    pub rights: Rights,
    pub on: bool,
    pub approves: bool,
    pub has_pin: bool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum StaffFail {
    /// Not a person of this shop, or switched off.
    NotHere,
    NoPin,
    /// So many more tries before a wait.
    WrongPin { left: u32 },
    Wait { seconds: i64 },
    /// Only an owner, or the person for themselves.
    NotAllowed,
    /// Not all digits, or too few or too many of them.
    Digits { least: usize, most: usize },
    /// Like 1234, 0000 or 1212. Also if another approver has it (nobody is told that).
    TooEasy,
    /// Not one of [`WAITS`].
    Minutes,
    /// It would leave no owner with a PIN.
    LastOwner,
    /// The list is empty or has no owner: nothing was changed.
    BadList,
    Db(String),
}

impl From<rusqlite::Error> for StaffFail {
    fn from(e: rusqlite::Error) -> StaffFail {
        StaffFail::Db(e.to_string())
    }
}

type Res<T> = Result<T, StaffFail>;

// ---------------------------------------------------------------------------- rights

/// What a person may see and do. The same answers as the web's `hasPermission` (AuthContext.jsx).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Rights {
    roles: Vec<String>,
    permissions: Option<Value>,
}

impl Rights {
    pub fn new(roles: Vec<String>, permissions: Option<Value>) -> Rights {
        Rights { roles, permissions }
    }

    fn has(&self, role: &str) -> bool {
        self.roles.iter().any(|r| r == role)
    }

    pub fn owner(&self) -> bool {
        self.has("GLOBAL_ADMIN") || self.has("OWNER")
    }

    /// `module` as on the web ("sales", "purchases", ...), `action` "view", "create", "edit", "delete".
    pub fn may(&self, module: &str, action: &str) -> bool {
        if self.owner() {
            true
        } else if self.has("STAFF") {
            action == "view" || ["sales", "clients", "daybook"].contains(&module)
        } else if self.has("SALES") {
            ["sales", "clients", "daybook"].contains(&module)
        } else if self.has("INVENTORY") {
            ["inventory", "purchases", "suppliers"].contains(&module)
        } else if self.has("DRIVER") {
            ["vehicles", "sales"].contains(&module)
        } else {
            // as JavaScript's !!
            match self.permissions.as_ref().and_then(|p| p.get(module)).and_then(|m| m.get(action)) {
                None | Some(Value::Null) => false,
                Some(Value::Bool(b)) => *b,
                Some(Value::Number(n)) => n.as_f64() != Some(0.0),
                Some(Value::String(s)) => !s.is_empty(),
                Some(_) => true,
            }
        }
    }
}

// ---------------------------------------------------------------------------- people

struct Row {
    s: Staff,
    pin: Option<String>,
}

const COLUMNS: &str = "id, user_id, name, roles, permissions, is_on, approver, pin";

fn row(r: &rusqlite::Row) -> rusqlite::Result<Row> {
    let roles: String = r.get(3)?;
    let permissions: Option<String> = r.get(4)?;
    // unreadable = no rights
    let rights = Rights::new(serde_json::from_str(&roles).unwrap_or_default(), permissions.and_then(|p| serde_json::from_str(&p).ok()));
    let pin: Option<String> = r.get(7)?;
    let approves = rights.owner() || r.get(6)?;
    Ok(Row { s: Staff { id: r.get(0)?, user_id: r.get(1)?, name: r.get(2)?, rights, on: r.get(5)?, approves, has_pin: pin.is_some() }, pin })
}

fn all(c: &Connection) -> Res<Vec<Row>> {
    let mut st = c.prepare_cached(&format!("SELECT {COLUMNS} FROM staff ORDER BY name COLLATE NOCASE, id"))?;
    let rows = st.query_map([], row)?.collect::<rusqlite::Result<_>>()?;
    Ok(rows)
}

fn get(c: &Connection, id: u32) -> Res<Row> {
    let r = c.query_row(&format!("SELECT {COLUMNS} FROM staff WHERE id = ?1"), [id], row).optional()?;
    r.filter(|r| r.s.on).ok_or(StaffFail::NotHere)
}

fn log(c: &Connection, at: Stamp, what: &str, who: Option<u32>, by: Option<u32>) -> rusqlite::Result<()> {
    c.execute("INSERT INTO staff_log (at_unix, what, staff_id, by_id) VALUES (?1, ?2, ?3, ?4)", params![at.unix, what, who, by]).map(drop)
}

/// Everybody, switched-off ones too, by name.
pub fn people(s: &SqlStore) -> Res<Vec<Staff>> {
    Ok(all(s.conn())?.into_iter().map(|r| r.s).collect())
}

/// Takes over the shop's users: the WHOLE list. Who is not in it any more is switched off here.
pub fn take_list(s: &mut SqlStore, list: &[Person], at: Stamp) -> Res<()> {
    let owner = |p: &Person| p.on && Rights::new(p.roles.clone(), None).owner();
    if !list.iter().any(owner) {
        return Err(StaffFail::BadList);
    }
    let tx = s.conn_mut().transaction_with_behavior(TransactionBehavior::Immediate)?;
    let before = all(&tx)?;
    for p in list {
        let roles = Value::from(p.roles.clone()).to_string();
        let permissions = p.permissions.as_ref().map(Value::to_string);
        tx.execute(
            "INSERT INTO staff (id, user_id, name, roles, permissions, is_on)
             VALUES ((SELECT MAX(COALESCE(MAX(id), 0) + 1, ?6) FROM staff), ?1, ?2, ?3, ?4, ?5)
             ON CONFLICT (user_id) DO UPDATE SET name = excluded.name, roles = excluded.roles, permissions = excluded.permissions, is_on = excluded.is_on",
            params![p.user_id, p.name, roles, permissions, p.on, FIRST_ID],
        )?;
    }
    for old in &before {
        if !list.iter().any(|p| p.user_id == old.s.user_id) {
            tx.execute("UPDATE staff SET is_on = 0 WHERE id = ?1", [old.s.id])?;
        }
    }
    for now in all(&tx)? {
        let Some(old) = before.iter().find(|o| o.s.id == now.s.id) else { continue };
        if old.s.on && !now.s.on {
            // back on later: the right to approve is given again by the owner, not kept
            tx.execute("UPDATE staff SET approver = 0 WHERE id = ?1", [now.s.id])?;
            log(&tx, at, "OFF", Some(now.s.id), None)?;
        }
        // a new approver's PIN may have too few digits, which nobody can see any more
        if now.pin.is_some() && (!now.s.on || (now.s.approves && !old.s.approves)) {
            forget_pin(&tx, now.s.id)?;
            log(&tx, at, "PIN_GONE", Some(now.s.id), None)?;
        }
    }
    tx.commit()?;
    Ok(())
}

// ---------------------------------------------------------------------------- PINs

/// Who asks for a PIN to be set or taken away.
pub enum By<'a> {
    /// The person, with the PIN they have now.
    Own { pin: &'a str },
    /// An owner, with their PIN.
    Owner { id: u32, pin: &'a str },
    /// This login has just signed in ONLINE on this PC (setting up; a forgotten PIN). The caller
    /// answers for that.
    SignedIn { id: u32 },
}

/// Is this the person's PIN?
pub fn check(s: &mut SqlStore, id: u32, pin: &str, at: Stamp) -> Res<Staff> {
    let who = get(s.conn(), id)?;
    let Some(kept) = &who.pin else { return Err(StaffFail::NoPin) };
    let left = count_try(s, Counter::Of(id), at)?;
    if !matches(kept, pin) {
        return Err(StaffFail::WrongPin { left });
    }
    right(s, Counter::Of(id))?;
    Ok(who.s)
}

/// Whose PIN is it, of those who approve? For a void or "No sale", where only a PIN is typed.
pub fn approver(s: &mut SqlStore, pin: &str, at: Stamp) -> Res<Staff> {
    let may: Vec<Row> = all(s.conn())?.into_iter().filter(|r| r.s.on && r.s.approves && r.pin.is_some()).collect();
    if may.is_empty() {
        return Err(StaffFail::NoPin);
    }
    let left = count_try(s, Counter::Approvals, at)?;
    // all of them are looked at, so the time does not say who it was
    let mut found: Vec<Row> = may.into_iter().filter(|r| r.pin.as_ref().is_some_and(|k| matches(k, pin))).collect();
    // two = nobody: `set_pin` does not let it come to that
    match (found.pop(), found.is_empty()) {
        (Some(one), true) => {
            right(s, Counter::Approvals)?;
            Ok(one.s)
        }
        _ => Err(StaffFail::WrongPin { left }),
    }
}

pub fn set_pin(s: &mut SqlStore, id: u32, pin: &str, by: By, at: Stamp) -> Res<()> {
    let who = get(s.conn(), id)?.s;
    let by = allowed(s, id, by, at)?;
    let (least, most) = (if who.approves { APPROVER_DIGITS } else { *DIGITS.start() }, *DIGITS.end());
    if !pin.bytes().all(|b| b.is_ascii_digit()) || !(least..=most).contains(&pin.len()) {
        return Err(StaffFail::Digits { least, most });
    }
    let taken = || Ok::<_, StaffFail>(all(s.conn())?.iter().any(|r| r.s.id != id && r.s.on && r.s.approves && r.pin.as_ref().is_some_and(|k| matches(k, pin))));
    if easy(pin) || (who.approves && taken()?) {
        return Err(StaffFail::TooEasy);
    }
    let kept = scramble(pin)?;
    let tx = s.conn_mut().transaction_with_behavior(TransactionBehavior::Immediate)?;
    forget_pin(&tx, id)?;
    tx.execute("UPDATE staff SET pin = ?2 WHERE id = ?1", params![id, kept])?;
    log(&tx, at, "PIN_SET", Some(id), Some(by))?;
    tx.commit()?;
    Ok(())
}

/// The person cannot use this PC until a new PIN is set.
pub fn clear_pin(s: &mut SqlStore, id: u32, by: By, at: Stamp) -> Res<()> {
    let who = get(s.conn(), id)?.s;
    let by = allowed(s, id, by, at)?;
    if who.rights.owner() && !all(s.conn())?.iter().any(|r| r.s.id != id && r.s.on && r.s.rights.owner() && r.pin.is_some()) {
        return Err(StaffFail::LastOwner);
    }
    let tx = s.conn_mut().transaction_with_behavior(TransactionBehavior::Immediate)?;
    forget_pin(&tx, id)?;
    log(&tx, at, "PIN_GONE", Some(id), Some(by))?;
    tx.commit()?;
    Ok(())
}

/// Lets a person approve, or not any more. One who may from now on needs a new, longer PIN.
pub fn set_approver(s: &mut SqlStore, id: u32, yes: bool, by: By, at: Stamp) -> Res<()> {
    let who = get(s.conn(), id)?.s;
    let by = owner(s, by, at)?;
    if who.rights.owner() || who.approves == yes {
        return Ok(());
    }
    let tx = s.conn_mut().transaction_with_behavior(TransactionBehavior::Immediate)?;
    tx.execute("UPDATE staff SET approver = ?2 WHERE id = ?1", params![id, yes])?;
    if yes {
        forget_pin(&tx, id)?;
    }
    log(&tx, at, if yes { "APPROVER" } else { "NO_APPROVER" }, Some(id), Some(by))?;
    tx.commit()?;
    Ok(())
}

fn who_asks(s: &mut SqlStore, own: Option<u32>, by: By, at: Stamp) -> Res<Staff> {
    match by {
        By::Own { pin } => check(s, own.ok_or(StaffFail::NotAllowed)?, pin, at),
        By::Owner { id, pin } => check(s, id, pin, at),
        By::SignedIn { id } => Ok(get(s.conn(), id)?.s),
    }
}

/// Only an owner. Who it was.
fn owner(s: &mut SqlStore, by: By, at: Stamp) -> Res<u32> {
    let who = who_asks(s, None, by, at)?;
    if who.rights.owner() { Ok(who.id) } else { Err(StaffFail::NotAllowed) }
}

/// Who it was. An owner for anybody, everybody else for themselves.
fn allowed(s: &mut SqlStore, id: u32, by: By, at: Stamp) -> Res<u32> {
    let who = who_asks(s, Some(id), by, at)?;
    if who.id == id || who.rights.owner() { Ok(who.id) } else { Err(StaffFail::NotAllowed) }
}

fn forget_pin(c: &Connection, id: u32) -> rusqlite::Result<()> {
    c.execute("UPDATE staff SET pin = NULL, fails = 0, wait_from = NULL, wait_until = NULL WHERE id = ?1", [id]).map(drop)
}

/// 0000, 1234, 8765, 1212, 123123.
fn easy(pin: &str) -> bool {
    let b = pin.as_bytes();
    let step = |d: i16| b.windows(2).all(|w| i16::from(w[1]) - i16::from(w[0]) == d);
    let repeats = (1..=b.len() / 2).any(|n| b.len() % n == 0 && b.chunks(n).all(|c| c == &b[..n]));
    step(1) || step(-1) || repeats
}

// ---------------------------------------------------------------------------- wrong tries

/// Minutes to wait after too many wrong ones.
pub fn wait(s: &SqlStore) -> i64 {
    s.setting(WAIT_KEY).and_then(|v| v.parse().ok()).filter(|m| WAITS.contains(m)).unwrap_or(WAIT_MINUTES)
}

/// From the next wrong one on; a wait that has begun stays as it is.
pub fn set_wait(s: &mut SqlStore, minutes: i64, by: By, at: Stamp) -> Res<()> {
    let by = owner(s, by, at)?;
    if !WAITS.contains(&minutes) {
        return Err(StaffFail::Minutes);
    }
    let tx = s.conn_mut().transaction_with_behavior(TransactionBehavior::Immediate)?;
    tx.execute("INSERT OR REPLACE INTO settings (key, value) VALUES (?1, ?2)", params![WAIT_KEY, minutes.to_string()])?;
    log(&tx, at, "WAIT", None, Some(by))?;
    tx.commit()?;
    Ok(())
}

#[derive(Clone, Copy)]
enum Counter {
    Of(u32),
    Approvals,
}

impl Counter {
    fn place(self) -> (&'static str, u32) {
        match self {
            Counter::Of(id) => ("staff WHERE id = ?1", id),
            Counter::Approvals => ("staff_approvals WHERE one = ?1", 1),
        }
    }
    fn update(self, c: &Connection, set: &str) -> rusqlite::Result<()> {
        let (place, id) = self.place();
        let (table, which) = place.split_once(' ').unwrap_or_default();
        c.execute(&format!("UPDATE {table} SET {set} {which}"), [id]).map(drop)
    }
}

/// Counts one more, on the disk before this returns. How many are left if this one is wrong.
fn count_try(s: &mut SqlStore, of: Counter, at: Stamp) -> Res<u32> {
    let now = at.unix;
    let wait = wait(s) * 60;
    let tx = s.conn_mut().transaction_with_behavior(TransactionBehavior::Immediate)?;
    let (place, id) = of.place();
    let (fails, from, until): (i64, Option<i64>, Option<i64>) = tx.query_row(&format!("SELECT fails, wait_from, wait_until FROM {place}"), [id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))?;
    if let (Some(from), Some(until)) = (from, until) {
        if now < from {
            // the clock was set back: the wait begins again, or it could last for years
            of.update(&tx, &format!("wait_from = {now}, wait_until = {}", now + wait))?;
            tx.commit()?;
            return Err(StaffFail::Wait { seconds: wait });
        }
        if now < until {
            return Err(StaffFail::Wait { seconds: until - now });
        }
    }
    let fails = fails + 1;
    if fails >= TRIES {
        of.update(&tx, &format!("fails = {fails}, wait_from = {now}, wait_until = {}", now + wait))?;
        log(&tx, at, "LAST_TRY", if let Counter::Of(id) = of { Some(id) } else { None }, None)?;
    } else {
        of.update(&tx, &format!("fails = {fails}, wait_from = NULL, wait_until = NULL"))?;
    }
    tx.commit()?;
    Ok((TRIES - fails).max(0) as u32)
}

fn right(s: &mut SqlStore, of: Counter) -> Res<()> {
    Ok(of.update(s.conn(), "fails = 0, wait_from = NULL, wait_until = NULL")?)
}

// ---------------------------------------------------------------------------- scrambling

/// About 30 ms on a new Mac. An approval looks at every approver's PIN, so not more.
const ROUNDS: u32 = if cfg!(test) { 1_000 } else { 300_000 };

/// PBKDF2 with HMAC-SHA-256 (RFC 8018), its first block: 32 bytes.
fn pbkdf2(pin: &[u8], salt: &[u8], rounds: u32) -> [u8; 32] {
    let keyed = Hmac::<Sha256>::new_from_slice(pin).expect("HMAC takes a key of any length");
    let mut u: [u8; 32] = keyed.clone().chain_update(salt).chain_update(1u32.to_be_bytes()).finalize().into_bytes().into();
    let mut out = u;
    for _ in 1..rounds {
        u = keyed.clone().chain_update(u).finalize().into_bytes().into();
        out.iter_mut().zip(u).for_each(|(o, u)| *o ^= u);
    }
    out
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|b| format!("{b:02x}")).collect()
}

/// `pbkdf2-sha256$<rounds>$<salt>$<hash>`: it says how it was made, so another way can come later.
fn scramble(pin: &str) -> Res<String> {
    let mut salt = [0u8; 16];
    getrandom::fill(&mut salt).map_err(|e| StaffFail::Db(e.to_string()))?;
    let salt = hex(&salt);
    Ok(format!("pbkdf2-sha256${ROUNDS}${salt}${}", hex(&pbkdf2(pin.as_bytes(), salt.as_bytes(), ROUNDS))))
}

/// false also if `kept` cannot be read.
fn matches(kept: &str, pin: &str) -> bool {
    let mut parts = kept.split('$');
    let (Some("pbkdf2-sha256"), Some(Ok(rounds)), Some(salt), Some(hash), None) = (parts.next(), parts.next().map(str::parse::<u32>), parts.next(), parts.next(), parts.next()) else { return false };
    let got = hex(&pbkdf2(pin.as_bytes(), salt.as_bytes(), rounds));
    // every byte is compared, whatever the first ones are
    got.len() == hash.len() && got.bytes().zip(hash.bytes()).fold(0, |d, (a, b)| d | (a ^ b)) == 0
}

#[cfg(test)]
#[path = "staff_tests.rs"]
mod tests;
