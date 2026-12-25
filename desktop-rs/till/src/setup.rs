//! The first start of a till that belongs to a shop: sign in and link, the shop's data, the PINs, the
//! printer, the backup drive (mockups setup-01 to setup-18). Each step uses the screen that the till has
//! for it anyway; here is only which one comes next, and that it is kept: a till that was closed in
//! the middle comes back at the same step.
//!
//! The first three cannot be skipped: without them nobody can make a bill, or it would hold what the shop does not
//! sell. A bill needs neither a printer nor a backup.

use super::*;

const KEY: &str = "setup_step";
const DONE: &str = "done";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
    Link = 1,
    Data = 2,
    Pins = 3,
    Printer = 4,
    Backup = 5,
    Ready = 6,
}

impl Step {
    const ALL: [(Step, &'static str); 6] =
        [(Step::Link, "link"), (Step::Data, "data"), (Step::Pins, "pins"), (Step::Printer, "printer"), (Step::Backup, "backup"), (Step::Ready, "ready")];

    fn name(self) -> &'static str {
        Step::ALL[self as usize - 1].1
    }
}

impl Till {
    /// At the start: goes on where it was closed. Only with a server; without one there is no shop.
    pub fn resume_setup(&mut self) {
        let kept = self.store.local_setting(KEY);
        let Some(step) = Step::ALL.iter().find(|s| Some(s.1) == kept.as_deref()).map(|s| s.0) else { return };
        match self.screen {
            Screen::SignIn => {
                self.setup = Some(step);
                self.show_step();
            }
            // it comes after that
            Screen::TakeOut => self.setup = Some(step),
            _ => {}
        }
    }

    /// The till has never been linked.
    pub(super) fn begin_setup(&mut self) {
        if self.setup.is_none() && self.store.local_setting(KEY).is_none() {
            self.go_step(Step::Link);
        }
    }

    fn go_step(&mut self, step: Step) {
        // if it cannot be kept, the next start begins at the step before
        if let Err(e) = self.store.save_local_setting(KEY, step.name()) {
            eprintln!("bookledger till: the setup step was not kept: {e:?}");
        }
        self.setup = Some(step);
        self.show_step();
    }

    pub(super) fn show_step(&mut self) {
        self.clear_msg();
        self.setup_tested = None;
        match self.setup {
            Some(Step::Link) => {
                self.si_confirm = false;
                self.screen = Screen::ShopSignIn;
            }
            Some(Step::Pins) => {
                if !self.pins_after_sign_in() {
                    // closed in the middle, or more than some minutes ago: the password once more
                    self.si_confirm = true;
                    self.si_field = usize::from(!self.si_email.is_empty());
                    self.screen = Screen::ShopSignIn;
                }
            }
            Some(Step::Printer) => {
                self.load_printer_form();
                if self.pform.kind == 0 && !self.pform.printers.is_empty() {
                    self.pform.kind = 1;
                }
                self.screen = Screen::Setup;
            }
            Some(Step::Backup) => match &self.backup {
                // it has a place: chosen just before the till was closed
                Some(b) if b.chosen => self.go_step(Step::Ready),
                Some(b) if b.broken.is_none() => {
                    self.bk_back = Screen::SignIn;
                    (self.bk_pick, self.bk_pin) = (false, None);
                    if self.may_change_drive(false) {
                        self.pick_drive();
                    }
                    self.screen = Screen::Backups;
                }
                _ => self.go_step(Step::Ready),
            },
            Some(Step::Data | Step::Ready) => self.screen = Screen::Setup,
            None => {}
        }
    }

    /// After each word from the network thread.
    pub(super) fn follow_setup(&mut self) {
        use crate::sync::Phase;
        let (Some(step), Some(v)) = (self.setup, &self.net) else { return };
        if self.screen == Screen::TakeOut {
            return;
        }
        if !v.ready && v.phase != Phase::Failed {
            return;
        }
        let ended = v.phase.needs_sign_in();
        match step {
            Step::Link if v.linked => {
                self.go_step(Step::Data);
                self.follow_setup();
            }
            // it stays until somebody has read whose shop it is
            Step::Data if self.data_is_here() => self.screen = Screen::Setup,
            Step::Data if ended => {
                if self.screen != Screen::ShopSignIn {
                    self.screen = Screen::ShopSignIn;
                }
            }
            Step::Data => self.screen = Screen::Setup,
            Step::Pins if self.screen == Screen::SignIn => self.show_step(),
            _ => {}
        }
    }

    /// The shop's people and products are on this PC.
    pub fn data_is_here(&self) -> bool {
        self.net.as_ref().is_some_and(|v| v.pulls > 0 && v.people > 0)
    }

    /// The PINs that must be there before it goes on: somebody's, and the owner's if an owner signed in.
    fn pins_missing(&self) -> Option<Msg> {
        if self.staff.rows.iter().any(|p| p.rights.owner()) && !self.staff.rows.iter().any(|p| p.rights.owner() && p.has_pin) {
            return Some(Msg::OwnerPinFirst);
        }
        self.cashiers.is_empty().then_some(Msg::OnePinFirst)
    }

