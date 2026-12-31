//! What has already come back on a bill, asked before cash is paid for a return: another till, or the web
//! app, may have taken the goods back. The till knows only its own returns by itself.
//!
//! No answer is an answer too (no internet, a server that is slow, a login that may not read it): the
//! till then goes on as it does offline, says that the bill was not checked, and a return too many is
//! refused later (`TILL_RETURN_TOO_MANY`). What the server did say in time counts, also when it is only a part.

use crate::api::Api;
use crate::pull::{answer, enc, PullError};
use crate::store::{Back, Elsewhere, ServerLine, SqlStore, SERVER_CLOSES};
use serde_json::Value;
use std::cell::{Cell, RefCell};

/// How long the till waits for it.
pub const WAIT: std::time::Duration = std::time::Duration::from_secs(3);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Returned {
    pub bill_id: String,
    /// Every return that is not this till's own. None: there is no answer.
    pub others: Option<Elsewhere>,
    /// Nothing more comes. Until then this is what was said so far.
    pub ended: bool,
}

/// What the server said so far. Each part is handed on as it comes: the till waits no longer than the sender
/// does, and what was said must not be lost in between.
pub(crate) struct SoFar<'a> {
    said: RefCell<Elsewhere>,
    tell: &'a dyn Fn(&Elsewhere),
}

impl<'a> SoFar<'a> {
    pub(crate) fn new(tell: &'a dyn Fn(&Elsewhere)) -> Self {
        SoFar { said: RefCell::default(), tell }
    }
    fn add(&self, part: impl FnOnce(&mut Elsewhere)) {
        part(&mut self.said.borrow_mut());
        (self.tell)(&self.said.borrow());
    }
    pub(crate) fn all(self) -> Elsewhere {
        self.said.into_inner()
    }
}

fn rows(v: Value) -> Result<Vec<Value>, PullError> {
    let Value::Array(rows) = v else { return Err(PullError::Other("the answer is not a list".into())) };
    Ok(rows.into_iter().filter(|r| r["deleted_at"].is_null()).collect())
}

/// `("a","b")` for an `in.` filter.
fn list(ids: &[&str]) -> String {
    enc(&format!("({})", ids.iter().map(|i| format!("\"{}\"", i.replace('\\', "\\\\").replace('"', "\\\""))).collect::<Vec<_>>().join(",")))
}

/// Was the bill edited on the web? Then its lines on the server are not those this PC sent, and a line's
/// number may be that of another line. None: not known. That is also a list without any line, which this login
/// may not read: a bill always has some.
async fn edited(api: &Api, token: &str, store: &SqlStore, tenant: &str, bill_id: &str) -> Option<bool> {
    let q = format!("sale_items?select=line_no,product_id,quantity,rate,deleted_at&tenant_id=eq.{}&sale_id=in.{}&order=id.asc", enc(tenant), list(&[bill_id]));
    let mut lines = answer(api.get(token, &q).await).and_then(rows).ok()?;
    lines.sort_by_key(|l| l["line_no"].as_i64());
    let n = |v: &Value| crate::wire::scaled(v, 6);
    let lines: Option<Vec<ServerLine>> = lines.iter().map(|l| Some((l["product_id"].as_str()?.to_string(), n(&l["quantity"])?, n(&l["rate"])?))).collect();
    // a line without a product or a price is none that this PC sent
    lines.map_or(Some(true), |l| store.other_lines(bill_id, &l))
}

/// The customer in a bill's `shopId`. Blank and WALKIN are none, as in the web app (dayBookView.js).
fn customer(id: Option<&str>) -> Option<&str> {
    id.filter(|id| !id.is_empty() && !id.eq_ignore_ascii_case("WALKIN"))
}

