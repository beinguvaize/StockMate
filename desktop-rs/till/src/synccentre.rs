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
    /// Refused entries are sent again only while somebody is signed in, and not over a payment, a
    /// return or a quantity.
    pub(super) fn may_send_again(&self) -> bool {
        let here = matches!(self.screen, Screen::OpenShift | Screen::Billing | Screen::SyncCentre);
        self.net.is_some() && self.cashier.is_some() && here && self.dialog == Dialog::None && self.qty_edit.is_none()
    }

    /// Not while the server has ended this PC's sign-in: nothing goes until somebody signs in (F8).
    pub(super) fn can_send_again(&self) -> bool {
        self.net.as_ref().is_some_and(|n| n.line() != Line::SignedOut)
    }

    /// The next try by itself, by the PC's clock as it is now.
    pub fn next_try_unix(&self) -> Option<i64> {
        let left = self.net.as_ref()?.next_try?.saturating_duration_since(std::time::Instant::now());
        Some(self.clock.now().unix + (left.as_secs_f64().round() as i64))
    }

    /// Not from the sign-in screen: the list names customers and amounts, so somebody has to be
    /// signed in.
    pub(super) fn open_centre(&mut self) {
        if self.screen == Screen::SyncCentre || !self.may_send_again() {
            return;
        }
        self.sy_back = self.screen;
        self.screen = Screen::SyncCentre;
        self.centre_tab(if self.store.waiting().refused > 0 { SendTab::Refused } else { SendTab::Waiting });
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
        self.sy_seq = self.centre().ok().and_then(|c| c.rows.first().map(|r| r.seq));
    }

    /// The row of the chosen entry. None: it is not in this list any more. Nothing is chosen in its
    /// place, or a second F10 would send another one.
    pub fn centre_row(&self, rows: &[SendRow]) -> Option<usize> {
        rows.iter().position(|r| Some(r.seq) == self.sy_seq)
    }

    fn centre_move(&mut self, by: isize) {
        let Ok(c) = self.centre() else { return };
        let to = self.centre_row(&c.rows).map_or(0, |i| i.saturating_add_signed(by).min(c.rows.len() - 1));
        self.sy_seq = c.rows.get(to).map(|r| r.seq);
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
            Key::Up => self.centre_move(-1),
            Key::Down => self.centre_move(1),
            Key::F(10) if self.sy_tab == SendTab::Refused && self.can_send_again() => {
                if self.centre().is_ok_and(|c| self.centre_row(&c.rows).is_some()) {
                    self.retry_one = self.sy_seq;
                    self.show_toast(Toast::Msg(Msg::RetryOne, String::new()));
                }
            }
            _ => {}
        }
    }

    /// `n`: the entry, not its place: the list may have changed since it was drawn.
    pub(super) fn pick_centre(&mut self, what: &str, n: usize) {
        match what {
            "sync" => self.open_centre(),
            _ if self.screen != Screen::SyncCentre => {}
            "sync-row" => self.sy_seq = Some(n as i64),
            // "Try again" on a card
            _ => {
                self.sy_seq = Some(n as i64);
                self.key_centre(Key::F(10));
            }
        }
    }
}

#[cfg(test)]
#[path = "synccentre_tests.rs"]
mod tests;
