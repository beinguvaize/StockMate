//! Bridge between the controller (`app::Till`) and the Slint window: decodes keys,
//! copies state into the `S` global after every event, keeps focus where it belongs,
//! and runs the 4-second toast timer.

use crate::app::{BackupAsk, Banner, Dialog, Key, Mods, NetView, PayResult, Msg, Screen, SyncDemo, Till, Toast};
use crate::backup::BackupFail;
use crate::backups::{BackupView, Backups};
use crate::bill::{format_qty, MILLI};
use crate::clock::Stamp;
use crate::secure::OpenFail;
use crate::store::{Method, SendState};
use crate::{BillRow, CopyRow, DriveRow, CartRow, CashierRow, CountRow, CustRow, DropRow, HeldRow, MethodRow, MomentRow, PersonRow, RcptWords, RetRow, SendRow, SplitRow, TillWindow, S};
use slint::platform::Key as SK;
use slint::{ComponentHandle, ModelRc, SharedString, VecModel};
use std::cell::{Cell, RefCell};
use std::rc::Rc;

/// Turns the text Slint puts in a key event into a till key.
pub fn decode(text: &str) -> Key {
    let named: [(SK, Key); 22] = [
        (SK::Return, Key::Enter),
        (SK::Escape, Key::Esc),
        (SK::Tab, Key::Tab),
        (SK::Backtab, Key::BackTab),
        (SK::UpArrow, Key::Up),
        (SK::DownArrow, Key::Down),
        (SK::LeftArrow, Key::Left),
        (SK::RightArrow, Key::Right),
        (SK::Backspace, Key::Backspace),
        (SK::Delete, Key::Delete),
        (SK::F1, Key::F(1)),
        (SK::F2, Key::F(2)),
        (SK::F3, Key::F(3)),
        (SK::F4, Key::F(4)),
        (SK::F5, Key::F(5)),
        (SK::F6, Key::F(6)),
        (SK::F7, Key::F(7)),
        (SK::F8, Key::F(8)),
        (SK::F9, Key::F(9)),
        (SK::F10, Key::F(10)),
        (SK::F11, Key::F(11)),
        (SK::F12, Key::F(12)),
    ];
    for (sk, k) in named {
        if SharedString::from(sk).as_str() == text {
            return k;
        }
    }
    if text == "\r" {
        return Key::Enter;
    }
    // Any other private-use code point is a Slint special key (Home, Shift, ...).
    let special = text.chars().any(|c| ('\u{F700}'..='\u{F8FF}').contains(&c) || c.is_control());
    if text.is_empty() || special {
        Key::Other
    } else {
        Key::Char(text.to_string())
    }
}

/// Mouse on a control that shows a key: the same as pressing it.
pub fn named_press(name: &str) -> Option<(Key, Mods)> {
    let none = Mods::default();
    let ctrl = Mods { ctrl: true, ..Default::default() };
    Some(match name {
        "Enter" => (Key::Enter, none),
        "Esc" => (Key::Esc, none),
        "Del" => (Key::Delete, none),
        "Space" => (Key::Char(" ".into()), none),
        "Plus" => (Key::Char("+".into()), none),
        "Ctrl+P" => (Key::Char("p".into()), ctrl),
        "Ctrl+W" => (Key::Char("w".into()), ctrl),
        "Ctrl+N" => (Key::Char("n".into()), ctrl),
        "Ctrl+A" => (Key::Char("a".into()), ctrl),
        "Ctrl+L" => (Key::Char("l".into()), ctrl),
        "Ctrl+Shift+B" => (Key::Char("b".into()), Mods { shift: true, ..ctrl }),
        "Ctrl+R" => (Key::Char("r".into()), ctrl),
        f if f.starts_with('F') => (Key::F(f[1..].parse().ok()?), none),
        _ => return None,
    })
}

fn pct(bp: u32) -> String {
    if bp % 100 == 0 {
        format!("{}%", bp / 100)
    } else {
        format!("{}.{}%", bp / 100, (bp % 100) / 10)
    }
}

/// The question before a pay-out names the goods that come back in this many characters, about five lines: with
/// more its buttons would leave the smallest window.
const LIST_CHARS: usize = 240;
/// And one name in this many.
const NAME_CHARS: usize = 80;

/// The first goods that come back, "Sugar 1 kg × 1, ...", and how many are not named.
fn short_list(back: &[(&str, i64)]) -> (String, usize) {
    let mut said = String::new();
    for (i, (name, qty)) in back.iter().enumerate() {
        let name = one_line(name);
        let short = if name.chars().count() > NAME_CHARS { name.chars().take(NAME_CHARS - 1).chain(['…']).collect() } else { name };
        let one = format!("{} × {}", breakable(&short), format_qty(*qty));
        if i > 0 && said.chars().count() + one.chars().count() > LIST_CHARS {
            return (said, back.len() - i);
        }
        if i > 0 {
            said.push_str(", ");
        }
        said.push_str(&one);
    }
    (said, 0)
}

/// A name typed or copied with line breaks in it, in one line.
fn one_line(name: &str) -> String {
    let breaks = |c: char| c.is_control() || matches!(c, '\u{2028}' | '\u{2029}');
    if !name.contains(breaks) {
        return name.to_string();
    }
    name.split(breaks).map(str::trim).filter(|part| !part.is_empty()).collect::<Vec<_>>().join(" ")
}

/// A line breaks between words only: a longer word than this gets places to break that are not seen (U+200B).
const WORD_CHARS: usize = 24;

fn breakable(name: &str) -> String {
    let name = one_line(name);
    // the Indian scripts lie in blocks of 128 with their letters in the same places: a sign stays with its letter,
    // and a letter that is joined to the one before it stays there
    let indian = |c: char| (0x0900..0x0d80).contains(&(c as u32)).then_some(c as u32 & 0x7f);
    let mut out = String::with_capacity(name.len());
    let (mut run, mut last) = (0, ' ');
    for c in name.chars() {
        let starts = c.is_ascii_alphanumeric() || indian(c).is_some_and(|o| (0x05..=0x39).contains(&o));
        let joined = indian(last) == Some(0x4d) || matches!(last, '\u{200c}' | '\u{200d}');
        if c.is_whitespace() {
            run = 0;
        } else if run >= WORD_CHARS && starts && !joined {
            out.push('\u{200b}');
            run = 1;
        } else {
            run += 1;
        }
        out.push(c);
        last = c;
    }
    out
}

fn initials(name: &str) -> String {
    let mut it = name.split_whitespace().filter_map(|w| w.chars().next());
    let a = it.next().map(|c| c.to_uppercase().to_string()).unwrap_or_default();
    let b = it.next().filter(|c| c.is_alphabetic()).map(|c| c.to_uppercase().to_string()).unwrap_or_default();
    format!("{a}{b}")
}

fn model<T: Clone + 'static>(v: Vec<T>) -> ModelRc<T> {
    ModelRc::from(Rc::new(VecModel::from(v)))
}

/// Splits a product name around the typed query, for the amber highlight. Only for
/// plain-ASCII names: an Indic name is never cut inside a cluster.
fn highlight(name: &str, q: &str) -> (String, String, String) {
    let q = q.trim();
    if q.is_empty() || !name.is_ascii() || !q.is_ascii() {
        return (name.to_string(), String::new(), String::new());
    }
    match name.to_ascii_lowercase().find(&q.to_ascii_lowercase()) {
        Some(i) => (name[..i].to_string(), name[i..i + q.len()].to_string(), name[i + q.len()..].to_string()),
        None => (name.to_string(), String::new(), String::new()),
    }
}

/// The data is being opened and checked (`opening`): there is no `Till` yet.
pub fn show_checking(ui: &TillWindow) {
    let s = ui.global::<S>();
    s.set_block_kind(13);
    s.set_screen(crate::app::Screen::Blocked as i32);
}

/// The first start (`app::setup`).
fn render_setup(t: &Till, s: &S) {
    use crate::app::setup::Step;
    s.set_setup(t.setup.map_or(0, |x| x as i32));
    let Some(step) = t.setup else { return };
    let net = t.net.clone().unwrap_or_default();
    s.set_su_people(net.people > 0);
    s.set_su_items(net.pulls > 0);
    s.set_su_dead(net.phase == crate::sync::Phase::Failed);
    s.set_su_online(net.online);
    s.set_su_problem(if net.read_problem.is_empty() { net.error } else { net.read_problem }.into());
    s.set_su_tested(t.setup_tested.is_some());
    if step == Step::Ready {
        s.set_su_products(t.store.product_count() as i32);
        s.set_su_names(t.cashiers.iter().map(|c| c.name.as_str()).collect::<Vec<_>>().join(", ").into());
        s.set_su_printer(t.printer_words().into());
        s.set_su_no_owner(!t.cashiers.iter().any(|c| c.role == crate::store::Role::Owner));
    }
}

