//! Taking this PC out of the shop (`till_unregister`), when it was linked to the wrong one. What is kept
//! on the PC meanwhile, and what goes from it: `bookledger_store::removal`.
//!
//! * The shop's owner signs in for it, with the password. That sign-in is used for this only and is not
//!   kept: the till stays signed in as it is until the PC is out.
//! * Before the server is asked, "begun" is on the disk. From then on nothing else is sent and no
//!   bill is made, also after a restart, until the server has said what came of it.
//! * An answer that was lost: the same question again, which changes nothing the second time. Only
//!   "it is still in the shop" ends it without a removal. Silence never does.
//! * A question that surely never left changed nothing: all is as before.

use super::*;
use crate::api::Reply;
use bookledger_store::removal::{self, Removal};

/// How it stands, for the screens.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum TakeOut {
    #[default]
    None,
    /// The password is checked and the server asked.
    Asking,
    /// It may have been done or not: the server is asked again. The last problem, in its own words.
    Waiting(String),
    /// Not done, and nothing has changed.
    No(NotOut),
    /// The PC is out. The till has to end now: `removal::finish`.
    Out,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum NotOut {
    /// The password or the login was not accepted (the server's words).
    SignIn(String),
    /// A person of another shop.
    OtherShop,
    NotOwner,
    /// The PC has made something, or something waits on it.
    HasEntries,
    /// It was asked before the till was closed, and the PC is still in the shop. The owner has to
    /// sign in once more if it is to go.
    AskAgain,
    NoContact(String),
    Other(String),
}

/// So long is waited for the sign-outs, after the PC is out.
const SIGN_OUT: Duration = Duration::from_secs(10);

enum Answer {
    Out,
    /// Nothing was changed, for sure.
    Still(NotOut),
    /// This question was refused as it is; an earlier one may have been answered with yes.
    Refused(String),
    NeverLeft(String),
    Unclear(String),
    /// The sign-in it was asked with is not accepted any more.
    Expired,
}

fn read(r: &Reply) -> Answer {
    let v = match classify_plain(r) {
        Ok(v) => v,
        Err(Outcome::NeverLeft(w)) => return Answer::NeverLeft(w),
        Err(Outcome::Auth(_)) => return Answer::Expired,
        Err(Outcome::Stop(w)) => return Answer::Refused(w),
        Err(Outcome::Retry(w)) => return Answer::Unclear(w),
        Err(_) => return Answer::Unclear("an answer that does not fit the question".into()),
    };
    let reason = v["reason"].as_str().unwrap_or("");
    match (v["ok"].as_bool(), v["removed"].as_bool(), v["registered"].as_bool()) {
        (Some(true), Some(true), _) => Answer::Out,
        (Some(false), _, Some(true)) => Answer::Still(match reason {
            "not_owner" => NotOut::NotOwner,
            "has_entries" => NotOut::HasEntries,
            "reauth_required" => NotOut::AskAgain,
            other => NotOut::Other(other.into()),
        }),
        // the server does not know this PC in this shop, so it did not take it out either
        (Some(false), _, Some(false)) => Answer::Still(NotOut::Other(reason.into())),
        _ => Answer::Unclear("an answer that this till does not know".into()),
    }
}

/// While it is going on: [`Worker::out`].
pub(super) struct Going {
    /// A question may have reached the server.
    asked: bool,
    /// The owner's sign-in for this. Not after a restart.
    owner: Option<String>,
    pub(super) out: bool,
}

impl Worker {
    /// At the start: was the till closed in the middle of it?
    pub(super) fn resume_take_out(&mut self) {
        self.going = match removal::read(&self.spec.dir) {
            None => return,
            // `finish` has not run, or could not: nothing else goes on
            Some(Removal::Done) => Some(Going { asked: true, owner: None, out: true }),
            Some(Removal::Begun) => Some(Going { asked: true, owner: None, out: false }),
        };
        let out = self.going.as_ref().is_some_and(|g| g.out);
        self.say_take_out(if out { TakeOut::Out } else { TakeOut::Waiting(String::new()) });
    }

    fn say_take_out(&self, t: TakeOut) {
        set(&self.st, |s| {
            s.sending = None;
            s.take_out = t;
        });
    }

