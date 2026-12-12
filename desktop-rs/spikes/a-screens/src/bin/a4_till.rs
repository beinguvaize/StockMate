//! A4 – till ergonomics smoke test.
//!
//!   a4_till             on-screen: till window + customer display window
//!   a4_till --selftest  headless software renderer: drives both windows with synthesized key
//!                       events, checks focus/shortcut/dialog behaviour, writes PNGs to evidence/
use a_screens::*;
use slint::platform::{Key, WindowEvent};
use slint::{ComponentHandle, Model, ModelRc, SharedString, VecModel};
use std::cell::RefCell;
use std::rc::Rc;

struct Cart {
    lines: Rc<VecModel<CartLine>>,
    prices: RefCell<Vec<i64>>, // paise per unit
}

fn rupees(paise: i64) -> String {
    format!("₹{}.{:02}", paise / 100, paise % 100)
}

fn wire(till: &TillWindow, disp: &CustomerDisplay) -> Rc<Cart> {
    let cart = Rc::new(Cart { lines: Rc::new(VecModel::default()), prices: RefCell::new(Vec::new()) });
    till.set_lines(ModelRc::from(cart.lines.clone()));
    disp.set_lines(ModelRc::from(cart.lines.clone())); // same model: the display updates automatically
    till.set_total("₹0.00".into());
    disp.set_total("₹0.00".into());
    disp.set_message("Welcome".into());
    let (c, tw, dw) = (cart.clone(), till.as_weak(), disp.as_weak());
    till.on_action(move |a| {
        let (till, disp) = (tw.unwrap(), dw.unwrap());
        let a = a.to_string();
        if let Some(name) = a.strip_prefix("add:") {
            if !name.trim().is_empty() {
                let price = 1000 + (name.len() as i64 * 735) % 20000;
                c.prices.borrow_mut().push(price);
                c.lines.push(CartLine { name: name.into(), qty: 1, amount: rupees(price).into() });
                disp.set_message(format!("Added {name}").into());
            }
        } else if let Some(q) = a.strip_prefix("dialog-ok:") {
            let n = c.lines.row_count();
            if let (Ok(q), true) = (q.trim().parse::<i32>(), n > 0) {
                let mut l = c.lines.row_data(n - 1).unwrap();
                l.qty = q;
                l.amount = rupees(c.prices.borrow()[n - 1] * q as i64).into();
                c.lines.set_row_data(n - 1, l);
            }
        } else {
            let label = match a.as_str() {
                "F2" => "Bill held",
                "F3" => "Quantity dialog",
                "F6" => "Discount",
                "F8" => "Customer lookup",
                "F10" => "Payment",
                "Alt+1" => "Paid: Cash",
                "Alt+2" => "Paid: UPI",
                "Alt+3" => "Paid: Card",
                "Alt+4" => "Paid: Credit",
                _ => "?",
            };
            disp.set_message(label.into());
        }
        till.set_last_action(a.into());
        let total: i64 = (0..c.lines.row_count()).map(|i| c.prices.borrow()[i] * c.lines.row_data(i).unwrap().qty as i64).sum();
        till.set_total(rupees(total).into());
        disp.set_total(rupees(total).into());
    });
    cart
}

fn main() {
    install_bundled_fonts();
    if std::env::args().nth(1).as_deref() == Some("--selftest") {
        return selftest();
    }
    let till = TillWindow::new().unwrap();
    let disp = CustomerDisplay::new().unwrap();
    let _cart = wire(&till, &disp);
    disp.show().unwrap();
    till.show().unwrap();
    till.invoke_refocus();
    till.run().unwrap();
}