/// Who is at the till: the sign-in screen, the changeover, the menu, the PINs.
fn render_people(t: &Till, s: &S) {
    use crate::app::people::{LIST_PAGE, SIGN_IN_PAGE, SWITCH_PAGE};
    use crate::app::Dialog;
    let page = if t.dialog == Dialog::SwitchPerson { SWITCH_PAGE } else { SIGN_IN_PAGE };
    let first = t.cashier_sel / page * page;
    let owner = crate::store::Role::Owner;
    s.set_cashiers(model(t.cashiers.iter().skip(first).take(page).map(|c| CashierRow { name: c.name.clone().into(), initial: initials(&c.name).into(), owner: c.role == owner }).collect()));
    s.set_cashier_first(first as i32);
    s.set_cashier_count(t.cashiers.len() as i32);
    s.set_cashier_cols(t.columns() as i32);
    s.set_cashier_sel((t.cashier_sel - first) as i32);
    s.set_pin_boxes(t.pin_boxes() as i32);
    s.set_pin_name(t.pin_name().into());
    s.set_pin_wait(t.staff.wait as i32);
    s.set_staff_real(t.staff.real);
    s.set_can_shop_sign_in(t.net.as_ref().is_some_and(|n| n.phase.needs_sign_in() || n.phase == crate::sync::Phase::Linked));
    s.set_cashier_initial(t.cashier.as_ref().map(|c| initials(&c.name)).unwrap_or_default().into());
    s.set_cashier_owner(t.cashier.as_ref().is_some_and(|c| c.role == owner));
    s.set_menu_items(model(t.menu().into_iter().map(|i| i as i32).collect()));
    s.set_menu_cur(t.staff.menu_cur as i32);
    let f = t.staff.form.as_ref();
    s.set_pf_open(f.is_some());
    s.set_pf0_len(f.and_then(|f| f.old.as_ref()).map_or(0, String::len) as i32);
    s.set_pf1_len(f.map_or(0, |f| f.new.len()) as i32);
    s.set_pf2_len(f.map_or(0, |f| f.again.len()) as i32);
    s.set_pin_field(f.map_or(0, |f| f.field) as i32);
    if t.screen == Screen::People {
        // the open form takes the room of two rows
        let page = if f.is_some() { LIST_PAGE - 2 } else { LIST_PAGE };
        let first = t.staff.cur / page * page;
        s.set_people(model(
            t.staff.rows.iter().skip(first).take(page).map(|p| PersonRow { name: p.name.clone().into(), initial: initials(&p.name).into(), owner: p.rights.owner(), has_pin: p.has_pin, least: if p.approves { 6 } else { 4 } }).collect(),
        ));
        s.set_people_first(first as i32);
        s.set_people_count(t.staff.rows.len() as i32);
        s.set_people_cur((t.staff.cur - first) as i32);
        s.set_people_others(t.staff.others as i32);
        s.set_people_alone(t.staff.alone());
        s.set_people_sure(t.staff.sure);
    }
    s.set_ask_open(t.staff.ask.is_some());
    s.set_ask_len(t.staff.ask.as_ref().map_or(0, |p| p.len().min(8)) as i32);
}