    /// The owner has typed the password.
    pub(super) async fn take_out(&mut self, email: &str, password: &str) {
        if self.going.as_ref().is_some_and(|g| g.out) {
            return self.say_take_out(TakeOut::Out);
        }
        self.say_take_out(TakeOut::Asking);
        let no = match self.may_take_out(email, password).await {
            Ok(token) => {
                match &mut self.going {
                    Some(g) => g.owner = Some(token),
                    None => self.going = Some(Going { asked: false, owner: Some(token), out: false }),
                }
                return self.ask_take_out().await;
            }
            Err(no) => no,
        };
        // one that is going on goes on
        self.say_take_out(match (&self.going, no) {
            (Some(_), NotOut::SignIn(w) | NotOut::NoContact(w) | NotOut::Other(w)) => TakeOut::Waiting(w),
            (Some(_), _) => TakeOut::Waiting("this sign-in cannot take it out".into()),
            (None, no) => TakeOut::No(no),
        });
    }

    /// The owner's access token, once "begun" is on the disk.
    async fn may_take_out(&mut self, email: &str, password: &str) -> Result<String, NotOut> {
        let (token, _) = self.auth.for_once(&self.api, email, password).await.map_err(|e| match SignInNo::of(&e) {
            SignInNo::Wrong => NotOut::SignIn(e.to_string()),
            SignInNo::NoAnswer => NotOut::NoContact(e.to_string()),
            // the server is there, and could not or would not check it: no word about the password
            _ => NotOut::Other(e.to_string()),
        })?;
        let ok = self.same_shop(&token).await.and_then(|()| self.begin());
        if ok.is_err() {
            let _ = self.api.sign_out(&token).await;
        }
        ok.map(|()| token)
    }

    /// The server answers "device unknown" for a PC of another shop: so first, whose login is it?
    async fn same_shop(&self, token: &str) -> Result<(), NotOut> {
        let v = self.device_status(token).await.map_err(NotOut::NoContact)?;
        let s = link::parse_status(&v).map_err(|e| NotOut::Other(e.to_string()))?;
        if self.link.tenant_id != s.tenant_id { Err(NotOut::OtherShop) } else { Ok(()) }
    }

    async fn device_status(&self, token: &str) -> Result<Value, String> {
        let body = format!("{{\"p_device_id\":{}}}", wire::js(&self.link.device_id));
        match classify_plain(&self.api.rpc(token, "till_status", &body).await) {
            Ok(v) => Ok(v),
            Err(Outcome::NeverLeft(w) | Outcome::Retry(w) | Outcome::Stop(w) | Outcome::Auth(w)) => Err(w),
            Err(_) => Err("an answer that does not fit the question".into()),
        }
    }

    fn begin(&self) -> Result<(), NotOut> {
        if self.going.is_some() {
            return Ok(());
        }
        match removal::entries(self.store.conn()) {
            Ok(0) => {}
            Ok(_) => return Err(NotOut::HasEntries),
            Err(e) => return Err(NotOut::Other(format!("the data file on this PC: {e}"))),
        }
        removal::write(&self.spec.dir, Removal::Begun).map_err(|e| {
            // it may be there all the same
            let _ = removal::clear(&self.spec.dir);
            NotOut::Other(format!("the data folder on this PC: {e}"))
        })
    }

    /// Asks once, and does what follows from the answer.
    pub(super) async fn ask_take_out(&mut self) {
        let Some(g) = &self.going else { return };
        let (asked, owner) = (g.asked, g.owner.clone());
        let token = match &owner {
            Some(t) => t.clone(),
            None => match self.token().await {
                Ok(t) => t,
                Err(Burst::Offline(w) | Burst::Stop(w) | Burst::SignedOut(w)) => return self.say_take_out(TakeOut::Waiting(w)),
                Err(Burst::Done) => return,
            },
        };
        let body = format!("{{\"p_device_id\":{}}}", wire::js(&self.link.device_id));
        let mut answer = read(&self.api.rpc(&token, "till_unregister", &body).await);
        if let (Answer::Refused(w), true) = (&answer, asked) {
            // an earlier question may have been answered with yes
            answer = match self.device_status(&token).await {
                Ok(v) => match v.pointer("/device/kind").and_then(Value::as_str) {
                    Some("REMOVED") => Answer::Out,
                    Some(_) => Answer::Still(NotOut::Other(w.clone())),
                    None => Answer::Unclear(w.clone()),
                },
                Err(e) => Answer::Unclear(e),
            };
        }
        match answer {
            Answer::Out => self.is_out(&token).await,
            Answer::Still(why) => self.is_in(&token, why).await,
            Answer::Refused(w) => self.is_in(&token, NotOut::Other(w)).await,
            Answer::NeverLeft(w) if !asked => self.is_in(&token, NotOut::NoContact(w)).await,
            Answer::NeverLeft(w) => self.say_take_out(TakeOut::Waiting(w)),
            Answer::Unclear(w) => {
                self.may_be_out();
                self.say_take_out(TakeOut::Waiting(w));
            }
            Answer::Expired => {
                // not carried out; the next question goes out with the till's own sign-in
                if owner.is_none() {
                    self.auth.expire(&token).await;
                }
                self.may_be_out();
                if let Some(g) = &mut self.going {
                    g.owner = None;
                }
                self.say_take_out(TakeOut::Waiting("the sign-in was not accepted".into()));
            }
        }
    }

