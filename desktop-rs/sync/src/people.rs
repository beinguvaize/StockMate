//! The shop's people for the till's sign-in: always the whole list, a few rows. The till does not
//! keep the copy of the whole shop (`shop`), and with a part of the list somebody would be switched
//! off here (`staff::take_list`).

use crate::api::Api;
use crate::clock::Stamp;
use crate::pull::{answer, enc, PullError};
use crate::store::SqlStore;
use bookledger_store::staff::{self, Person, StaffFail};
use serde_json::Value;

const MOST: usize = 1000;

pub async fn read(api: &Api, token: &str, store: &mut SqlStore, tenant: &str, at: Stamp) -> Result<(), PullError> {
    let q = format!("users?select=id,name,roles,status,permissions,deleted_at&tenant_id=eq.{}&order=id.asc&limit={MOST}", enc(tenant));
    let (reply, all) = api.get_counted(token, &q).await;
    let rows = answer(reply)?;
    let rows = rows.as_array().ok_or_else(|| PullError::Other("the answer is not a list".into()))?;
    if all != Some(rows.len() as i64) {
        return Err(PullError::Other(format!("{} of {all:?} people came", rows.len())));
    }
    let list = rows.iter().map(person).collect::<Option<Vec<_>>>().ok_or_else(|| PullError::Other("a person without an id".into()))?;
    staff::take_list(store, &list, at).map_err(|e| match e {
        StaffFail::BadList => PullError::Other("the list of people has no owner".into()),
        e => PullError::Other(format!("the data file on this PC: {e:?}")),
    })
}

fn person(row: &Value) -> Option<Person> {
    let text = |k: &str| row[k].as_str().unwrap_or("").to_string();
    let id = Some(text("id")).filter(|i| !i.is_empty())?;
    let roles = row["roles"].as_array().map(|r| r.iter().filter_map(Value::as_str).map(str::to_owned).collect());
    // as the server decides it (20270213): anything but INACTIVE is on
    let status: String = text("status").split_whitespace().collect::<String>().to_uppercase();
    let name = Some(text("name").trim().to_string()).filter(|n| !n.is_empty()).unwrap_or_else(|| "?".into());
    Some(Person { user_id: id, name, roles: roles.unwrap_or_default(), permissions: Some(row["permissions"].clone()).filter(|p| !p.is_null()), on: row["deleted_at"].is_null() && status != "INACTIVE" })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mock::{Mock, EMAIL, OTHER_EMAIL, PASSWORD, TENANT};
    use crate::store::TillStore;
    use crate::sync::{start, Phase};
    use crate::synccheck::{fast_knobs, key_source, test_spec, wait};
    use serde_json::json;
    use std::time::Duration;

    const MEERA: &str = "aaaaaaaa-0000-4000-8000-000000000001";
    const ANIL: &str = "aaaaaaaa-0000-4000-8000-000000000002";
    const LIMIT: Duration = Duration::from_secs(10);

    fn user(id: &str, name: &str, role: &str) -> Value {
        json!({"id": id, "tenant_id": TENANT, "name": name, "roles": [role], "status": "ACTIVE", "permissions": null, "deleted_at": null})
    }

    #[test]
    fn the_list_comes_and_an_online_sign_in_is_told() {
        let _alone = crate::alone();
        let dir = std::env::temp_dir().join(format!("till-people-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let m = Mock::start(5);
        m.with(|s| {
            s.upsert("users", user(MEERA, "Meera", "OWNER"));
            s.upsert("users", user(ANIL, "Anil", "SALES"));
            s.upsert("users", json!({"id": "x3", "tenant_id": TENANT, "name": "Old", "roles": ["SALES"], "status": "in active", "deleted_at": null}));
        });
        let s = crate::secure::open_till_store(&dir, &key_source(&dir), 0).unwrap();
        assert!(!s.has_shop() && s.cashiers().len() == 3 && s.check_pin(1, "1111"), "the sample ones");
        let h = start(test_spec(&dir, &m.url, fast_knobs()).unwrap()).unwrap();
        h.sign_in(EMAIL.into(), PASSWORD.into());
        assert!(wait(&h, LIMIT, |st| st.phase == Phase::Linked && st.people > 0), "{:?}", h.status());
        let of = |s: &SqlStore| s.people().iter().map(|p| (p.name.clone(), p.on)).collect::<Vec<_>>();
        assert_eq!(of(&s), [("Anil".to_string(), true), ("Meera".into(), true), ("Old".into(), false)]);
        assert!(s.has_shop() && s.cashiers().is_empty(), "nobody has a PIN yet, and the sample ones are gone");
        assert!(!s.check_pin(1, "1111") && s.supervisor_for_pin("9999").is_none());
        assert_eq!(h.status().signed_in.unwrap().user_id(), MEERA);

        // only who it is: the till stays signed in as it was
        let session = std::fs::read(dir.join("session.test")).unwrap();
        h.sign_in(OTHER_EMAIL.into(), "wrong".into());
        assert!(wait(&h, LIMIT, |st| !st.sign_in_error.is_empty() && !st.confirming), "{:?}", h.status());
        assert_eq!((h.status().phase, h.status().signed_in.unwrap().user_id()), (Phase::Linked, MEERA));
        h.sign_in(OTHER_EMAIL.into(), PASSWORD.into());
        assert!(wait(&h, LIMIT, |st| st.signed_in.as_ref().is_some_and(|w| w.user_id() == ANIL)), "{:?}", h.status());
        assert!(h.status().phase == Phase::Linked && h.status().sign_in_error.is_empty());
        assert_eq!(std::fs::read(dir.join("session.test")).unwrap(), session);

        // a part of the list, or none of it, switches nobody off
        for part in [1, 0] {
            m.with(|s| if part == 0 { s.hidden.insert("users".into()); } else { s.row_limit = part; });
            assert!(wait(&h, LIMIT, |st| !st.people_problem.is_empty()), "{:?}", h.status());
            assert_eq!(of(&s).iter().filter(|p| p.1).count(), 2);
            m.with(|s| s.row_limit = 0);
            if part == 1 {
                assert!(wait(&h, LIMIT, |st| st.people_problem.is_empty()), "{:?}", h.status());
            }
        }
        h.stop();
        drop(s);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