/// Copies the whole till state into the window.
pub fn render(t: &mut Till, ui: &TillWindow) {
    let s = ui.global::<S>();
    let f = |m: i64| SharedString::from(t.cur.format(m));
    let now = t.clock.now();

    // blocked: the data file cannot be opened
    if let Some(b) = &t.blocked {
        let (kind, detail) = match b {
            OpenFail::KeyMissing(p) => (1, p.display().to_string()),
            OpenFail::KeyWrong(p) => (2, p.display().to_string()),
            OpenFail::KeyStore(why) => (3, why.clone()),
            OpenFail::Io(why) => (4, why.clone()),
            OpenFail::AlreadyOpen(dir) => (5, dir.display().to_string()),
            OpenFail::StillClosing(dir) => (14, dir.display().to_string()),
            OpenFail::NewerFile { db, file, known } => {
                s.set_block_file_version(file.to_string().into());
                s.set_block_known_version(known.to_string().into());
                (6, db.display().to_string())
            }
            OpenFail::VersionUnreadable { why, .. } => (7, why.clone()),
            OpenFail::WalNotOurs(db) => (10, db.display().to_string()),
            OpenFail::Behind { db, printed, has } => {
                s.set_block_printed(printed.into());
                s.set_block_has(if has == "none" { "".into() } else { has.into() });
                (11, db.display().to_string())
            }
            OpenFail::EmptyFile { db, finished } | OpenFail::MissingFile { db, finished } => {
                s.set_block_unsure(!finished);
                (if matches!(b, OpenFail::EmptyFile { .. }) { 8 } else { 9 }, db.display().to_string())
            }
        };
        s.set_block_kind(kind);
        s.set_block_detail(detail.into());
    }

    if let Some(last) = &t.last_bill_remade {
        s.set_block_kind(12);
        s.set_block_has(last.into());
        s.set_block_problem(t.last_bill_error.clone().unwrap_or_default().into());
        s.set_block_detail(bookledger_store::lastbill::LAST_BILL_FILE.into());
    }

    // shell
    s.set_screen(t.screen as i32);
    s.set_dialog(t.dialog as i32);
    s.set_shop_name(t.store.shop_name().into());
    s.set_till_name(t.store.till_name().into());
    s.set_cashier_name(t.cashier.as_ref().map(|c| c.name.clone()).unwrap_or_default().into());
    let shift = t.store.shift();
    let mut on = t.screen;
    if on == Screen::Backups {
        on = t.bk_back;
    }
    if on == Screen::SyncCentre {
        on = t.sy_back;
    }
    s.set_shift_open(shift.is_some() && on as i32 >= Screen::Billing as i32);
    let (shift_total, shift_bills) = t.shift_figures();
    s.set_shift_total(f(shift_total));
    s.set_shift_bills(shift_bills as i32);
    let held = t.store.held();
    s.set_held_count(held.len() as i32);
    // waiting list and offline limits: real figures; F11 (demo keys) shows the sender's
    // future states over them for review
    let waiting = t.store.waiting();
    let view = t.offline_view();
    s.set_sync_waiting(waiting.bills as i32);
    s.set_sync_ever(t.store.offline_clock().last_sync_unix.is_some());
    s.set_problem_bill(if waiting.problem_number.is_empty() {
        t.last_saved.as_ref().map(|b| b.number.clone()).unwrap_or_else(|| t.store.peek_bill_number(&now))
    } else {
        waiting.problem_number.clone()
    }
    .into());
    // Real sender state. The F11 review states only show on a till with no server
    // configured (debug builds, --demo-keys, --shots); a linked till always shows the truth.
    let sending = t.net.as_ref().and_then(|n| n.sending);
    if t.demo_keys && t.net.is_none() && t.sync_demo != SyncDemo::Synced {
        s.set_sync_state(t.sync_demo as i32);
        s.set_banner(t.sync_demo as i32);
    } else {
        s.set_sync_state(if waiting.refused > 0 {
            4
        } else if sending.is_some() && waiting.bills > 0 {
            2
        } else if waiting.unconfirmed > 0 {
            3
        } else if waiting.bills > 0 {
            1
        } else {
            0
        });
        s.set_banner(view.banner as i32);
        if t.net.is_some() {
            if let (Banner::Sending, Some((sent, total))) = (view.banner, sending) {
                s.set_sync_waiting(total as i32);
                s.set_sync_sent(sent.min(total) as i32);
            }
            let refused = if waiting.refused > 0 { t.store.refused() } else { vec![] };
            s.set_problem_ref(refused.first().map(|r| format!("{}", r.seq)).unwrap_or_default().into());
            let last = t.store.offline_clock().last_sync_unix;
            s.set_last_sent(last.map(|u| crate::clock::Stamp::from_unix(u, t.clock.offset_minutes()).hhmm()).unwrap_or_else(|| "—".into()).into());
        }
    }
    render_backup(t, &s, &now);
    render_centre(t, &s, &now);
    s.set_shop_linked(t.net.as_ref().is_some_and(|n| n.linked));
    // shop sign-in (screen 5): the password is shown as dots only
    let net = t.net.clone().unwrap_or_default();
    s.set_si_email(t.si_email.clone().into());
    s.set_si_pass_len(t.si_password.chars().count() as i32);
    s.set_si_field(t.si_field as i32);
    s.set_si_busy(net.phase == crate::sync::Phase::SigningIn || net.confirming || t.si_submit.is_some());
    s.set_si_error(
        if !net.link_error.is_empty() {
            net.link_error.clone()
        } else if !net.sign_in_error.is_empty() {
            net.sign_in_error.clone()
        } else if net.phase == crate::sync::Phase::SigningIn || t.sign_in_dead() {
            net.error.clone() // signed in, still reaching the server to link
        } else {
            String::new()
        }
        .into(),
    );
    s.set_si_why(if net.link_error.is_empty() && !net.sign_in_error.is_empty() { net.sign_in_no as i32 } else { -1 });
    s.set_si_relink(net.linked && net.phase.needs_sign_in());
    s.set_si_confirm(t.si_confirm);
    s.set_si_dead(t.sign_in_dead());
    s.set_si_linked(!t.never_linked_and_dead());
    s.set_taken_left(t.taken_out().unwrap_or(0).to_string().into());
    let (why, words) = t.take_out_why();
    s.set_to_page(t.take_out_page() as i32);
    s.set_to_why(why);
    s.set_to_words(words.into());
    s.set_si_refused(net.phase == crate::sync::Phase::LinkRefused);
    s.set_banner_days(view.days as i32);
    s.set_banner_plan(view.plan_days as i32);
    s.set_banner_near(view.limit_is_near());
    s.set_banner_day(view.since.day as i32);
    s.set_banner_mon(view.since.month as i32);
    s.set_banner_time(view.since.hhmm().into());
    s.set_banner_ahead(view.ahead.clamp(-i64::from(i32::MAX), i64::from(i32::MAX)) as i32);
    let _ = Banner::None;
    s.set_printer_bad(t.printer_bad);
    s.set_drawer_bad(t.drawer_bad);
    s.set_printer_set(t.printer_set());
    {
        let ps = &t.print_status;
        // a demo fault (Shift+F11) has no reason: shown as "offline"
        s.set_printer_fault(ps.printer.as_ref().map(|f| f.kind.code()).unwrap_or(2));
        s.set_printer_detail(ps.printer.as_ref().map(|f| f.detail.clone()).unwrap_or_default().into());
        s.set_printer_job(ps.failed.as_ref().map(|r| r.number.clone()).unwrap_or_default().into());
        // the newest three; all of them would push the button for the payment out of the window
        let (more, last) = ps.missed.split_at(ps.missed.len().saturating_sub(3));
        s.set_printer_missed(last.join(", ").into());
        s.set_printer_missed_more(more.len() as i32);
        s.set_drawer_fault(ps.drawer.as_ref().map(|f| f.kind.code()).unwrap_or(2));
        s.set_drawer_detail(ps.drawer.as_ref().map(|f| f.detail.clone()).unwrap_or_default().into());
    }
    s.set_motion_slow_ms(t.motion_slow_ms as i32);
    s.set_tax_label(t.tax.label.into());
    s.set_tax_split(t.tax.split_in_two);
    s.set_currency_symbol(t.cur.symbol.trim_end().into());
    s.set_msg(t.msg.0 as i32);
    s.set_msg_arg(t.msg.1.clone().into());
    s.set_wd(now.weekday as i32);
    s.set_day(now.day as i32);
    s.set_mon(now.month as i32);
    s.set_time(now.hhmm().into());

    // sign in
    render_people(t, &s);
    render_setup(t, &s);
    s.set_pin_step(t.pin_step);
    s.set_pin_len(t.pin.len().min(t.pin_max()) as i32);

    // open shift
    if t.screen == Screen::OpenShift {
        let values = t.count_values();
        let notes = t.cur.notes;
        s.set_counts(model(
            t.counts
                .iter()
                .enumerate()
                .map(|(i, v)| CountRow {
                    label: if i < notes.len() { t.cur.format_short(notes[i]).into() } else { SharedString::new() },
                    value: v.clone().into(),
                    amount: f(values[i]),
                    coins: i == notes.len(),
                })
                .collect(),
        ));
        s.set_count_sel(t.count_sel as i32);
        s.set_count_fresh(t.count_fresh);
        let total = t.opening_total();
        s.set_opening_total(f(total));
        match t.store.last_close_cash() {
            Some(last) => {
                s.set_last_close(f(last));
                s.set_open_diff_kind(if total == last { 1 } else if total > last { 2 } else { 3 });
                s.set_open_diff(f((total - last).abs()));
            }
            None => {
                s.set_last_close("".into());
                s.set_open_diff_kind(0);
            }
        }
    }

    // billing
    s.set_searching(t.searching());
    if t.search_dirty {
        s.set_search_text(t.search.clone().into());
        t.search_dirty = false;
    }
    s.set_bill_no(t.store.peek_bill_number(&now).into());
    s.set_lines(model(
        t.bill
            .lines
            .iter()
            .enumerate()
            .map(|(i, l)| CartRow {
                n: i as i32 + 1,
                name: l.name.clone().into(),
                code: l.code.clone().into(),
                qty: format_qty(l.qty).into(),
                rate: f(l.rate),
                tax: pct(l.tax_bp).into(),
                amount: f(l.amount()),
                below_zero: t.line_below_zero(i),
                small: crate::qty::small_weight(l.qty, t.store.product(l.product_id).and_then(|p| p.unit)).into(),
            })
            .collect(),
    ));
    s.set_cart_cur(t.cart_cur as i32);
    match &t.qty_edit {
        Some(e) => {
            s.set_qe_active(true);
            s.set_qe_line(e.line as i32);
            s.set_qe_text(e.text.clone().into());
            s.set_qe_fresh(e.fresh);
            s.set_qe_msg(e.msg as i32);
        }
        None => {
            s.set_qe_active(false);
            s.set_qe_msg(0);
        }
    }
    let cust = t.bill.customer_id.and_then(|id| t.store.customer(id));
    s.set_has_customer(cust.is_some());
    if let Some(c) = &cust {
        s.set_cust_name(c.name.clone().into());
        s.set_cust_initials(initials(&c.name).into());
        s.set_cust_owes(f(c.owes));
        s.set_cust_owes_any(c.owes > 0);
        s.set_cust_phone(c.phone_last4.clone().into());
    }
    let tot = t.bill.totals();
    s.set_items(tot.items as i32);
    s.set_units(tot.units as i32);
    s.set_gross(f(tot.gross));
    s.set_discount(f(-tot.discount));
    s.set_has_discount(tot.discount > 0);
    s.set_taxable(f(tot.taxable));
    s.set_bill_way(t.bill.mode as i32);
    s.set_tax_a(f(tot.tax_halves.0));
    s.set_tax_b(f(tot.tax_halves.1));
    s.set_tax_total(f(tot.tax));
    s.set_total(f(tot.total));
    s.set_bill_empty(t.bill.is_empty());
    s.set_drop_open(t.drop_open());
    let (_, q) = crate::app::split_qty_prefix(&t.search);
    s.set_drop(model(
        t.drop
            .iter()
            .map(|p| {
                let (pre, hit, post) = highlight(&p.name, q);
                DropRow {
                    pre: pre.into(),
                    hit: hit.into(),
                    post: post.into(),
                    code: p.code.clone().into(),
                    stock: format_qty(p.stock).into(),
                    stock_kind: if p.stock <= 0 { 2 } else if p.stock < 5 * MILLI { 1 } else { 0 },
                    tax: pct(p.tax_bp).into(),
                    price: f(p.rate),
                }
            })
            .collect(),
    ));
    s.set_drop_cur(t.drop_row().map_or(-1, |i| i as i32));
    s.set_drop_total(t.drop_total as i32);
    s.set_drop_adds(crate::qty::weight_prefix(&t.search).map(|(w, _)| w.label()).unwrap_or_default().into());
    s.set_catalog_size(t.store.product_count() as i32);

    // qty dialog
    if t.dialog == Dialog::Qty && t.cart_cur < t.bill.lines.len() {
        let l = &t.bill.lines[t.cart_cur];
        let p = t.store.product(l.product_id);
        s.set_q_n(t.cart_cur as i32 + 1);
        s.set_q_name(l.name.clone().into());
        s.set_q_code(l.code.clone().into());
        s.set_q_tax(pct(l.tax_bp).into());
        s.set_q_stock(format_qty(p.map(|p| p.stock).unwrap_or(0)).into());
        s.set_q_cost(f(l.cost));
        s.set_q_qty(t.q_qty.clone().into());
        s.set_q_rate(t.q_rate.clone().into());
        s.set_q_field(t.q_field as i32);
        s.set_q_fresh(t.q_fresh);
        let (qty, rate) = t.q_values();
        let probe = crate::bill::Line { qty, rate, ..l.clone() };
        s.set_q_total(f(probe.amount()));
    }

    // payment dialog
    if t.dialog == Dialog::Pay {
        let (take, change, after) = t.p_current();
        s.set_p_total(f(tot.total));
        s.set_p_items(tot.items as i32);
        s.set_p_cust(cust.as_ref().map(|c| c.name.clone()).unwrap_or_default().into());
        s.set_p_method(t.p_method as i32);
        s.set_p_input(t.p_input.clone().into());
        s.set_p_fresh(t.p_fresh);
        let mut rows: Vec<SplitRow> = t.p_splits.iter().map(|(m, a)| SplitRow { method: *m as i32, amount: f(*a), taking: false }).collect();
        if take > 0 {
            rows.push(SplitRow { method: t.p_method as i32, amount: f(take), taking: true });
        }
        s.set_p_splits(model(rows));
        s.set_p_left(f(after.max(0)));
        let cash = t.p_method == Method::Cash;
        s.set_p_cash(cash);
        s.set_p_change(f(if cash { change } else { after.max(0) }));
        let mut subs: Vec<SharedString> = Vec::new();
        for i in 0..4 {
            let m = Method::from_index(i);
            let mut a: i64 = t.p_splits.iter().filter(|s| s.0 == m).map(|s| s.1).sum();
            if t.p_method == m {
                a += take;
            }
            let sub = if a > 0 {
                t.cur.format(a)
            } else if m == Method::Credit {
                cust.as_ref().map(|c| c.name.clone()).unwrap_or_default()
            } else {
                String::new()
            };
            subs.push(sub.into());
        }
        s.set_p_tile_sub(model(subs));
        let left = t.p_left_before();
        let chips = t.p_chips();
        s.set_p_chips(model(vec![
            SharedString::from(t.cur.format_short(left)),
            chips.first().map(|c| t.cur.format_short(*c)).unwrap_or_default().into(),
            chips.get(1).map(|c| t.cur.format_short(*c)).unwrap_or_default().into(),
        ]));
        // the panel's result block and split bar (figures from p_current, nothing new)
        s.set_p_left_before(f(left));
        s.set_p_split_count(t.p_splits.len() as i32);
        let whole = tot.total.max(1) as f32;
        let got: i64 = t.p_splits.iter().map(|s| s.1).sum();
        s.set_p_got((got as f32 / whole).clamp(0.0, 1.0));
        s.set_p_now((take.max(0) as f32 / whole).clamp(0.0, 1.0));
        match t.p_result() {
            PayResult::Nothing => s.set_p_state(3),
            PayResult::NoChange => {
                s.set_p_state(0);
                s.set_p_change(f(0));
            }
            PayResult::Change { change, gave } => {
                s.set_p_state(1);
                s.set_p_change(f(change));
                s.set_p_gave(f(gave));
            }
            PayResult::Part { take, after } => {
                s.set_p_state(2);
                s.set_p_take(f(take));
                s.set_p_after(f(after));
            }
        }
    }

    // held bills
    s.set_held(model(
        held.iter()
            .map(|h| {
                let c = h.bill.customer_id.and_then(|id| t.store.customer(id));
                HeldRow {
                    at: h.held_at.hhmm().into(),
                    customer: c.as_ref().map(|c| c.name.clone()).unwrap_or_default().into(),
                    walk_in: c.is_none(),
                    items: h.bill.lines.len() as i32,
                    total: f(h.bill.totals().total),
                }
            })
            .collect(),
    ));
    s.set_h_cur(t.h_cur as i32);
    s.set_current_items(t.bill.lines.len() as i32);

    // customer
    if t.dialog == Dialog::Customer {
        let rows = t.store.customers(&t.c_query);
        s.set_c_query(t.c_query.clone().into());
        s.set_c_rows(model(
            rows.iter()
                .map(|c| CustRow {
                    name: c.name.clone().into(),
                    initial: c.name.chars().next().map(|ch| ch.to_uppercase().to_string()).unwrap_or_default().into(),
                    phone: c.phone_last4.clone().into(),
                    gstin: c.gstin.clone().into(),
                    owes: f(c.owes),
                    owes_any: c.owes > 0,
                })
                .collect(),
        ));
        s.set_c_cur(t.c_cur.min(rows.len().saturating_sub(1)) as i32);
        s.set_c_quick(t.c_quick);
        s.set_c_field(t.c_field as i32);
        s.set_qa_name(t.qa[0].clone().into());
        s.set_qa_phone(t.qa[1].clone().into());
        s.set_qa_gstin(t.qa[2].clone().into());
    }

    // discount
    if t.dialog == Dialog::Discount {
        s.set_d_input(t.d_input.clone().into());
        s.set_d_gross(f(tot.gross));
    }

    // close shift: every figure from Till::shift_summary (the printed summary uses the same)
    if t.screen == Screen::CloseShift {
        if let Some(sum) = t.shift_summary() {
            let expected = sum.expected[0];
            let signed = |d: i64| -> SharedString {
                if d > 0 {
                    format!("+{}", t.cur.format(d)).into()
                } else {
                    t.cur.format(d).into()
                }
            };
            let (diff_s, diff_kind) = match sum.difference() {
                Some(d) => (signed(d), if d == 0 { 1 } else if d < 0 { 2 } else { 3 }),
                None => (SharedString::from("—"), 0),
            };
            s.set_cs_rows(model(vec![
                MethodRow { method: 0, expected: f(expected), counted: SharedString::new(), diff: diff_s.clone(), diff_kind },
                MethodRow { method: 1, expected: f(sum.expected[1]), counted: f(sum.expected[1]), diff: f(0), diff_kind: 1 },
                MethodRow { method: 2, expected: f(sum.expected[2]), counted: f(sum.expected[2]), diff: f(0), diff_kind: 1 },
                MethodRow { method: 3, expected: f(sum.expected[3]), counted: "—".into(), diff: "—".into(), diff_kind: 0 },
            ]));
            s.set_cs_counted(t.cs_counted.clone().into());
            s.set_cs_counted_placeholder(f(expected));
            s.set_cs_field(t.cs_field as i32);
            s.set_cs_note(t.cs_note.clone().into());
            s.set_cs_opening(f(sum.opening_cash));
            s.set_cs_cash_sales(f(sum.cash_sales));
            s.set_cs_refunds(f(-sum.cash_refunds));
            s.set_cs_expected(f(expected));
            s.set_cs_diff(diff_s);
            s.set_cs_diff_abs(f(sum.difference().map(i64::abs).unwrap_or(0)));
            s.set_cs_diff_kind(diff_kind);
            s.set_cs_sales(f(sum.sales));
            s.set_cs_returns(f(-sum.refunds));
            s.set_cs_discounts(f(sum.discounts));
            s.set_cs_held(sum.held as i32);
            s.set_cs_net(f(sum.net()));
            s.set_cs_waiting(sum.waiting as i32);
            s.set_cs_bills(sum.bills as i32);
            s.set_cs_from(sum.opened_at.hhmm().into());
        }
    }

    // bills on this PC (F9)
    if matches!(t.dialog, Dialog::Bills | Dialog::Void | Dialog::Receipt) {
        s.set_b_query(t.b_query.clone().into());
        s.set_b_rows(model(
            t.b_rows
                .iter()
                .enumerate()
                .map(|(i, b)| {
                    let mark = t.b_marks.get(i).copied().unwrap_or_default();
                    BillRow {
                        number: b.number.clone().into(),
                        at: b.at.hhmm().into(),
                        day: b.at.day as i32,
                        mon: b.at.month as i32,
                        items: b.bill.lines.len() as i32,
                        total: f(b.totals.total),
                        state: if b.voided {
                            4
                        } else {
                            match b.send {
                                SendState::Waiting | SendState::Cancelled => 0,
                                SendState::Unconfirmed => 1,
                                SendState::Sent => 2,
                                SendState::Refused => 3,
                            }
                        },
                        ret: mark.kind as i32,
                        ret_amount: f(mark.amount),
                    }
                })
                .collect(),
        ));
        s.set_b_cur(t.b_cur as i32);
        s.set_b_slip_step(t.b_slip_step);
        if let Some(bm) = &t.b_slip {
            s.set_b_slip(slip_parts(t.r_slip_seq, bm));
            s.set_b_slip_w(bm.w as i32);
            s.set_b_slip_h(bm.h as i32);
        }
    }
    if t.dialog == Dialog::Void {
        if let Some(b) = t.b_rows.get(t.b_cur) {
            s.set_v_number(b.number.clone().into());
            s.set_v_total(f(b.totals.total));
        }
        s.set_v_pin_len(t.v_pin.len().min(t.pin_max()) as i32);
        s.set_v_reason(t.v_reason.clone().into());
        s.set_v_field(t.v_field as i32);
    }
    if let (Dialog::NewGst, Some(b)) = (t.dialog, &t.new_gst) {
        s.set_g_old(f(t.bill.totals().total));
        s.set_g_new(f(b.totals().total));
        s.set_g_discount(if b.discount > 0 { f(b.discount) } else { SharedString::new() });
        s.set_g_way(b.mode as i32);
    }
    // return mode, its confirm and its done screen
    if matches!(t.dialog, Dialog::Return | Dialog::ReturnConfirm | Dialog::ReturnDone) {
        if let Some(b) = &t.r_bill {
            let refunds = t.r_refunds();
            let left = t.r_left();
            let want = t.r_values();
            let over = t.r_over().map(|(i, _)| i);
            let cust = b.bill.customer_id.and_then(|id| t.store.customer(id));
            s.set_r_number(b.number.clone().into());
            s.set_r_bill_day(b.at.day as i32);
            s.set_r_bill_mon(b.at.month as i32);
            s.set_r_bill_at(b.at.hhmm().into());
            s.set_r_bill_total(f(b.totals.total));
            s.set_r_cust(cust.as_ref().map(|c| breakable(&c.name)).unwrap_or_default().into());
            s.set_r_cust_initials(cust.as_ref().map(|c| initials(&c.name)).unwrap_or_default().into());
            s.set_r_has_customer(cust.is_some());
            s.set_r_rows(model(
                b.bill
                    .lines
                    .iter()
                    .enumerate()
                    .map(|(i, l)| RetRow {
                        n: i as i32 + 1,
                        name: l.name.clone().into(),
                        code: l.code.clone().into(),
                        tax: pct(l.tax_bp).into(),
                        rate: f(l.rate),
                        sold: format_qty(l.qty).into(),
                        before: if t.r_before[i] > 0 { format_qty(t.r_before[i]) } else { String::new() }.into(),
                        left: format_qty(left[i]).into(),
                        qty: t.r_qty[i].clone().into(),
                        refund: if refunds[i] > 0 { f(refunds[i]) } else { SharedString::new() },
                        done: left[i] <= 0,
                        bad: over == Some(i),
                    })
                    .collect(),
            ));
            s.set_r_bad(over.map(|i| i as i32).unwrap_or(-1));
            s.set_r_cur(t.r_cur as i32);
            s.set_r_fresh(t.r_fresh);
            s.set_r_method(t.r_method as i32);
            s.set_r_shut(model((0..4).map(|m| t.r_shut(Method::from_index(m)).map_or(0, |w| w as i32)).collect()));
            let total = t.r_total();
            s.set_r_total(f(total));
            // on the account: first off what the customer owes, the rest is credit
            let (off, kept) = t.r_account();
            s.set_r_owed(if off == 0 { 0 } else if kept == 0 { 1 } else { 2 });
            s.set_r_off(f(off));
            s.set_r_kept(f(kept));
            s.set_r_can_pay(t.r_can_pay());
            s.set_r_stopped(t.r_stopped().is_some());
            let holder = t.r_holder();
            s.set_r_holder_other(holder.is_some());
            s.set_r_holder_none(holder == Some(None));
            s.set_r_holder(holder.flatten().unwrap_or_default().into());
            s.set_r_not_checked(t.r_not_checked());
            s.set_r_warned(t.r_warned);
            s.set_r_checked(t.r_checked());
            s.set_r_was(t.r_was().map(&f).unwrap_or_default());
            s.set_r_early(t.r_early);
            // what comes back: lines, and their quantities added up, as "Items / Qty" on the slip
            let back: Vec<(&crate::bill::Line, i64)> = b.bill.lines.iter().zip(&want).filter(|(_, q)| **q > 0).map(|(l, q)| (l, *q)).collect();
            s.set_r_items(back.len() as i32);
            s.set_r_units(format_qty(back.iter().map(|(_, q)| q).sum()).into());
            let (named, more) = short_list(&back.iter().map(|(l, q)| (l.name.as_str(), *q)).collect::<Vec<_>>());
            s.set_r_back_list(named.into());
            s.set_r_back_more(more as i32);
            // the drawer: expected now, and after a cash pay-out (the shift's own rule:
            // cash refunds come out of the expected cash)
            let now_cash = t.expected_cash();
            s.set_r_drawer_now(f(now_cash));
            s.set_r_drawer_after(f(if t.r_method == Method::Cash { now_cash - total } else { now_cash }));
            s.set_r_kick(total > 0 && t.r_will_kick());
            let earlier = t.store.returned_amount(&b.id);
            s.set_r_before_any(earlier > 0);
            s.set_r_before_amount(f(earlier));
        }
        if t.dialog == Dialog::ReturnDone {
            if let Some(r) = &t.last_return {
                s.set_rd_number(r.number.clone().into());
                s.set_rd_amount(f(r.amount));
                s.set_rd_method(r.method as i32);
                s.set_rd_kicked(t.r_kicked);
                s.set_rd_drawer(f(t.expected_cash()));
                s.set_rd_bill(r.bill_number.clone().into());
            }
            // 0 online (sent after its bill), 1 no internet now, 2 not linked to a shop
            s.set_rd_net(match &t.net {
                None => 2,
                Some(n) if !n.linked => 2,
                Some(n) if n.online => 0,
                Some(_) => 1,
            });
            s.set_rd_has_slip(t.r_slip.is_some());
            if let Some(bm) = &t.r_slip {
                s.set_rd_slip(slip_parts(t.r_slip_seq, bm));
                s.set_rd_slip_w(bm.w as i32);
                s.set_rd_slip_h(bm.h as i32);
            }
        }
    }

    if t.dialog == Dialog::Printer || t.setup == Some(crate::app::setup::Step::Printer) {
        let p = &t.pform;
        s.set_pf_kind(p.kind as i32);
        s.set_pf_printers(model(p.printers.iter().map(|x| SharedString::from(x.as_str())).collect()));
        s.set_pf_pick(p.pick as i32);
        s.set_pf_list_error(p.list_error.clone().into());
        s.set_pf_windows(cfg!(windows));
        s.set_pf_host(p.host.clone().into());
        s.set_pf_port(p.port.clone().into());
        s.set_pf_folder(p.folder.clone().into());
        s.set_pf_paper(p.paper as i32);
        s.set_pf_mode(p.mode as i32);
        s.set_pf_drawer(p.drawer);
        s.set_pf_pin(p.pin as i32);
        s.set_pf_field(p.field as i32);
        s.set_pf_motion(p.motion as i32);
    }
    if t.dialog == Dialog::NoSale {
        s.set_ns_pin_len(t.ns_pin.len().min(t.pin_max()) as i32);
        s.set_ns_reason(t.ns_reason.clone().into());
        s.set_ns_field(t.ns_field as i32);
    }

    // toast
    match &t.toast {
        None => s.set_toast(false),
        Some(Toast::Saved { number, total, change }) => {
            s.set_toast(true);
            s.set_toast_kind(0);
            s.set_toast_bill(number.clone().into());
            s.set_toast_total(f(*total));
            s.set_toast_change(f(*change));
            s.set_toast_has_change(*change > 0);
        }
        Some(Toast::Msg(m, arg)) => {
            s.set_toast(true);
            s.set_toast_kind(if matches!(m, Msg::PinSaved | Msg::PinGone) { 2 } else { 1 });
            s.set_toast_msg(*m as i32);
            s.set_toast_arg(arg.clone().into());
        }
    }
    ui.invoke_refocus();
}

