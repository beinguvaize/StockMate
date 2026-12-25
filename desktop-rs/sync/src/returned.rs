//! What has already come back on a bill, asked before cash is paid for a return: another till, or the web
//! app, may have taken the goods back. The till knows only its own returns by itself.
//!
//! No answer is an answer too (no internet, a server that is slow, a login that may not read it): the
//! till then goes on as it does offline, and a return too many is refused later (`TILL_RETURN_TOO_MANY`).

use crate::api::Api;
use crate::pull::{answer, enc, PullError};
use crate::store::{Elsewhere, ServerLine, SqlStore, SERVER_CLOSES};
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

/// The same without the server: as far as this PC's copy of the shop's bills knows. A bill comes into the
/// copy with all its lines or not at all, so how far the copy has come does not matter here.
pub fn edited_in_copy(store: &SqlStore, bill_id: &str) -> bool {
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
    let (found, way, edited) = tokio::join!(api.get(token, &q), api.get(token, &way), edited(api, token, store, tenant, bill_id));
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
        return Ok(Elsewhere { edited, ..Default::default() });
    }
    let (others, given): (Vec<&str>, Vec<i64>) = found.into_iter().unzip();
    let q = format!("sales_return_items?select=product_id,quantity,deleted_at&tenant_id=eq.{}&return_id=in.{}&order=id.asc", enc(tenant), list(&others));
    let lines = rows(answer(api.get(token, &q).await)?)?;
    let goods = lines.iter().filter_map(|l| Some((l["product_id"].as_str()?.to_string(), crate::wire::scaled(&l["quantity"], 3)?))).collect();
    Ok(Elsewhere { goods, given: given.iter().sum(), edited })
}
