//! The sync centre (mockups sync-01 to sync-07): what waits on this PC, what the server refused and
//! why, what went today, and how the line to the server is. It only shows and asks; the network
//! thread does the sending.

use super::*;
use crate::sync::Phase;
use bookledger_store::sending::{SendFigures, SendRow, SendTab};

/// More are not drawn; the page says how many there are.
pub const SHOWN: usize = 200;

/// The line to the server, for the page.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Line {
    Good = 0,
    NoContact = 1,
    /// It answers, but does not take the entries now.
    Busy = 2,
    /// It said something that sending again does not put right.
    Stopped = 3,
    /// It ended this PC's sign-in, or somebody of another shop signed in.
    SignedOut = 4,
}

pub struct Centre {
    pub figures: SendFigures,
    pub rows: Vec<SendRow>,
}

impl NetView {
    pub fn line(&self) -> Line {
        match self.phase {
            p if p.needs_sign_in() => Line::SignedOut,
            Phase::Failed => Line::Stopped,
            _ if !self.stopped.is_empty() => Line::Stopped,
            // nothing was tried yet in this run
            Phase::Starting => Line::Good,
            _ if !self.online => Line::NoContact,
            _ if !self.error.is_empty() => Line::Busy,
            _ => Line::Good,
        }
    }
}

impl Till {
    /// Not from the sign-in screen: the list names customers and amounts, so somebody has to be
    /// signed in.
    pub(super) fn open_centre(&mut self) {
        let here = matches!(self.screen, Screen::OpenShift | Screen::Billing) && self.dialog == Dialog::None && self.qty_edit.is_none();
        if self.net.is_none() || !here {
            return;
        }
        self.sy_back = self.screen;
        self.screen = Screen::SyncCentre;
        self.sy_tab = if self.store.waiting().refused > 0 { SendTab::Refused } else { SendTab::Waiting };
        self.sy_cur = 0;
        self.clear_msg();
    }

    /// What the page shows now. Err: it could not be read from the till's data.
    pub fn centre(&self) -> Result<Centre, StoreError> {
        let now = self.clock.now();
        let midnight = now.unix - (now.unix + self.clock.offset_minutes() * 60).rem_euclid(86_400);
        Ok(Centre { figures: self.store.send_figures(midnight)?, rows: self.store.send_list(self.sy_tab, midnight, self.clock.offset_minutes(), SHOWN)? })
    }

    pub(super) fn centre_tab(&mut self, tab: SendTab) {
        self.sy_tab = tab;
        self.sy_cur = 0;
    }

    // F10, not Enter: a barcode scanner sends Enter
    pub(super) fn key_centre(&mut self, k: Key) {
        let line = self.net.as_ref().map_or(Line::Good, NetView::line);
        match k {
            Key::Esc => self.screen = self.sy_back,
            Key::F(2) => self.centre_tab(SendTab::Waiting),
            Key::F(3) => self.centre_tab(SendTab::Refused),
            Key::F(4) => self.centre_tab(SendTab::Sent),
            Key::F(5) if line != Line::SignedOut => {
                self.wake = true;
                self.read_now = true;
            }
            Key::F(8) if line == Line::SignedOut => {
                // the bill in progress stays, as when the till is locked
                self.lock();
                self.open_shop_sign_in();
            }
            Key::Up => self.sy_cur = self.sy_cur.saturating_sub(1),
            Key::Down => self.sy_cur = (self.sy_cur + 1).min(self.centre().map_or(0, |c| c.rows.len()).saturating_sub(1)),
            Key::F(10) if self.sy_tab == SendTab::Refused => {
                if let Some(seq) = self.centre().ok().and_then(|c| c.rows.get(self.sy_cur).map(|r| r.seq)) {
                    self.retry_one = Some(seq);
                    self.show_toast(Toast::Msg(Msg::RetryOne, String::new()));
                }
            }
            _ => {}
        }
    }

    pub(super) fn pick_centre(&mut self, what: &str, i: usize) {
        match what {
            "sync" => self.open_centre(),
            _ if self.screen != Screen::SyncCentre => {}
            "sync-row" => self.sy_cur = i,
            // "Try again" on a card
            _ => {
                self.sy_cur = i;
                self.key_centre(Key::F(10));
            }
        }
    }
}

#[cfg(test)]
#[path = "synccentre_tests.rs"]
mod tests;