thread_local! {
    /// The slip preview as a picture, made once per slip or receipt.
    static SLIP: RefCell<Option<(u64, ModelRc<slint::Image>)>> = const { RefCell::new(None) };
}

/// The time of day in minutes, and the day beside today: 0 today, 1 yesterday, 2 another day.
fn moment(at: &Stamp, now: &Stamp) -> (i32, i32, i32, i32) {
    let day = |s: &Stamp| (s.unix - i64::from(s.hour * 3600 + s.minute * 60)).div_euclid(60);
    let when = match (day(now) - day(at)) / (24 * 60) {
        0 => 0,
        1 => 1,
        _ => 2,
    };
    (when, at.day as i32, at.month as i32, (at.hour * 60 + at.minute) as i32)
}

/// Day, month and minutes of "2026-12-22 21:30".
fn made_parts(made: &str) -> Option<(i32, i32, i32)> {
    let n = |r: std::ops::Range<usize>| made.get(r)?.parse::<i32>().ok();
    Some((n(8..10)?, n(5..7)?, n(11..13)? * 60 + n(14..16)?))
}

/// "94.2 MB", "25.1 GB"
fn size_text(bytes: u64) -> String {
    let mb = bytes as f64 / 1_000_000.0;
    if mb < 1000.0 { format!("{mb:.1} MB") } else { format!("{:.1} GB", mb / 1000.0) }
}