    /// F10 on the list of PINs.
    pub(super) fn pins_done(&mut self) {
        match self.pins_missing() {
            Some(why) => self.set_msg(why, ""),
            None => {
                self.forget_open_list();
                self.setup_fresh = true;
                self.go_step(Step::Printer);
            }
        }
    }

    /// The list was open too long, in the middle of the setup.
    pub(super) fn pins_again(&mut self) {
        self.forget_open_list();
        self.show_step();
    }

    pub(super) fn drive_done(&mut self) {
        (self.bk_pick, self.bk_pin) = (false, None);
        self.bk_drop = self.bk_busy;
        self.go_step(Step::Ready);
    }

    fn after_printer(&mut self) {
        self.go_step(if self.setup_left { Step::Ready } else { Step::Backup });
    }

    /// "EPSON TM-T82, 80 mm", for the last page.
    pub fn printer_words(&self) -> String {
        let s = self.store.print_settings();
        let place = match &s.target {
            Target::None => return String::new(),
            Target::Windows(n) => n.clone(),
            Target::Tcp { host, port } => format!("{host}:{port}"),
            Target::Folder(f) => f.clone(),
        };
        format!("{place}, {} mm", if s.paper == Paper::Mm58 { 58 } else { 80 })
    }

    /// F6 on the printer step: does the drawer open?
    fn try_drawer(&mut self) {
        match self.pform.settings() {
            Ok(s) if s.is_set() => {
                self.spool.set_settings(s);
                self.spool.kick();
                self.set_msg(Msg::DrawerTest, "");
            }
            Ok(_) => self.set_msg(Msg::NoPrinter, ""),
            Err((msg, f)) => {
                self.pform.field = f;
                self.set_msg(msg, "");
            }
        }
    }

    /// The printer on the screen took the test receipt. None: it is not known yet.
    fn test_printed(&self) -> Option<bool> {
        let now = self.pform.settings().ok().map(|s| s.target);
        let Some((_, number)) = self.setup_tested.as_ref().filter(|t| Some(&t.0) == now.as_ref()) else { return Some(false) };
        let st = self.spool.status();
        if st.printer.is_some() {
            Some(false)
        } else if st.tested >= *number {
            Some(true)
        } else {
            (st.pending == 0).then_some(false)
        }
    }

    pub(super) fn key_setup(&mut self, k: Key, m: Mods) {
        match (self.setup, k) {
            (Some(Step::Data), Key::F(5)) => self.read_now = true,
            (Some(Step::Data), Key::F(10)) if self.data_is_here() => self.go_step(Step::Pins),
            (Some(Step::Data), Key::F(9)) if self.data_is_here() => self.open_take_out(),
            (Some(Step::Ready), Key::F(9)) => self.open_take_out(),
            (Some(Step::Printer), Key::F(4)) => {
                // what was tried and not saved is undone
                self.spool.set_settings(self.store.print_settings());
                self.after_printer();
            }
            (Some(Step::Printer), Key::F(3)) => {
                if let Ok(v) = crate::transport::installed_printers() {
                    self.pform.pick = self.pform.pick.min(v.len().saturating_sub(1));
                    self.pform.printers = v;
                }
            }
            (Some(Step::Printer), Key::F(6)) => self.try_drawer(),
            (Some(Step::Printer), Key::F(10)) => {
                if self.pform.kind == 0 {
                    self.set_msg(Msg::ChooseOrLater, "");
                } else if self.pform.settings().is_ok() && self.test_printed() != Some(true) {
                    self.set_msg(if self.test_printed().is_none() { Msg::TestRuns } else { Msg::TestFirst }, "");
                } else if self.save_printer_form() {
                    self.after_printer();
                }
            }
            // a scanner sends Enter, and Esc has nowhere to go
            (Some(Step::Printer), Key::Enter | Key::Esc) => {}
            (Some(Step::Printer), k) => {
                self.key_printer(k.clone(), m);
                if self.pform.field == pf::MOTION {
                    self.key_printer(k.clone(), m); // not asked here
                }
            }
            (Some(Step::Ready), Key::F(6)) if !self.printer_set() => {
                self.setup_left = true;
                self.go_step(Step::Printer);
            }
            (Some(Step::Ready), Key::F(3)) if self.backup.as_ref().is_some_and(|b| !b.chosen && b.broken.is_none()) => self.go_step(Step::Backup),
            (Some(Step::Ready), Key::F(1 | 10)) => {
                if let Err(e) = self.store.save_local_setting(KEY, DONE) {
                    eprintln!("bookledger till: the end of the setup was not kept: {e:?}");
                }
                self.setup = None;
                self.pin_step = false;
                self.pin.clear();
                self.clear_msg();
                self.screen = Screen::SignIn;
            }
            _ => {}
        }
    }
}

#[cfg(test)]
#[path = "setup_tests.rs"]
pub(crate) mod tests;