    /// The PC is out although no removal is going on here: a question that was held up on the way was
    /// carried out later, or it was done from elsewhere. Some(..): the round ends.
    pub(super) async fn taken_out_by_now(&mut self, token: &str, v: &Value) -> Option<Burst> {
        // of another shop, or an answer that cannot be read: what follows says so
        let ours = link::parse_status(v).is_ok_and(|s| link::check_tenant(&self.store, &s.tenant_id).is_ok());
        let kind = v.pointer("/device/kind").and_then(Value::as_str);
        if !ours || kind.is_none() {
            return None;
        }
        let known = self.store.setting(removal::TAKEN_OUT).is_some_and(|v| !v.is_empty());
        if kind != Some("REMOVED") {
            // back in the shop
            if known {
                if let Err(e) = self.store.set_setting(removal::TAKEN_OUT, "") {
                    return Some(Burst::Stop(format!("the data file on this PC: {e:?}")));
                }
            }
            return None;
        }
        self.status_done = false;
        let why = || "this PC was taken out of the shop".to_string();
        match removal::entries(self.store.conn()) {
            Ok(0) => {
                self.is_out(token).await;
                return Some(Burst::Stop(why()));
            }
            Ok(_) if known => {}
            Ok(_) => {
                if let Err(e) = self.store.set_setting(removal::TAKEN_OUT, "1") {
                    return Some(Burst::Stop(format!("the data file on this PC: {e:?}")));
                }
            }
            Err(e) => return Some(Burst::Stop(format!("the data file on this PC: {e}"))),
        }
        set(&self.st, |s| {
            s.phase = Phase::Linked;
            s.linked = true;
            s.online = true;
        });
        Some(Burst::Stop(why()))
    }

    fn may_be_out(&mut self) {
        if let Some(g) = &mut self.going {
            g.asked = true;
        }
    }

    async fn is_out(&mut self, token: &str) {
        self.may_be_out();
        if let Err(e) = removal::write(&self.spec.dir, Removal::Done) {
            // the server says it again next time
            return self.say_take_out(TakeOut::Waiting(format!("the data folder on this PC: {e}")));
        }
        // If these do not get through: the sign-in goes from this PC all the same.
        let _ = tokio::time::timeout(SIGN_OUT, async {
            let own = self.auth.token(&self.api).await.ok().filter(|t| t != token);
            for t in own.iter().map(String::as_str).chain([token]) {
                let _ = self.api.sign_out(t).await;
            }
        })
        .await;
        let _ = self.auth.forget().await;
        self.going = Some(Going { asked: true, owner: None, out: true });
        self.say_take_out(TakeOut::Out);
    }

    async fn is_in(&mut self, token: &str, why: NotOut) {
        if let Err(e) = removal::clear(&self.spec.dir) {
            return self.say_take_out(TakeOut::Waiting(format!("the data folder on this PC: {e}")));
        }
        if self.going.take().is_some_and(|g| g.owner.is_some()) {
            let _ = self.api.sign_out(token).await;
        }
        self.say_take_out(TakeOut::No(why));
    }

    /// Nothing else goes on until the answer is there. True: the till is closing.
    pub(super) async fn wait_take_out(&mut self, rx: &mut UnboundedReceiver<Cmd>, pause: &mut Backoff) -> bool {
        let Some(g) = &self.going else { return false };
        let nobody = g.owner.is_none() && !self.auth.has_session();
        let c = if g.out || nobody {
            if nobody && !g.out {
                set(&self.st, |s| s.phase = Phase::SignedOut);
            }
            Some(rx.recv().await.unwrap_or(Cmd::Quit))
        } else {
            self.wait(rx, pause.next(), true).await
        };
        match c {
            Some(Cmd::Quit) => return true,
            Some(Cmd::TakeOut { email, password }) => self.take_out(&email, &password).await,
            _ if !nobody => self.ask_take_out().await,
            _ => {}
        }
        false
    }
}

#[cfg(test)]
#[path = "takeout_tests.rs"]
mod tests;
