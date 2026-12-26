//! What has already come back on a bill, asked before cash is paid for a return: another till, or the web
//! app, may have taken the goods back. The till knows only its own returns by itself.
//!
//! No answer is an answer too (no internet, a server that is slow, a login that may not read it): the
//! till then goes on as it does offline, and a return too many is refused later (`TILL_RETURN_TOO_MANY`).

use crate::api::Api;
use crate::pull::{answer, enc, PullError};
use crate::store::{Back, Elsewhere, ServerLine, SqlStore, SERVER_CLOSES};
use serde_json::Value;

/// How long the till waits for it.
pub const WAIT: std::time::Duration = std::time::Duration::from_secs(3);

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Returned {
    pub bill_id: String,
    /// Every return that is not this till's own. None: there is no answer.
    pub others: Option<Elsewhere>,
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
/// number may be that of another line. No answer: not known to be.
async fn edited(api: &Api, token: &str, store: &SqlStore, tenant: &str, bill_id: &str) -> bool {
    let q = format!("sale_items?select=line_no,product_id,quantity,rate,deleted_at&tenant_id=eq.{}&sale_id=in.{}&order=id.asc", enc(tenant), list(&[bill_id]));
    let Ok(mut lines) = answer(api.get(token, &q).await).and_then(rows) else { return false };
    lines.sort_by_key(|l| l["line_no"].as_i64());
    let n = |v: &Value| crate::wire::scaled(v, 6);
    let lines: Option<Vec<ServerLine>> = lines.iter().map(|l| Some((l["product_id"].as_str()?.to_string(), n(&l["quantity"])?, n(&l["rate"])?))).collect();
    // a line without a product or a price is none that this PC sent
    lines.is_none_or(|l| store.other_lines(bill_id, &l))
}

/// Is this value of a bill's `shopId` a customer? Blank and WALKIN are none, as in the web app (dayBookView.js).
fn customer(id: &str) -> bool {
    !id.is_empty() && !id.eq_ignore_ascii_case("WALKIN")
}

/// The bill itself as the server has it: voided or deleted, another total or discount, a customer that it did
/// not have. Only these three are filled in. No answer, or no such bill there (it was not sent yet): not known.
async fn head(api: &Api, token: &str, store: &SqlStore, tenant: &str, bill_id: &str) -> Elsewhere {
    let q = format!("sales?select=id,totalAmount,discount,voided_at,deleted_at,shopId&tenant_id=eq.{}&id=in.{}&limit=1", enc(tenant), list(&[bill_id]));
    let Ok(Value::Array(found)) = answer(api.get(token, &q).await) else { return Elsewhere::default() };
    let Some(b) = found.first() else { return Elsewhere::default() };
    let there = |k: &str| b.get(k).is_some_and(|v| !v.is_null());
    let n = |k: &str| crate::wire::scaled(&b[k], 6);
    Elsewhere {
        voided: there("voided_at") || there("deleted_at"),
        edited: n("totalAmount").is_some_and(|t| store.other_money(bill_id, t, n("discount").unwrap_or(0))),
        named: b["shopId"].as_str().is_some_and(customer) && store.walk_in(bill_id),
        ..Default::default()
    }
}

/// What is known of the bill without the server: as far as this PC's copy of the shop's bills knows. Only
/// `voided`, `edited` and `named` are filled in.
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
    Elsewhere { voided, edited: lines || money, named: who.as_deref().is_some_and(customer) && store.walk_in(bill_id), ..Default::default() }
}

/// A bill comes into the copy with all its lines or not at all, so how far the copy has come does not
/// matter here.
fn lines_edited_in_copy(store: &SqlStore, bill_id: &str) -> bool {
    let read = crate::shop::look(store, |c| {
        c.rows("SELECT product_id, quantity, rate FROM shop_sale_items WHERE sale_id = ?1 AND deleted_at IS NULL ORDER BY line_no", [bill_id], |r| {
            Ok((r.get::<_, Option<String>>(0)?.unwrap_or_default(), r.get::<_, Option<i64>>(1)?.unwrap_or(0), r.get::<_, Option<i64>>(2)?.unwrap_or(0)))
        })
    });
    read.is_ok_and(|seen| store.other_lines(bill_id, &seen.with_states().1))
}

/// Also looks whether the server settles roundings with the last return of a bill, and keeps that.
pub(crate) async fn ask(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, bill_id: &str) -> Result<Elsewhere, PullError> {
    let q = format!("sales_returns?select=id,total_amount,deleted_at&tenant_id=eq.{}&sale_id=in.{}&order=id.asc", enc(tenant), list(&[bill_id]));
    let way = format!("sales?select=gst_mode&tenant_id=eq.{}&id=in.{}&limit=1", enc(tenant), list(&[bill_id]));
    let (head, (found, way)) = {
        let bill = async {
            let (lines, head) = (edited(api, token, store, tenant, bill_id), head(api, token, store, tenant, bill_id));
            tokio::pin!(lines, head);
            let (lines, head) = tokio::select! {
                head = &mut head => if head.other_bill() { return head } else { (lines.await, head) },
                lines = &mut lines => (lines, head.await),
            };
            Elsewhere { edited: lines || head.edited, ..head }
        };
        let back = async { tokio::join!(api.get(token, &q), api.get(token, &way)) };
        tokio::pin!(bill, back);
        tokio::select! {
            // what the bill itself says stands, also when the other two are late or fail
            head = &mut bill => if head.other_bill() { return Ok(head) } else { (head, back.await) },
            back = &mut back => (bill.await, back),
        }
    };
    if head.other_bill() {
        return Ok(head);
    }
    let found = rows(answer(found)?)?;
    let closes = match answer(way) {
        // only a list of rows with it says so; anything else says nothing
        Ok(Value::Array(r)) if r.iter().all(|r| r.get("gst_mode").is_some()) => Some("1"),
        Err(PullError::Other(why)) if why.contains("gst_mode") => Some("0"),
        // what it said the last time stands
        _ => None,
    };
    if let Some(v) = closes.filter(|v| store.setting(SERVER_CLOSES).unwrap_or_default() != **v) {
        store.set_setting(SERVER_CLOSES, v).map_err(|e| PullError::Other(format!("the data file on this PC: {e:?}")))?;
    }
    let found: Vec<(&str, i64)> = found.iter().filter_map(|r| Some((r["id"].as_str()?, crate::wire::scaled(&r["total_amount"], 2).unwrap_or(0)))).filter(|(id, _)| !store.own_return(id)).collect();
    if found.is_empty() {
        return Ok(head);
    }
    let (others, given): (Vec<&str>, Vec<i64>) = found.into_iter().unzip();
    let q = format!("sales_return_items?select=product_id,quantity,rate,tax_rate,deleted_at&tenant_id=eq.{}&return_id=in.{}&order=id.asc", enc(tenant), list(&others));
    let lines = rows(answer(api.get(token, &q).await)?)?;
    let goods = lines.iter().filter_map(|l| {
        let n = |k: &str, places| crate::wire::scaled(&l[k], places);
        Some(Back { product: l["product_id"].as_str()?.to_string(), qty: n("quantity", 3)?, rate: n("rate", 6).unwrap_or(0), tax_bp: n("tax_rate", 2).unwrap_or(0) })
    });
    let goods = goods.collect();
    Ok(Elsewhere { goods, given: given.iter().sum(), ..head })
}