/// Whose bill it is there, against here: `named`, `other_customer` and `holder`.
fn whose(store: &SqlStore, bill_id: &str, id: Option<&str>) -> Elsewhere {
    let there = customer(id);
    let (named, other_customer) = store.customer_there(bill_id, there);
    let holder = there.filter(|_| named || other_customer).map(|id| {
        let copied = || crate::shop::look(store, |c| c.rows("SELECT name FROM shop_clients WHERE id = ?1", [id], |r| r.get::<_, Option<String>>(0))).ok()?.with_states().1.pop()?;
        store.name_of(id).or_else(copied).unwrap_or_default()
    });
    Elsewhere { named, other_customer, holder, ..Default::default() }
}

/// The bill itself as the server has it: voided or deleted, another total or discount, a customer that it did
/// not have, or not the one it had. Nothing else is filled in. None: no answer, or a list without the bill (not sent yet, or this
/// login may not see it).
async fn head(api: &Api, token: &str, store: &SqlStore, tenant: &str, bill_id: &str) -> Option<Elsewhere> {
    let q = format!("sales?select=id,totalAmount,discount,voided_at,deleted_at,shopId&tenant_id=eq.{}&id=in.{}&limit=1", enc(tenant), list(&[bill_id]));
    let Ok(Value::Array(found)) = answer(api.get(token, &q).await) else { return None };
    let b = found.first()?;
    let there = |k: &str| b.get(k).is_some_and(|v| !v.is_null());
    let n = |k: &str| crate::wire::scaled(&b[k], 6);
    Some(Elsewhere {
        voided: there("voided_at") || there("deleted_at"),
        edited: n("totalAmount").is_some_and(|t| store.other_money(bill_id, t, n("discount").unwrap_or(0))),
        ..whose(store, bill_id, b["shopId"].as_str())
    })
}

/// What is known of the bill without the server: as far as this PC's copy of the shop's bills knows. Only
/// `voided`, `edited` and whose bill it is are filled in.
pub fn in_copy(store: &SqlStore, bill_id: &str) -> Elsewhere {
    let read = crate::shop::look(store, |c| {
        c.rows("SELECT voided_at IS NOT NULL OR deleted_at IS NOT NULL, totalAmount, discount, shopId FROM shop_sales WHERE id = ?1", [bill_id], |r| {
            Ok((r.get::<_, bool>(0)?, r.get::<_, Option<i64>>(1)?, r.get::<_, Option<i64>>(2)?.unwrap_or(0), r.get::<_, Option<String>>(3)?))
        })
    });
    let lines = lines_edited_in_copy(store, bill_id);
    let Some((voided, total, cut, who)) = read.ok().and_then(|seen| seen.with_states().1.pop()) else {
        return Elsewhere { edited: lines, ..Default::default() };
    };
    let money = total.is_some_and(|t| store.other_money(bill_id, t, cut));
    Elsewhere { voided, edited: lines || money, ..whose(store, bill_id, who.as_deref()) }
}

/// A bill comes into the copy with all its lines or not at all, so how far the copy has come does not
/// matter here.
fn lines_edited_in_copy(store: &SqlStore, bill_id: &str) -> bool {
    let read = crate::shop::look(store, |c| {
        c.rows("SELECT product_id, quantity, rate FROM shop_sale_items WHERE sale_id = ?1 AND deleted_at IS NULL ORDER BY line_no", [bill_id], |r| {
            Ok((r.get::<_, Option<String>>(0)?.unwrap_or_default(), r.get::<_, Option<i64>>(1)?.unwrap_or(0), r.get::<_, Option<i64>>(2)?.unwrap_or(0)))
        })
    });
    read.is_ok_and(|seen| store.other_lines(bill_id, &seen.with_states().1) == Some(true))
}

