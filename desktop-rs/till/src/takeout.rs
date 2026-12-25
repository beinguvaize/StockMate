//! The page that takes this PC out of the shop, for one that was linked to the wrong shop: F9 on the
//! page with the shop's name and on the last page of the setup, so only before the first bill. The
//! questions to the server and how it goes on after a kill: `bookledger_sync::sync` (`TakeOut`), and what
//! goes from the PC: `bookledger_store::removal`.

use super::*;
use crate::sync::{NotOut, Phase, TakeOut};
use bookledger_store::removal::{self, Removal};

/// What the page shows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Page {
    /// For the owner's email and password.
    Ask = 0,
    Asking = 1,
    /// Not known yet whether it was done. No bill can be made.
    Waiting = 2,
    /// As that, and this PC has no sign-in to ask with.
    SignIn = 3,
    /// The network part did not start.
    Dead = 4,
    Out = 5,
}

impl Till {
    /// At the start, before anything else is on the screen: the till was closed in the middle of it.
    pub fn resume_take_out(&mut self) {
        self.taking_out = true;
        self.screen = Screen::TakeOut;
    }

    pub fn take_out_page(&self) -> Page {
        let net = self.net.as_ref();
        match net.map(|n| &n.take_out) {
            Some(TakeOut::Out) => Page::Out,
            _ if net.is_none_or(|n| n.phase == Phase::Failed) => Page::Dead,
            _ if !self.taking_out => Page::Ask,
            Some(TakeOut::Asking) => Page::Asking,
            Some(TakeOut::Waiting(_)) if net.is_some_and(|n| n.phase == Phase::SignedOut) => Page::SignIn,
            _ => Page::Waiting,
        }
    }

    /// Why it was not done (its number in `takeout.slint`), and the server's or the system's words.
    pub fn take_out_why(&self) -> (i32, String) {
        let Some(net) = &self.net else { return (0, String::new()) };
        match &net.take_out {
            TakeOut::No(_) if self.taking_out || self.no_seen => (0, String::new()),
            TakeOut::No(why) => match why {
                NotOut::SignIn(w) => (1, w.clone()),
                NotOut::OtherShop => (2, String::new()),
                NotOut::NotOwner => (3, String::new()),
                NotOut::HasEntries => (4, String::new()),
                NotOut::AskAgain => (5, String::new()),
                NotOut::NoContact(w) => (6, w.clone()),
                NotOut::Other(w) => (7, w.clone()),
            },
            TakeOut::Waiting(w) => (0, w.clone()),
            _ if net.phase == Phase::Failed => (0, net.error.clone()),
            _ => (0, String::new()),
        }
    }

    /// The server has taken this PC out although something was made on it: how many entries it does not
    /// have. No new bill, shift, return or cancelled bill: it would not take them.
    pub fn taken_out(&self) -> Option<i64> {
        self.store.local_setting(removal::TAKEN_OUT).filter(|v| !v.is_empty())?;
        Some(self.store.send_figures(self.clock.now().unix).map_or(0, |f| f.waiting + f.refused))
    }

    /// Says so, if it is. True: what was asked for is not done.
    pub(super) fn stopped_taken_out(&mut self) -> bool {
        let Some(n) = self.taken_out() else { return false };
        self.set_msg(Msg::TakenOut, n.to_string());
        true
    }

    /// The program ends and the PC is out: this one closes the data file, or Windows does not let it go.
    pub fn close_data(&mut self) {
        self.store = Box::new(crate::store::MemoryStore::sample());
    }

    /// F9 in the setup.
    pub(super) fn open_take_out(&mut self) {
        if !self.net.as_ref().is_some_and(|n| n.linked && n.phase != Phase::Failed) {
            return;
        }
        self.clear_msg();
        self.si_password.clear();
        self.si_field = usize::from(!self.si_email.is_empty());
        self.no_seen = true;
        self.screen = Screen::TakeOut;
    }

    /// After each word from the network thread. True: this page is up, and no other comes in its place.
    pub(super) fn follow_take_out(&mut self) -> bool {
        match self.net.as_ref().map(|n| n.take_out.clone()) {
            Some(TakeOut::Asking | TakeOut::Waiting(_) | TakeOut::Out) if !self.taking_out || self.screen != Screen::TakeOut => {
                self.dialog = Dialog::None;
                self.resume_take_out();
            }
            // the only way back: the server's word, or the question never left
            Some(TakeOut::No(_)) => self.taking_out = false,
            _ => {}
        }
        self.screen == Screen::TakeOut
    }

    pub(super) fn key_take_out(&mut self, k: Key, m: Mods) {
        match (self.take_out_page(), k) {
            (Page::Ask, Key::Esc) => {
                self.leave_shop_sign_in();
                self.show_step();
            }
            (Page::Ask | Page::SignIn, k) => {
                if let Some(who) = self.type_sign_in(k, m) {
                    self.to_submit = Some(who);
                    self.taking_out = true;
                    self.no_seen = false;
                }
            }
            (Page::Out, Key::F(10)) => self.quit = true,
            _ => {}
        }
    }
}

/// The server has taken this PC out: its data go. True: they are gone, and this is a new till. False:
/// it was not taken out, or something was made on it and nothing was deleted. For a
/// till that is ending, or that has not opened its data yet.
pub fn finish(dir: &std::path::Path, key: &crate::secure::KeySource, secrets: &crate::sync::Secrets, now_unix: i64) -> Result<bool, String> {
    if removal::read(dir) != Some(Removal::Done) {
        return Ok(false);
    }
    // something was made here after all: it stays, and the till says so (`Till::taken_out`)
    Ok(removal::finish(dir, key, now_unix, || crate::sync::secret_store(dir, secrets)?.clear())? == removal::Finished::Gone)
}

#[cfg(test)]
#[path = "takeout_tests.rs"]
mod tests;