fn fail_code(e: &BackupFail) -> i32 {
    match e {
        BackupFail::NoDrive => 1,
        BackupFail::TwoDrives => 2,
        BackupFail::Full => 3,
        BackupFail::StillFull { .. } => 4,
        BackupFail::ReadOnly => 5,
        BackupFail::Busy | BackupFail::Stopped => 6,
        BackupFail::Target(_) => 7,
        BackupFail::Key(_) | BackupFail::NoTill(_) | BackupFail::WrongKey | BackupFail::Newer { .. } | BackupFail::Damaged(_) | BackupFail::Io(_) => 8,
    }
}

fn drive_row(d: &crate::usb::Drive) -> DriveRow {
    let letter = d.root.display().to_string();
    let letter = letter.strip_suffix(":\\").map(|l| format!("{l}:")).unwrap_or_default();
    // Windows has a name only for a whole drive. Without a name the screen says "USB drive (E:)";
    // a folder (the self-test's) has no letter either, and is shown by its own name.
    let name = match d.root.file_name() {
        Some(folder) if d.name.is_empty() => folder.to_string_lossy().into_owned(),
        _ => d.name.clone(),
    };
    DriveRow { name: name.into(), letter: letter.into(), free: d.free.map(size_text).unwrap_or_default().into() }
}

