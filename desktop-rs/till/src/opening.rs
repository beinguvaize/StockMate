//! Opens the till's data beside the window, so that the cashier sees what is going on: after
//! a crash or a power cut the whole file is checked first, which takes seconds on a big file
//! or a slow disk.

use crate::secure::{open_till_store, KeySource, OpenFail};
use crate::store::SqlStore;
use crate::TillWindow;
use slint::ComponentHandle;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::mpsc::{channel, Receiver, RecvTimeoutError};
use std::time::Duration;

/// A start that is done by then shows no "Checking" screen: it would only flash.
pub const QUICK: Duration = Duration::from_millis(300);

pub type Opened = Result<SqlStore, OpenFail>;

pub struct Opening(Receiver<Opened>);

impl Opening {
    pub fn start(dir: PathBuf, src: KeySource, now_unix: i64) -> Result<Opening, OpenFail> {
        let (tx, rx) = channel();
        std::thread::Builder::new()
            .name("till-open".into())
            .spawn(move || {
                // nobody waits any more: the store is closed again here
                let _ = tx.send(open_till_store(&dir, &src, now_unix));
            })
            .map_err(|e| OpenFail::Io(format!("could not start opening the data: {e}")))?;
        Ok(Opening(rx))
    }

    /// The store, if it is open within `limit`. None = still at it.
    pub fn wait(&self, limit: Duration) -> Option<Opened> {
        match self.0.recv_timeout(limit) {
            Ok(r) => Some(r),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => Some(Err(OpenFail::Io("opening the data stopped unexpectedly".into()))),
        }
    }
}

/// Shows the "Checking" screen until the data is open, then goes on with it, once. The timer
/// must live as long as the window does.
pub fn checking(win: &TillWindow, opening: Rc<Opening>, go_on: impl FnOnce(&TillWindow, Opened) + 'static) -> Rc<slint::Timer> {
    crate::ui::show_checking(win);
    let timer = Rc::new(slint::Timer::default());
    let (win, me, mut go_on) = (win.as_weak(), Rc::downgrade(&timer), Some(go_on));
    timer.start(slint::TimerMode::Repeated, Duration::from_millis(30), move || {
        let (Some(win), Some(opened)) = (win.upgrade(), opening.wait(Duration::ZERO)) else { return };
        me.upgrade().iter().for_each(|t| t.stop());
        if let Some(go_on) = go_on.take() {
            go_on(&win, opened);
            win.invoke_refocus();
        }
    });
    timer
}