/// What came back elsewhere: the money and the goods of every return that is not this till's own. False: of one
/// of them the goods are not known, or not all.
async fn back(api: &Api, token: &str, store: &SqlStore, tenant: &str, bill_id: &str, so_far: &SoFar<'_>) -> Result<bool, PullError> {
    let q = format!("sales_returns?select=id,total_amount,deleted_at&tenant_id=eq.{}&sale_id=in.{}&order=id.asc", enc(tenant), list(&[bill_id]));
    let found = rows(answer(api.get(token, &q).await)?)?;
    let found: Vec<(&str, i64)> = found.iter().filter_map(|r| Some((r["id"].as_str()?, crate::wire::scaled(&r["total_amount"], 2).unwrap_or(0)))).filter(|(id, _)| !store.own_return(id)).collect();
    if found.is_empty() {
        return Ok(true);
    }
    let (others, given): (Vec<&str>, Vec<i64>) = found.into_iter().unzip();
    // known already, whatever becomes of the next read: no more than what is left of the bill's money is paid
    so_far.add(|e| e.given = given.iter().sum());
    let q = format!("sales_return_items?select=return_id,product_id,quantity,rate,tax_rate,deleted_at&tenant_id=eq.{}&return_id=in.{}&order=id.asc", enc(tenant), list(&others));
    let lines = rows(answer(api.get(token, &q).await)?)?;
    let goods: Vec<Back> = lines.iter().filter_map(|l| {
        let n = |k: &str, places| crate::wire::scaled(&l[k], places);
        Some(Back { product: l["product_id"].as_str()?.to_string(), qty: n("quantity", 3)?, rate: n("rate", 6).unwrap_or(0), tax_bp: n("tax_rate", 2).unwrap_or(0) })
    }).collect();
    let all = goods.len() == lines.len() && others.iter().all(|id| lines.iter().any(|l| l["return_id"] == *id));
    so_far.add(|e| e.goods = goods);
    Ok(all)
}

/// Asks for all of it at once. Each answer goes into `so_far` as it comes, so what is there counts when the
/// time is over or one read fails. When the bill itself is another one there, the rest is not waited for.
/// Also looks whether the server settles roundings with the last return of a bill, and keeps that.
pub(crate) async fn ask(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, bill_id: &str, so_far: &SoFar<'_>) -> Result<(), PullError> {
    let q = format!("sales?select=gst_mode&tenant_id=eq.{}&id=in.{}&limit=1", enc(tenant), list(&[bill_id]));
    let open = Cell::new(3);
    let said = || {
        open.set(open.get() - 1);
        so_far.add(|e| e.checked = open.get() == 0);
    };
    let all = {
        let store = &*store;
        let bill = async {
            if let Some(b) = head(api, token, store, tenant, bill_id).await {
                so_far.add(|e| {
                    (e.voided, e.named, e.other_customer, e.holder) = (b.voided, b.named, b.other_customer, b.holder.clone());
                    e.edited |= b.edited;
                });
                said();
                if b.other_bill() {
                    return Err(());
                }
            }
            Ok(())
        };
        let lines = async {
            if let Some(other) = edited(api, token, store, tenant, bill_id).await {
                so_far.add(|e| e.edited |= other);
                said();
            }
            Ok(())
        };
        let back = async {
            let got = back(api, token, store, tenant, bill_id, so_far).await;
            if matches!(got, Ok(true)) {
                said();
            }
            Ok(got)
        };
        let way = async { Ok(answer(api.get(token, &q).await)) };
        tokio::try_join!(bill, lines, back, way)
    };
    let Ok((_, _, back, way)) = all else { return Ok(()) };
    let closes = match way {
        // only a list of rows with it says so; anything else says nothing
        Ok(Value::Array(r)) if r.iter().all(|r| r.get("gst_mode").is_some()) => Some("1"),
        Err(PullError::Other(why)) if why.contains("gst_mode") => Some("0"),
        // what it said the last time stands
        _ => None,
    };
    if let Some(v) = closes.filter(|v| store.setting(SERVER_CLOSES).unwrap_or_default() != **v) {
        store.set_setting(SERVER_CLOSES, v).map_err(|e| PullError::Other(format!("the data file on this PC: {e:?}")))?;
    }
    back.map(|_| ())
}