fn render_backup(t: &Till, s: &S, now: &Stamp) {
    let Some(v) = &t.backup else {
        s.set_bk_on(false);
        return;
    };
    // in the setup it is no alarm that nothing is chosen yet
    s.set_bk_on(t.setup.is_none_or(|x| x == crate::app::setup::Step::Ready));
    s.set_bk_alarm(v.alarm);
    s.set_bk_chosen(v.chosen);
    s.set_bk_state(backup_state(v));
    s.set_bk_days(v.days as i32);
    s.set_bk_at(v.at as i32);
    s.set_bk_later_today(now.hour * 60 + now.minute < v.at);
    s.set_bk_fail(v.fail.as_ref().map_or(0, fail_code));
    s.set_bk_detail(v.broken.clone().or(v.fail.as_ref().map(|e| e.to_string())).unwrap_or_default().into());
    s.set_bk_ever(v.done.is_some());
    if let Some(d) = v.done {
        let (when, day, mon, min) = moment(&Stamp::from_unix(d, t.clock.offset_minutes()), now);
        s.set_bk_when(when);
        s.set_bk_day(day);
        s.set_bk_mon(mon);
        s.set_bk_min(min);
    }
    let good = v.good.as_deref().and_then(made_parts);
    s.set_bk_has_good(good.is_some());
    if let Some((day, mon, min)) = good {
        s.set_bk_good_day(day);
        s.set_bk_good_mon(mon);
        s.set_bk_good_min(min);
    }
    // what is on the drive
    let look = v.copies.as_ref();
    s.set_bk_look(match look {
        None => 0,
        Some(l) if l.copies.is_ok() => 1,
        Some(_) => 2,
    });
    let drive = look.and_then(|l| l.drive.as_ref()).map(drive_row).unwrap_or_default();
    s.set_bk_drive(drive);
    let copies = look.and_then(|l| l.copies.as_ref().ok()).map(Vec::as_slice).unwrap_or_default();
    let rows: Vec<CopyRow> = copies
        .iter()
        .map(|c| {
            let (day, mon, min) = made_parts(&c.made).unwrap_or_default();
            let bill = c.state.as_ref().ok().and_then(|m| m.last_bill.clone()).unwrap_or_default();
            CopyRow { day, mon, min, bill: bill.into(), size: size_text(c.bytes).into(), good: c.state.is_ok() }
        })
        .collect();
    s.set_bk_damaged(rows.iter().filter(|r| !r.good).count() as i32);
    s.set_bk_copies(model(rows));
    // choosing a drive
    s.set_bk_pick(t.bk_pick);
    s.set_bk_pin(t.bk_pin.as_ref().map_or(-1, |p| p.len().min(8) as i32));
    s.set_bk_cur(t.bk_cur as i32);
    s.set_bk_busy(t.bk_busy);
    s.set_bk_looking(v.drives.is_none());
    s.set_bk_drives(model(v.drives.iter().flatten().map(drive_row).collect()));
    s.set_bk_error(t.bk_error.as_ref().map_or(0, fail_code));
    s.set_bk_error_detail(t.bk_error.as_ref().map(|e| e.to_string()).unwrap_or_default().into());
}

/// The sync centre, only while it is on the screen.
fn render_centre(t: &Till, s: &S, now: &Stamp) {
    use crate::app::synccentre::Line;
    s.set_sync_to(t.net.is_some() && matches!(t.screen, Screen::OpenShift | Screen::Billing));
    if t.screen != Screen::SyncCentre {
        return;
    }
    let net = t.net.clone().unwrap_or_default();
    let line = net.line();
    s.set_sy_line(line as i32);
    s.set_sy_line_detail(match line {
        Line::Stopped if !net.stopped.is_empty() => net.stopped.clone(),
        Line::Stopped if !net.link_error.is_empty() => net.link_error.clone(),
        Line::Stopped | Line::Busy => net.error.clone(),
        _ => String::new(),
    }.into());
    s.set_sy_busy(net.sending.is_some());
    let when = |unix: Option<i64>| {
        unix.filter(|u| *u > 0).map_or(MomentRow { when: -1, ..Default::default() }, |u| {
            let (when, day, mon, min) = moment(&Stamp::from_unix(u, t.clock.offset_minutes()), now);
            MomentRow { when, day, mon, min }
        })
    };
    s.set_sy_next(when(t.next_try_unix()));
    s.set_sy_tab(t.sy_tab as i32);
    let page = t.centre();
    s.set_sy_unread(page.as_ref().err().map(crate::app::not_saved_reason).unwrap_or_default().into());
    let Ok(page) = page else { return };
    s.set_sy_cur(t.centre_row(&page.rows).map_or(-1, |i| i as i32));
    let f = page.figures;
    let count = |n: i64| t.cur.format_number(n * t.cur.unit()).split('.').next().unwrap_or_default().to_string();
    s.set_sy_waiting(f.waiting as i32);
    s.set_sy_refused(f.refused as i32);
    s.set_sy_sent(f.sent as i32);
    s.set_sy_last_sent(when(f.last_sent_unix));
    s.set_sy_last_read(when(f.last_read_unix));
    s.set_sy_products(count(f.products).into());
    s.set_sy_customers(count(f.customers).into());
    let rows = page.rows.into_iter().map(|r| {
        let (when, day, mon, min) = moment(&r.made, now);
        SendRow {
            seq: r.seq as i32,
            kind: r.kind as i32,
            number: r.number.into(),
            of_bill: r.of_bill.into(),
            customer: r.customer.into(),
            by: r.by.into(),
            made: MomentRow { when, day, mon, min },
            amount: r.amount.map(|a| t.cur.format(a)).unwrap_or_default().into(),
            booked: r.booked.map(|a| t.cur.format(a)).unwrap_or_default().into(),
            credit: r.credit,
            state: if r.held { 9 } else { send_code(r.state) },
            holds: r.holds as i32,
            why: refusal(&r.code),
            detail: if r.message.starts_with(&r.code) || r.code.is_empty() { r.message } else { format!("{}: {}", r.code, r.message) }.into(),
        }
    });
    s.set_sy_rows(model(rows.collect()));
}

/// As the bills' list has them.
fn send_code(s: SendState) -> i32 {
    match s {
        SendState::Waiting => 0,
        SendState::Unconfirmed => 1,
        SendState::Sent => 2,
        SendState::Refused => 3,
        SendState::Cancelled => 4,
    }
}

/// The words for a refusal are in `sync.slint`; 0 = only the server's own.
fn refusal(code: &str) -> i32 {
    match code {
        "BILL_NO_TAKEN" => 1,
        "TILL_DEVICE_UNKNOWN" => 2,
        "TILL_CUSTOMER_UNKNOWN" => 3,
        "TILL_PRODUCT_UNKNOWN" => 4,
        "TILL_BILL_SERIES_MISMATCH" | "BILL_NO_INVALID" | "BILL_NO_UNKNOWN_SERIES" => 5,
        "TILL_SALE_UNKNOWN" => 6,
        "TILL_RETURN_TOO_MANY" => 7,
        "TILL_RETURN_ON_VOID" => 8,
        "TILL_LOCATION_UNKNOWN" => 9,
        _ => 0,
    }
}

/// 0 no place chosen, 1 good, 2 a copy is being made, 3 the first copy is still to come,
/// 4 the last try failed, 5 none for days, 6 the scheduler does not run
fn backup_state(v: &BackupView) -> i32 {
    let fails = v.fail.as_ref().is_some_and(|e| fail_code(e) != 6);
    match () {
        _ if v.broken.is_some() => 6,
        _ if !v.chosen => 0,
        _ if v.running => 2,
        _ if fails && v.days < 2 => 4,
        _ if v.days >= 2 => 5,
        _ if v.done.is_none() => 3,
        _ => 1,
    }
}

/// A printed slip's dots as a picture for the screen (black on white, 1 px per dot).
/// It is cut into parts of 1,152 rows, one under the other (`SlipPaper`): Slint's software renderer cannot
/// start further down in a picture than row 4,096 and left the end of a long bill white. 1,152 rows are a
/// whole number of pixels in both places that show a slip, so no line is seen between two parts.
fn slip_parts(seq: u64, bm: &crate::raster::Bitmap) -> ModelRc<slint::Image> {
    SLIP.with(|c| {
        if let Some((s, parts)) = c.borrow().as_ref() {
            if *s == seq {
                return parts.clone();
            }
        }
        let part = |px: &[bool]| {
            let mut buf = slint::SharedPixelBuffer::<slint::Rgb8Pixel>::new(bm.w as u32, (px.len() / bm.w.max(1)) as u32);
            for (to, on) in buf.make_mut_slice().iter_mut().zip(px) {
                *to = if *on { slint::Rgb8Pixel { r: 0x11, g: 0x14, b: 0x18 } } else { slint::Rgb8Pixel { r: 0xff, g: 0xff, b: 0xff } };
            }
            slint::Image::from_rgb8(buf)
        };
        let parts = model(bm.px.chunks(bm.w.max(1) * 1152).map(part).collect());
        *c.borrow_mut() = Some((seq, parts.clone()));
        parts
    })
}

/// The name a key's cap goes by (`Words.cap` in state.slint), for the key-cap echo.
fn echo_id(k: &Key, m: Mods) -> String {
    match k {
        Key::Enter => "Enter".into(),
        Key::Esc => "Esc".into(),
        Key::Delete => "Del".into(),
        Key::F(n) if !m.shift && !m.ctrl && !m.alt => format!("F{n}"),
        Key::Char(c) if m.ctrl && !m.alt && !m.shift && c.len() == 1 => format!("Ctrl+{}", c.to_ascii_uppercase()),
        _ => String::new(),
    }
}