fn selftest() {
    let p = install_headless();
    let till = TillWindow::new().unwrap();
    let disp = CustomerDisplay::new().unwrap();
    let _cart = wire(&till, &disp);
    let (tw, dw) = { let w = p.windows.borrow(); (w[0].clone(), w[1].clone()) };
    tw.set_size(size(1024, 640));
    dw.set_size(size(640, 400));
    till.show().unwrap();
    disp.show().unwrap();
    till.invoke_refocus();
    let (mut tc, mut dc) = (Canvas::new(1024, 640), Canvas::new(640, 400));
    let mut pass = 0;
    let mut fail = 0;
    let mut check = |name: &str, ok: bool, detail: String| {
        if ok { pass += 1 } else { fail += 1 }
        println!("{} {name}  {detail}", if ok { "PASS" } else { "FAIL" });
    };
    let key = |t: &str| {
        tw.dispatch_event(WindowEvent::KeyPressed { text: t.into() });
        tw.dispatch_event(WindowEvent::KeyReleased { text: t.into() });
    };
    let typ = |s: &str| s.chars().for_each(|c| key(&c.to_string()));
    let ks = |k: Key| SharedString::from(k);

    check("search focused at start", till.get_search_has_focus(), String::new());
    typ("Basmati 5kg");
    key(&ks(Key::Return));
    typ("വെളിച്ചെണ്ണ 1L");
    key(&ks(Key::Return));
    check("two items added via Enter", till.get_lines().row_count() == 2, format!("lines={} total={}", till.get_lines().row_count(), till.get_total()));
    check("customer display mirrors total", disp.get_total() == till.get_total(), format!("display={} till={}", disp.get_total(), till.get_total()));
    for (k, want) in [(Key::F2, "F2"), (Key::F6, "F6"), (Key::F8, "F8"), (Key::F10, "F10")] {
        key(&ks(k));
        check(&format!("{want} fires while typing focus is in search"), till.get_last_action() == want && till.get_search_has_focus(), format!("last={} search_focus={}", till.get_last_action(), till.get_search_has_focus()));
    }
    // Alt+1..4: hold Alt, press digit. On macOS a real Option+1 yields text "¡"; test both forms.
    for d in ["1", "2", "3", "4"] {
        tw.dispatch_event(WindowEvent::KeyPressed { text: ks(Key::Alt) });
        key(d);
        tw.dispatch_event(WindowEvent::KeyReleased { text: ks(Key::Alt) });
        check(&format!("Alt+{d} (text '{d}')"), till.get_last_action() == format!("Alt+{d}"), format!("last={} search='{}'", till.get_last_action(), till.get_search()));
    }
    till.set_search("".into());
    till.set_alt_via_capture(true);
    for d in ["1", "2", "3", "4"] {
        tw.dispatch_event(WindowEvent::KeyPressed { text: ks(Key::Alt) });
        key(d);
        tw.dispatch_event(WindowEvent::KeyReleased { text: ks(Key::Alt) });
        check(&format!("Alt+{d} via capture-key-pressed"), till.get_last_action() == format!("Alt+{d}") && till.get_search().is_empty(), format!("last={} search='{}'", till.get_last_action(), till.get_search()));
    }
    tw.dispatch_event(WindowEvent::KeyPressed { text: ks(Key::Alt) });
    key("¡"); // what macOS delivers for Option+1 on a US layout
    tw.dispatch_event(WindowEvent::KeyReleased { text: ks(Key::Alt) });
    check("Alt+1 as macOS delivers it (text '¡')", till.get_last_action() == "Alt+1", format!("last={} search='{}' (expected to fail without a keycode-based mapping)", till.get_last_action(), till.get_search()));
    till.set_search("".into());

    // Modal dialog: F3 opens, focus moves into it, keys are trapped, Esc/Enter return focus to search
    key(&ks(Key::F3));
    check("F3 opens dialog, focus inside", till.get_dialog_open() && till.get_dialog_input_has_focus(), format!("open={} dlg_focus={}", till.get_dialog_open(), till.get_dialog_input_has_focus()));
    tc.draw_full(&tw);
    tc.save_png(&format!("{EVIDENCE_DIR}/a4_dialog_open.png"));
    key(&ks(Key::F2));
    check("F2 swallowed while dialog open", till.get_last_action() == "F3", format!("last={}", till.get_last_action()));
    for _ in 0..5 { key(&ks(Key::Tab)); }
    key(&ks(Key::Backtab));
    check("Tab x5 + Shift+Tab keep focus inside dialog", !till.get_search_has_focus() && till.get_dialog_input_has_focus(), format!("search_focus={} dlg_focus={}", till.get_search_has_focus(), till.get_dialog_input_has_focus()));
    typ("3"); // replaces the pre-selected "1"
    key(&ks(Key::Return));
    check("Enter in dialog applies qty and closes", !till.get_dialog_open() && till.get_last_action() == "dialog-ok:3", format!("open={} last={}", till.get_dialog_open(), till.get_last_action()));
    check("focus returned to search", till.get_search_has_focus(), String::new());
    key(&ks(Key::F3));
    key(&ks(Key::Escape));
    check("Esc cancels dialog, focus back to search", !till.get_dialog_open() && till.get_search_has_focus(), format!("open={} search_focus={}", till.get_dialog_open(), till.get_search_has_focus()));
    tc.draw_full(&tw);
    dc.draw_full(&dw);
    tc.save_png(&format!("{EVIDENCE_DIR}/a4_till.png"));
    dc.save_png(&format!("{EVIDENCE_DIR}/a4_customer_display.png"));
    check("customer display total after qty change", disp.get_total() == till.get_total(), format!("display={} till={}", disp.get_total(), till.get_total()));
    println!("selftest: {pass} passed, {fail} failed");
}