/// Shared handle the callbacks use.
pub struct Ui {
    pub till: Rc<RefCell<Till>>,
    pub win: slint::Weak<TillWindow>,
    toast_timer: slint::Timer,
    toast_seq: Cell<u64>,
    /// The thread that talks to the server (None: no server configured).
    pub sync: Option<crate::sync::SyncHandle>,
    sync_timer: slint::Timer,
    sync_seq: Cell<u64>,
    /// The minute the sync centre was looked at last, 0 = it is not on the screen.
    centre_minute: Cell<i64>,
    /// The daily backup (None: tests, screenshots, the blocked screen).
    pub backups: Option<Rc<Backups>>,
    backup_timer: slint::Timer,
    /// Reads the print queue's state (it works on its own thread).
    print_timer: slint::Timer,
    /// The motion switch and the motions Rust steps (motion.rs).
    pub fx: Rc<crate::motion::Fx>,
}

/// The receipt's words as the screens translate them (`ui/receipt.slint`).
pub fn receipt_words(win: &TillWindow) -> crate::receipt::Words {
    let g = win.global::<RcptWords>();
    let list = |m: ModelRc<SharedString>| -> Vec<String> { (0..slint::Model::row_count(&m)).filter_map(|i| slint::Model::row_data(&m, i)).map(|x| x.to_string()).collect() };
    let methods = list(g.get_methods());
    let months = list(g.get_months());
    let en = crate::receipt::Words::english();
    let pick4 = |v: &Vec<String>, d: &[String; 4]| -> [String; 4] { std::array::from_fn(|i| v.get(i).cloned().unwrap_or_else(|| d[i].clone())) };
    let pick12 = |v: &Vec<String>, d: &[String; 12]| -> [String; 12] { std::array::from_fn(|i| v.get(i).cloned().unwrap_or_else(|| d[i].clone())) };
    crate::receipt::Words {
        cash_bill: g.get_cash_bill().into(),
        credit_bill: g.get_credit_bill().into(),
        return_slip: g.get_return_slip().into(),
        bill_no: g.get_bill_no().into(),
        return_no: g.get_return_no().into(),
        against: g.get_against().into(),
        bill_to: g.get_bill_to().into(),
        ph: g.get_ph().into(),
        gstin: g.get_gstin().into(),
        pay: g.get_pay().into(),
        refund_by: g.get_refund_by().into(),
        cashier: g.get_cashier().into(),
        item: g.get_item().into(),
        qty: g.get_qty().into(),
        rate: g.get_rate().into(),
        amt: g.get_amt().into(),
        items_qty: g.get_items_qty().into(),
        subtotal: g.get_subtotal().into(),
        discount: g.get_discount().into(),
        tax_incl: g.get_tax_incl().into(),
        round_off: g.get_round_off().into(),
        total: g.get_total().into(),
        refund_total: g.get_refund_total().into(),
        bill_amount: g.get_bill_amount().into(),
        paid_on_bill: g.get_paid_on_bill().into(),
        still_due: g.get_still_due().into(),
        paid_then: g.get_paid_then().into(),
        due_then: g.get_due_then().into(),
        older_due: g.get_older_due().into(),
        owe_now: g.get_owe_now().into(),
        advance: g.get_advance().into(),
        advance_note: g.get_advance_note().into(),
        status_paid: g.get_status_paid().into(),
        status_due: g.get_status_due().into(),
        paid: g.get_paid().into(),
        cash_received: g.get_cash_received().into(),
        change: g.get_change().into(),
        balance_due: g.get_balance_due().into(),
        footer_cash: g.get_footer_cash().into(),
        footer_credit: g.get_footer_credit().into(),
        upi: g.get_upi().into(),
        thanks: g.get_thanks().into(),
        voided: g.get_voided().into(),
        test_title: g.get_test_title().into(),
        test_paper: g.get_test_paper().into(),
        test_ok: g.get_test_ok().into(),
        shift_title: g.get_shift_title().into(),
        shift_opened: g.get_shift_opened().into(),
        shift_printed: g.get_shift_printed().into(),
        shift_still_open: g.get_shift_still_open().into(),
        paid_by: g.get_paid_by().into(),
        expected: g.get_expected().into(),
        opening_cash: g.get_opening_cash().into(),
        cash_sales: g.get_cash_sales().into(),
        cash_refunds: g.get_cash_refunds().into(),
        expected_drawer: g.get_expected_drawer().into(),
        counted: g.get_counted().into(),
        not_counted: g.get_not_counted().into(),
        difference: g.get_difference().into(),
        cash_matches: g.get_cash_matches().into(),
        short_by: g.get_short_by().into(),
        over_by: g.get_over_by().into(),
        note: g.get_note().into(),
        bills_returns: g.get_bills_returns().into(),
        sales: g.get_sales().into(),
        returns: g.get_returns().into(),
        discounts_given: g.get_discounts_given().into(),
        net: g.get_net().into(),
        waiting_send: g.get_waiting_send().into(),
        held_left: g.get_held_left().into(),
        methods: pick4(&methods, &en.methods),
        months: pick12(&months, &en.months),
        am: g.get_am().into(),
        pm: g.get_pm().into(),
    }
}

impl Ui {
    /// Copies the print queue's state in; redraws if it changed.
    pub fn poll_print(self: &Rc<Self>) {
        let changed = self.till.borrow_mut().poll_print();
        if changed {
            self.after();
        }
    }

    /// Copies the daily backup's state in; redraws if it changed.
    pub fn poll_sync(self: &Rc<Self>) {
        let minute = {
            let t = self.till.borrow();
            if t.screen == Screen::SyncCentre { t.clock.now().unix.div_euclid(60) } else { 0 }
        };
        // its times are beside today's, and the next try follows the PC's clock when that is set
        let later = self.centre_minute.replace(minute) != minute && minute != 0;
        if self.take_news() || later {
            self.after();
        }
    }

    /// Copies the network part's state in. False: there is nothing new.
    fn take_news(&self) -> bool {
        let news = self.sync.as_ref().map(|h| h.status()).filter(|st| st.seq != self.sync_seq.get());
        let Some(st) = news else { return false };
        self.sync_seq.set(st.seq);
        self.till.borrow_mut().set_net(NetView {
            phase: st.phase,
            online: st.online,
            sending: st.sending,
            sign_in_error: st.sign_in_error,
            sign_in_no: st.sign_in_no,
            link_error: st.link_error,
            error: st.error,
            ready: st.ready,
            linked: st.linked,
            people: st.people,
            signed_in: st.signed_in,
            confirming: st.confirming,
            pulls: st.pulls,
            take_out: st.take_out,
            stopped: st.stopped,
            next_try: st.next_try,
            returned: st.returned,
            read_problem: if st.pull_problem.is_empty() { st.people_problem } else { st.pull_problem },
        });
        true
    }

    /// Before Enter counts on a return: what the server said since the screen was drawn. False: the question before
    /// the pay-out is another one now, or gone, or it was drawn a moment ago. The cashier answered what stood
    /// there before, so this Enter pays nothing, and the question says that it did not count.
    fn still_asked(self: &Rc<Self>) -> bool {
        let before = self.till.borrow().r_question();
        if self.take_news() {
            self.after();
        }
        let (now, reading) = {
            let t = self.till.borrow();
            (t.r_question(), !t.r_reading().is_zero())
        };
        if before.is_none() || (now == before && !reading) {
            return true;
        }
        if now.is_some() {
            self.till.borrow_mut().r_early = true;
            self.after();
        }
        false
    }

    pub fn poll_backup(self: &Rc<Self>) {
        let Some(b) = &self.backups else { return };
        let mut t = self.till.borrow_mut();
        let chosen = b.chosen();
        let mut changed = chosen.is_some();
        if let Some(plan) = chosen.and_then(|r| t.backup_chosen(r)) {
            b.set_plan(plan);
        }
        let v = b.view(&t.clock.now());
        if t.backup.as_ref() != Some(&v) {
            t.set_backup(v);
            changed = true;
        }
        drop(t);
        if changed {
            self.after();
        }
    }

    pub fn handle(self: &Rc<Self>, k: Key, m: Mods) -> bool {
        if k == Key::Enter && self.till.borrow().r_open() && !self.still_asked() {
            return true;
        }
        let echo = echo_id(&k, m);
        let used = self.till.borrow_mut().key(k, m);
        self.after_input(true);
        if used {
            self.fx.key_echo(&echo);
        }
        used
    }

    /// Render and (re)start the toast timer if a new toast appeared.
    pub fn after(self: &Rc<Self>) {
        self.after_input(false);
    }

    /// As [`Self::after`]; `from_key`: this follows a key or a click (it finishes any
    /// enter still running, see motion.rs).
    pub fn after_input(self: &Rc<Self>, from_key: bool) {
        let Some(win) = self.win.upgrade() else { return };
        let seq = {
            let mut t = self.till.borrow_mut();
            if from_key {
                // the daily backup waits for the gap between two bills
                // (on the backup screen nobody is billing, and "Back up now" is pressed there)
                crate::autobackup::note_sale(!matches!(t.screen, Screen::Backups | Screen::Setup | Screen::SyncCentre) && (!t.bill.lines.is_empty() || t.dialog != Dialog::None));
            }
            let asks = std::mem::take(&mut t.bk_ask);
            if let Some(b) = &self.backups {
                for ask in asks {
                    match ask {
                        BackupAsk::Now => b.back_up_now(),
                        BackupAsk::Drives => b.list_drives(),
                        BackupAsk::Choose(root) => b.choose(root),
                        BackupAsk::Look => b.look(),
                    }
                }
                let v = b.view(&t.clock.now());
                t.set_backup(v);
            }
            if let Some(h) = &self.sync {
                // hand over what the screens asked for; never block on the network
                if let Some((email, password)) = t.si_submit.take() {
                    h.sign_in(email, password);
                    let mut v = t.net.clone().unwrap_or_default();
                    v.sign_in_error.clear();
                    if t.si_confirm {
                        v.confirming = true;
                    } else {
                        v.phase = crate::sync::Phase::SigningIn;
                    }
                    t.set_net(v);
                }
                if let Some((email, password)) = t.to_submit.take() {
                    h.take_out(email, password);
                    let v = NetView { take_out: crate::sync::TakeOut::Asking, ..t.net.clone().unwrap_or_default() };
                    t.set_net(v);
                }
                if let Some(bill) = t.to_ask.take() {
                    h.ask_returned(bill);
                }
                if std::mem::take(&mut t.wake) {
                    h.wake();
                }
                if std::mem::take(&mut t.read_now) {
                    h.read_now();
                }
                if std::mem::take(&mut t.retry_refused) {
                    h.retry_refused(None);
                }
                if let Some(seq) = t.retry_one.take() {
                    h.retry_refused(Some(seq));
                }
            }
            // the motion switch first, so this redraw already obeys it
            if let Some(ms) = self.fx.slow.take() {
                t.note_motion_slow(ms);
            }
            self.fx.set_switch(t.motion_pref, t.motion_slow_ms);
            if std::mem::take(&mut t.quit) {
                // there is no loop in the self-test
                let _ = slint::quit_event_loop();
            }
            t.r_note_question();
            render(&mut t, &win);
            let change_known = t.dialog == Dialog::Pay && t.p_method == Method::Cash && t.p_current().1 > 0;
            let seen = crate::motion::Observed { flash_seq: t.flash_seq, flash_line: t.flash_line, change_known };
            drop(t);
            self.fx.after_render(&seen, from_key);
            self.till.borrow().toast_seq
        };
        if seq != self.toast_seq.get() {
            self.toast_seq.set(seq);
            let me = Rc::downgrade(self);
            self.toast_timer.start(slint::TimerMode::SingleShot, std::time::Duration::from_secs(4), move || {
                if let Some(me) = me.upgrade() {
                    let still = me.till.borrow().toast_seq == seq;
                    if still {
                        me.till.borrow_mut().hide_toast();
                        me.after();
                    }
                }
            });
        }
    }
}

/// Connects the window's callbacks to the till and draws the first frame.
pub fn wire(win: &TillWindow, till: Till) -> Rc<Ui> {
    wire_with(win, till, None, None)
}

/// As [`wire`], with the server sync thread and the daily backup: their state is read twice
/// a second.
pub fn wire_with(win: &TillWindow, mut till: Till, sync: Option<crate::sync::SyncHandle>, backups: Option<Rc<Backups>>) -> Rc<Ui> {
    // set already = the network part did not even start
    let dead = till.net.take();
    if sync.is_some() || dead.is_some() {
        till.net = Some(NetView::default());
        till.note_outbox();
        till.note_store_problem();
        if let Some(b) = &backups {
            let v = b.view(&till.clock.now());
            till.set_backup(v);
        }
        till.resume_setup();
        if let Some(v) = dead {
            till.set_net(v);
        }
    }
    let ui = Rc::new(Ui {
        till: Rc::new(RefCell::new(till)),
        win: win.as_weak(),
        toast_timer: slint::Timer::default(),
        toast_seq: Cell::new(0),
        sync,
        sync_timer: slint::Timer::default(),
        sync_seq: Cell::new(u64::MAX),
        centre_minute: Cell::new(0),
        backups,
        backup_timer: slint::Timer::default(),
        print_timer: slint::Timer::default(),
        fx: crate::motion::Fx::new(win),
    });
    ui.till.borrow().spool.set_words(receipt_words(win));
    {
        let me = Rc::downgrade(&ui);
        ui.print_timer.start(slint::TimerMode::Repeated, crate::app::people::ALIVE, move || {
            if let Some(me) = me.upgrade() {
                me.till.borrow_mut().alive();
                me.poll_print();
            }
        });
    }
    if ui.backups.is_some() {
        let me = Rc::downgrade(&ui);
        ui.backup_timer.start(slint::TimerMode::Repeated, std::time::Duration::from_millis(500), move || {
            if let Some(me) = me.upgrade() {
                me.poll_backup();
            }
        });
    }
    if ui.sync.is_some() {
        let me = Rc::downgrade(&ui);
        ui.sync_timer.start(slint::TimerMode::Repeated, std::time::Duration::from_millis(500), move || {
            if let Some(me) = me.upgrade() {
                me.poll_sync();
            }
        });
    }
    let s = win.global::<S>();
    let u = ui.clone();
    s.on_key(move |text, alt, ctrl, shift| u.handle(decode(&text), Mods { alt, ctrl, shift }));
    let u = ui.clone();
    s.on_search_edited(move |text| {
        u.till.borrow_mut().search_edited(&text);
        u.after_input(true);
    });
    let u = ui.clone();
    s.on_pick(move |what, i| {
        u.till.borrow_mut().pick(&what, i.max(0) as usize);
        u.after_input(true);
    });
    let u = ui.clone();
    s.on_press(move |name| {
        if let Some((k, m)) = named_press(&name) {
            u.handle(k, m);
        }
    });
    ui.after();
    ui
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every item is named or counted, and the names take a few lines at most.
    #[test]
    fn the_list_of_what_comes_back_is_short_and_loses_none() {
        assert_eq!(short_list(&[("Rice", 1_000)]), ("Rice × 1".into(), 0));
        assert_eq!(short_list(&[("Rice", 1_000), ("Oil", 2_500)]), ("Rice × 1, Oil × 2.5".into(), 0));
        let long = "x".repeat(300);
        for name in ["Rice", "Extra item number 100 family pack", long.as_str(), "കുത്തരി മട്ട അരി പ്രത്യേക കുടുംബ പാക്കറ്റ്"] {
            for n in [1, 2, 7, 10, 40, 120] {
                let (said, more) = short_list(&vec![(name, 1_000); n]);
                assert_eq!(said.matches(" × 1").count() + more, n, "{name} {n}: {said}");
                assert!(said.matches(" × 1").count() > 0 && said.chars().count() <= LIST_CHARS + 2, "{name} {n}: {said}");
            }
        }
    }

    #[test]
    fn a_name_with_line_breaks_stays_in_its_line() {
        assert_eq!(short_list(&[("Tea\n250 g", 1_000), ("Oil\r\n\n1 l\n", 2_000)]), ("Tea 250 g × 1, Oil 1 l × 2".into(), 0));
        assert_eq!(breakable("Anil\nStores\u{2028}Chalai\u{85}Bazaar\tEast\u{b}Fort"), "Anil Stores Chalai Bazaar East Fort");
        assert_eq!(breakable("Two  spaces "), "Two  spaces ", "what is no line break stays");
    }

    #[test]
    fn only_a_very_long_word_gets_places_to_break() {
        for same in ["", "Anil Stores", "Sree Padmanabha Traders and Wholesale Provision Merchants", "ശ്രീ പത്മനാഭ ട്രേഡേഴ്സ് ആൻഡ് ഹോൾസെയിൽ പ്രൊവിഷൻ"] {
            assert_eq!(breakable(same), same);
        }
        assert_eq!(breakable(&"a".repeat(50)), format!("{0}\u{200b}{0}\u{200b}aa", "a".repeat(24)));
        // no sign is torn from its letter, no joined letter from the one before it
        let word = "ട്രേഡേഴ്സ്".repeat(8);
        let parts: Vec<String> = breakable(&word).split('\u{200b}').map(String::from).collect();
        assert!(parts.len() > 2 && parts.concat() == word, "{parts:?}");
        for w in parts.windows(2) {
            assert!(!w[0].ends_with('\u{d4d}') && matches!(w[1].chars().next(), Some('\u{d05}'..='\u{d39}')), "{parts:?}");
        }
    }

    #[test]
    fn decodes_special_keys() {
        assert_eq!(decode(SharedString::from(SK::F10).as_str()), Key::F(10));
        assert_eq!(decode(SharedString::from(SK::Return).as_str()), Key::Enter);
        assert_eq!(decode(SharedString::from(SK::Shift).as_str()), Key::Other);
        assert_eq!(decode("a"), Key::Char("a".into()));
        assert_eq!(decode("ക"), Key::Char("ക".into()));
        assert_eq!(named_press("F12"), Some((Key::F(12), Mods::default())));
    }

    #[test]
    fn highlight_only_ascii() {
        assert_eq!(highlight("Sunflower oil 1 L", "sun"), ("".into(), "Sun".into(), "flower oil 1 L".into()));
        assert_eq!(highlight("വെളിച്ചെണ്ണ 1L", "വെ").1, "");
        assert_eq!(pct(500), "5%");
        assert_eq!(pct(1250), "12.5%");
        assert_eq!(initials("Ramesh K."), "RK");
    }
}
