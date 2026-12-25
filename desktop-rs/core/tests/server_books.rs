//! `books` against the SERVER's own functions: made-up shops, and the SQL that asks the live bodies
//! about them. No difference allowed.
//!
//! To record (on the DEV project only, after a function or the cases change):
//!   RUST_BOOKS_SQL=/tmp/books.sql cargo test -p bookledger-core --test server_books
//! Run that file there, in one session. It gives one text, `answers`: save it as
//! `tests/server_books.txt`. It reads and writes no shop: the functions run as copies over
//! temporary tables, and everything is gone with the session. Its first line has the md5 of every
//! function that was asked.

use bookledger_core::books::*;
use std::fmt::Write;

const SHOPS: u32 = 80;
const FUNCTIONS: [&str; 6] = ["sale_order_discount_shares(text)", "sale_gst_amount(text,text,numeric)", "sales_return_gst_amount(text,uuid,text,numeric)", "sale_void_for_books(uuid,text)", "get_pl_ranged(uuid,date,date)", "get_dashboard_kpis(uuid,text)"];
/// From, to. All days of the cases are in the first.
const RANGES: [(&str, &str); 3] = [("2026-11-01", "2027-01-31"), ("2026-12-24", "2026-12-24"), ("2026-12-25", "2026-12-31")];
const TODAY: &str = "2026-12-24";

struct Dice(u64);
impl Dice {
    fn to(&mut self, n: u64) -> u64 {
        self.0 ^= self.0 << 13;
        self.0 ^= self.0 >> 7;
        self.0 ^= self.0 << 17;
        (self.0 >> 20) % n
    }
    fn between(&mut self, a: i64, b: i64) -> i64 {
        a + self.to((b - a + 1) as u64) as i64
    }
    fn one<T: Copy>(&mut self, of: &[T]) -> T {
        of[self.to(of.len() as u64) as usize]
    }
}

/// Quantity and rate in millionths; their product fits in millionths.
struct Line {
    qty: i64,
    rate: i64,
    percent: Option<i64>,
    share: Option<i64>,
    cost: Option<i64>,
    deleted: bool,
}
impl Line {
    fn value(&self) -> i64 {
        i64::try_from(self.qty as i128 * self.rate as i128 / 1_000_000).unwrap()
    }
}
struct Sale {
    total: Option<i64>,
    cogs: Option<i64>,
    discount: Option<i64>,
    after_discount: Option<bool>,
    voided: bool,
    status: Option<&'static str>,
    paid: Option<&'static str>,
    date: String,
    deleted: bool,
    lines: Vec<Line>,
}
struct Return {
    /// Which bill; past the last: one that is not there.
    sale: Option<usize>,
    total: i64,
    date: String,
    deleted: bool,
    lines: Vec<Line>,
}
struct Amount {
    amount: Option<i64>,
    date: String,
    deleted: bool,
    left_out: Option<bool>,
}
struct Product {
    low: Option<i64>,
    min: Option<i64>,
    own: Option<i64>,
    kind: Option<&'static str>,
    deleted: bool,
    places: Vec<Option<i64>>,
}
struct Shop {
    /// None: no profile at all.
    mode: Option<Option<&'static str>>,
    sales: Vec<Sale>,
    returns: Vec<Return>,
    expenses: Vec<Amount>,
    purchases: Vec<Amount>,
    clients: Vec<Amount>,
    products: Vec<Product>,
}

fn date(d: &mut Dice) -> String {
    let day = d.one(&["2026-12-23", "2026-12-24", "2026-12-24", "2026-12-25", "2026-11-01", "2027-01-31", "2026-12-31"]);
    let time = d.one(&["", "", "", "T19:00:00.000Z", "T18:29:59Z", "T18:30:00+00:00", " 03:15:07.123456+00", "T00:10:00+05:30", "T23:59", " 01:00:00-0800"]);
    format!("{day}{time}")
}

fn line(d: &mut Dice) -> Line {
    // the decimals of the two together are six at most
    let (qty, rate) = match d.to(4) {
        0 => (d.between(1, 9_999) * 1_000, d.between(0, 99_999_999) * 1_000),
        1 => (d.between(1, 99) * 10_000, d.between(0, 9_999_999) * 100),
        _ => (d.between(1, 40) * 1_000_000, d.between(0, 999_999) * 10_000),
    };
    let percent = d.one(&[None, Some(0), Some(250_000), Some(5_000_000), Some(12_000_000), Some(18_000_000), Some(18_000_000), Some(28_000_000), Some(12_500_000)]);
    Line { qty, rate, percent, share: None, cost: None, deleted: d.to(12) == 0 }
}

fn amount(d: &mut Dice) -> Amount {
    Amount { amount: (d.to(15) > 0).then(|| d.between(-50_000, 5_000_000) * d.one(&[10_000, 10_000, 100])), date: date(d), deleted: d.to(8) == 0, left_out: d.one(&[None, Some(false), Some(true)]) }
}

fn shops() -> Vec<Shop> {
    let mut d = Dice(0x9E37_79B9_7F4A_7C15);
    (0..SHOPS).map(|n| {
        let mode = [Some(Some("EXCLUSIVE")), Some(Some("INCLUSIVE")), Some(Some("NONE")), Some(None), Some(Some("inclusive")), Some(Some("OTHER")), None, Some(Some("EXCLUSIVE"))][n as usize % 8];
        let sales: Vec<Sale> = (0..25).map(|_| {
            let lines: Vec<Line> = (0..d.between(0, 6)).map(|_| line(&mut d)).collect();
            let goods: i64 = lines.iter().map(Line::value).sum();
            // the saved total: about right, a little off, or much too small
            let total = match d.to(10) { 0 => None, 1 => Some(d.between(0, 100) * 10_000), _ => Some((goods / 10_000 + d.between(-100, 100)) * 10_000) };
            Sale {
                total,
                cogs: (d.to(6) > 0).then(|| d.between(0, 9_999_999) * d.one(&[100, 10_000])),
                discount: d.one(&[None, Some(0), Some(500_000_000), Some(33_330_000), Some(1_005_000), Some(-20_000_000), Some(10_000)]),
                after_discount: d.one(&[None, Some(false), Some(true), Some(true), Some(true)]),
                voided: d.to(12) == 0,
                status: d.one(&[None, Some("COMPLETED"), Some("COMPLETED"), Some("COMPLETED"), Some("Voided"), Some("CANCELLED"), Some("PENDING")]),
                paid: d.one(&[None, Some("PAID"), Some("PAID"), Some("PENDING"), Some("PARTIAL"), Some("refunded")]),
                date: date(&mut d),
                deleted: d.to(12) == 0,
                lines,
            }
        }).collect();
        let returns = (0..10).map(|_| {
            let lines: Vec<Line> = (0..d.between(0, 4)).map(|_| {
                let mut l = line(&mut d);
                l.share = d.one(&[None, Some(0), Some(l.value() / 3), Some(l.value() / 30_000 * 10_000)]);
                l.cost = (d.to(5) > 0).then(|| d.between(0, 9_999_999) * 100);
                l
            }).collect();
            let goods: i64 = lines.iter().map(Line::value).sum();
            Return { sale: d.one(&[None, Some(0), Some(1)]).map(|_: usize| d.to(27) as usize), total: goods / 10_000 * 10_000, date: date(&mut d), deleted: d.to(8) == 0, lines }
        }).collect();
        Shop {
            mode,
            sales,
            returns,
            expenses: (0..8).map(|_| amount(&mut d)).collect(),
            purchases: (0..5).map(|_| amount(&mut d)).collect(),
            clients: (0..4).map(|_| amount(&mut d)).collect(),
            products: (0..12).map(|_| Product {
                low: d.one(&[None, Some(0), Some(5_000_000), Some(12_500_000)]),
                min: d.one(&[None, Some(3_000_000)]),
                own: d.one(&[None, Some(-1_000_000), Some(0), Some(5_000_000), Some(10_000_000), Some(12_500_000), Some(40_000_000)]),
                kind: d.one(&[None, Some(""), Some("STANDARD"), Some("raw"), Some("SERVICE")]),
                deleted: d.to(8) == 0,
                places: (0..d.to(4)).map(|_| d.one(&[None, Some(0), Some(-2_000_000), Some(5_000_000), Some(7_250_000)])).collect(),
            }).collect(),
        }
    }).collect()
}

fn num(n: Option<i64>) -> String {
    let Some(n) = n else { return "NULL".into() };
    let a = n.unsigned_abs();
    format!("{}{}.{:06}", if n < 0 { "-" } else { "" }, a / 1_000_000, a % 1_000_000)
}
fn txt(s: Option<&str>) -> String {
    s.map_or("NULL".into(), |s| format!("'{s}'"))
}
fn yes(b: Option<bool>) -> &'static str {
    match b { None => "NULL", Some(true) => "true", Some(false) => "false" }
}
fn gone(b: bool) -> &'static str {
    if b { "'2026-12-30 10:00+00'" } else { "NULL" }
}

fn sql(shops: &[Shop]) -> String {
    let mut t: Vec<(&str, &str, Vec<String>)> = vec![
        ("business_profile", "tenant_id uuid, tax_mode text", vec![]),
        ("sales", "id text, tenant_id uuid, \"totalAmount\" numeric, \"totalCogs\" numeric, discount numeric, gst_after_discount boolean, voided_at timestamptz, status text, \"paymentStatus\" text, \"paymentMethod\" text, date text, deleted_at timestamptz", vec![]),
        ("sale_items", "sale_id text, tenant_id uuid, line_no int, quantity numeric, rate numeric, tax_rate numeric, deleted_at timestamptz, line_total numeric GENERATED ALWAYS AS (quantity * rate) STORED", vec![]),
        ("sales_returns", "id text, tenant_id uuid, sale_id text, total_amount numeric, date text, deleted_at timestamptz", vec![]),
        ("sales_return_items", "return_id text, tenant_id uuid, line_no int, quantity numeric, rate numeric, tax_rate numeric, discount_share numeric, cost_price numeric, deleted_at timestamptz, line_total numeric GENERATED ALWAYS AS (quantity * rate) STORED", vec![]),
        ("expenses", "tenant_id uuid, amount numeric, date text, deleted_at timestamptz, exclude_from_pl boolean", vec![]),
        ("purchases", "tenant_id uuid, total_amount numeric, date text, deleted_at timestamptz", vec![]),
        ("clients", "tenant_id uuid, outstanding_balance numeric, deleted_at timestamptz", vec![]),
        ("products", "id text, tenant_id uuid, \"lowStockThreshold\" numeric, min_stock numeric, stock numeric, product_type text, deleted_at timestamptz", vec![]),
        ("inventory_balances", "tenant_id uuid, product_id text, quantity numeric", vec![]),
        ("routes", "tenant_id uuid, status text, deleted_at timestamptz", vec![]),
    ];
    let mut add = |table: &str, row: String| t.iter_mut().find(|x| x.0 == table).unwrap().2.push(format!("({row})"));
    for (n, s) in shops.iter().enumerate() {
        let u = format!("'00000000-0000-0000-0000-{n:012}'");
        if let Some(mode) = s.mode {
            add("business_profile", format!("{u},{}", txt(mode)));
        }
        for (i, b) in s.sales.iter().enumerate() {
            add("sales", format!("'{n}-{i}',{u},{},{},{},{},{},{},{},'CASH','{}',{}", num(b.total), num(b.cogs), num(b.discount), yes(b.after_discount), gone(b.voided), txt(b.status), txt(b.paid), b.date, gone(b.deleted)));
            for (k, l) in b.lines.iter().enumerate() {
                add("sale_items", format!("'{n}-{i}',{u},{},{},{},{},{}", k + 1, num(Some(l.qty)), num(Some(l.rate)), num(l.percent), gone(l.deleted)));
            }
        }
        for (i, r) in s.returns.iter().enumerate() {
            let of = r.sale.map(|k| format!("{n}-{k}"));
            add("sales_returns", format!("'{n}-{i}',{u},{},{},'{}',{}", txt(of.as_deref()), num(Some(r.total)), r.date, gone(r.deleted)));
            for (k, l) in r.lines.iter().enumerate() {
                add("sales_return_items", format!("'{n}-{i}',{u},{},{},{},{},{},{},{}", k + 1, num(Some(l.qty)), num(Some(l.rate)), num(l.percent), num(l.share), num(l.cost), gone(l.deleted)));
            }
        }
        s.expenses.iter().for_each(|a| add("expenses", format!("{u},{},'{}',{},{}", num(a.amount), a.date, gone(a.deleted), yes(a.left_out))));
        s.purchases.iter().for_each(|a| add("purchases", format!("{u},{},'{}',{}", num(a.amount), a.date, gone(a.deleted))));
        s.clients.iter().for_each(|a| add("clients", format!("{u},{},{}", num(a.amount), gone(a.deleted))));
        for (i, p) in s.products.iter().enumerate() {
            add("products", format!("'{n}-{i}',{u},{},{},{},{},{}", num(p.low), num(p.min), num(p.own), txt(p.kind), gone(p.deleted)));
            p.places.iter().for_each(|q| add("inventory_balances", format!("{u},'{n}-{i}',{}", num(*q))));
        }
    }
    let mut out = String::new();
    for (name, columns, rows) in &t {
        writeln!(out, "CREATE TEMP TABLE t_{name} ({columns});").unwrap();
        if rows.is_empty() {
            continue;
        }
        let into: Vec<&str> = columns.split(", ").filter(|c| !c.contains("GENERATED")).map(|c| c.split(' ').next().unwrap()).collect();
        writeln!(out, "INSERT INTO t_{name} ({}) VALUES\n{};", into.join(", "), rows.join(",\n")).unwrap();
    }
    let list = |l: Vec<String>| l.join(", ");
    writeln!(
        out,
        r#"CREATE INDEX ON t_sales (id);
CREATE INDEX ON t_sale_items (sale_id);
CREATE INDEX ON t_sales_return_items (return_id);
DO $x$
DECLARE
  sig text;
  f text;
  n text;
BEGIN
  FOREACH sig IN ARRAY ARRAY[{sigs}] LOOP
    f := pg_get_functiondef(('public.' || sig)::regprocedure);
    f := replace(f, 'public.is_global_admin()', 'true');
    f := replace(f, 'public.current_tenant_id()', 'NULL::uuid');
    FOREACH n IN ARRAY ARRAY[{names}] LOOP f := replace(f, 'public.' || n || '(', 'pg_temp.' || n || '('); END LOOP;
    FOREACH n IN ARRAY ARRAY[{tables}] LOOP f := regexp_replace(f, 'public\.' || n || '\M', 'pg_temp.t_' || n, 'g'); END LOOP;
    IF f ~ 'public\.' THEN RAISE EXCEPTION 'still reads a real table or function: %', sig; END IF;
    IF f !~ 'FUNCTION pg_temp\.' THEN RAISE EXCEPTION 'would replace a real function: %', sig; END IF;
    EXECUTE f;
  END LOOP;
END $x$;
WITH m AS (SELECT x.t, b.tax_mode FROM (SELECT DISTINCT tenant_id AS t FROM t_sales) x LEFT JOIN t_business_profile b ON b.tenant_id = x.t),
a(k, v) AS (
  SELECT 0, (SELECT string_agg(proname || '=' || md5(prosrc), ' ' ORDER BY proname) FROM pg_proc WHERE oid = ANY (ARRAY[{procs}]::oid[]))
  UNION ALL
  SELECT 1, (SELECT string_agg(round(pg_temp.sale_gst_amount(s.id, m.tax_mode, s."totalAmount") * 100)::bigint::text, ',' ORDER BY split_part(s.id, '-', 1)::int, split_part(s.id, '-', 2)::int) FROM t_sales s JOIN m ON m.t = s.tenant_id)
  UNION ALL
  SELECT 2, (SELECT string_agg(round(pg_temp.sales_return_gst_amount(r.id, m.t, m.tax_mode, r.total_amount) * 100)::bigint::text, ',' ORDER BY split_part(r.id, '-', 1)::int, split_part(r.id, '-', 2)::int) FROM t_sales_returns r JOIN m ON m.t = r.tenant_id)
  UNION ALL
  SELECT 3, (SELECT string_agg(concat_ws(',', round(p.revenue_net * 100)::bigint, round(p.output_gst * 100)::bigint, round(p.cogs * 100)::bigint, round(p.returns_total * 100)::bigint, round(p.expenses * 100)::bigint, round(p.gross_profit * 100)::bigint, round(p.net_profit * 100)::bigint), ';' ORDER BY m.t, d.o)
               FROM m CROSS JOIN (VALUES {ranges}) d(o, a, b) CROSS JOIN LATERAL pg_temp.get_pl_ranged(m.t, d.a, d.b) p)
  UNION ALL
  SELECT 4, (SELECT string_agg(concat_ws(',', round((j->>'today_sales')::numeric * 1000000)::bigint, round((j->>'today_expenses')::numeric * 1000000)::bigint, round((j->>'today_purchases')::numeric * 1000000)::bigint, round((j->>'outstanding_collections')::numeric * 1000000)::bigint, j->>'total_products', j->>'low_stock_items', j->>'low_stock_on_shelf'), ';' ORDER BY m.t)
               FROM m CROSS JOIN LATERAL pg_temp.get_dashboard_kpis(m.t, '{TODAY}') j)
)
SELECT string_agg(v, E'\n' ORDER BY k) AS answers FROM a;"#,
        sigs = list(FUNCTIONS.iter().map(|f| format!("'{f}'")).collect()),
        names = list(FUNCTIONS.iter().map(|f| format!("'{}'", f.split('(').next().unwrap())).collect()),
        tables = list(t.iter().map(|x| format!("'{}'", x.0)).collect()),
        procs = list(FUNCTIONS.iter().map(|f| format!("'public.{f}'::regprocedure::oid")).collect()),
        ranges = list(RANGES.iter().enumerate().map(|(i, (a, b))| format!("({i}, '{a}'::date, '{b}'::date)")).collect()),
    )
    .unwrap();
    out
}

/// The four lines below the md5s, from the core.
fn answers(shops: &[Shop]) -> [String; 4] {
    let bills = |s: &Shop, b: &Sale| {
        let lines: Vec<&Line> = b.lines.iter().filter(|l| !l.deleted).collect();
        let values: Vec<i64> = lines.iter().map(|l| l.value()).collect();
        let shares = if b.after_discount == Some(true) { discount_shares(&values, b.discount.unwrap_or(0)) } else { vec![0; lines.len()] };
        let lines: Vec<GstLine> = lines.iter().zip(shares).map(|(l, share_micro)| GstLine { value_micro: l.value(), share_micro, gst_bp: rate_bp(l.percent.unwrap_or(0)).unwrap() }).collect();
        gst(&lines, tax_mode(s.mode.flatten()), b.total.unwrap_or(0))
    };
    let back = |s: &Shop, r: &Return| {
        let lines: Vec<GstLine> = r.lines.iter().filter(|l| !l.deleted).map(|l| GstLine { value_micro: l.value(), share_micro: l.share.unwrap_or(0), gst_bp: rate_bp(l.percent.unwrap_or(0)).unwrap() }).collect();
        gst(&lines, tax_mode(s.mode.flatten()), r.total)
    };
    let in_books = |b: &Sale| counts(b.voided.then_some("then"), b.status, b.paid);
    let pl = |s: &Shop, (from, to): (&str, &str)| {
        let (from, to) = (written_day(from).unwrap(), written_day(to).unwrap());
        let here = |date: &str| (from..=to).contains(&written_day(date).unwrap());
        let mut p = Period::default();
        for b in s.sales.iter().filter(|b| !b.deleted && in_books(b) && here(&b.date)) {
            p.sale(b.total.unwrap_or(0), b.cogs.unwrap_or(0), bills(s, b));
        }
        // a deleted bill is still asked whether it is voided
        for r in s.returns.iter().filter(|r| !r.deleted && here(&r.date) && r.sale.and_then(|k| s.sales.get(k)).is_none_or(in_books)) {
            p.returned(r.total, r.lines.iter().filter(|l| !l.deleted).map(|l| (l.qty, l.cost.unwrap_or(0))), back(s, r));
        }
        s.expenses.iter().filter(|e| !e.deleted && e.left_out != Some(true) && here(&e.date)).for_each(|e| p.expense(e.amount.unwrap_or(0)));
        let p = p.pl();
        [p.revenue_net, p.output_gst, p.cogs, p.returns_total, p.expenses, p.gross_profit, p.net_profit].map(|n| n.to_string()).join(",")
    };
    let kpis = |s: &Shop| {
        let today = |date: &str| india_day(date) == written_day(TODAY);
        let sum = |l: &[Amount], day: bool| l.iter().filter(|a| !a.deleted && (!day || today(&a.date))).filter_map(|a| a.amount).sum::<i64>();
        let kept: Vec<&Product> = s.products.iter().filter(|p| !p.deleted).collect();
        let stock: Vec<&&Product> = kept.iter().filter(|p| stocked(p.kind)).collect();
        let low = stock.iter().filter(|p| needs_restock(&p.places.iter().map(|q| q.unwrap_or(0)).collect::<Vec<_>>(), p.own.unwrap_or(0), level(p.low, p.min))).count();
        let shelf = stock.iter().filter(|p| low_on_shelf(p.own.unwrap_or(0), level(p.low, p.min))).count();
        let sales: i64 = s.sales.iter().filter(|b| !b.deleted && in_books(b) && today(&b.date)).filter_map(|b| b.total).sum();
        [sales, sum(&s.expenses, true), sum(&s.purchases, true), sum(&s.clients, false), kept.len() as i64, low as i64, shelf as i64].map(|n| n.to_string()).join(",")
    };
    let join = |v: Vec<String>, by: &str| v.join(by);
    [
        join(shops.iter().flat_map(|s| s.sales.iter().map(move |b| bills(s, b).to_string())).collect(), ","),
        join(shops.iter().flat_map(|s| s.returns.iter().map(move |r| back(s, r).to_string())).collect(), ","),
        join(shops.iter().flat_map(|s| RANGES.iter().map(move |r| pl(s, *r))).collect(), ";"),
        join(shops.iter().map(kpis).collect(), ";"),
    ]
}

#[test]
fn the_question_can_be_written() {
    let shops = shops();
    let sql = sql(&shops);
    // the cases have what they are for
    let a = answers(&shops);
    let some = |s: &str| s.split([',', ';']).filter(|n| *n != "0").count();
    assert!(some(&a[0]) > 800 && some(&a[1]) > 200 && some(&a[2]) > 1000, "{} {} {}", some(&a[0]), some(&a[1]), some(&a[2]));
    if let Ok(to) = std::env::var("RUST_BOOKS_SQL") {
        std::fs::write(&to, &sql).unwrap();
        println!("{} KB in {to}", sql.len() / 1024);
    }
}

#[test]
#[ignore = "the server's answers are not recorded yet"]
fn the_servers_answers() {
    let saved = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/tests/server_books.txt")).unwrap();
    let saved: Vec<&str> = saved.lines().collect();
    for (what, core, server) in ["GST of a bill", "GST of a return", "profit and loss", "the day"].iter().zip(answers(&shops())).zip(&saved[1..]).map(|((w, c), s)| (w, c, s)) {
        let by = if core.contains(';') { ';' } else { ',' };
        let (c, s): (Vec<&str>, Vec<&str>) = (core.split(by).collect(), server.split(by).collect());
        assert_eq!(c.len(), s.len(), "{what}");
        let off: Vec<_> = c.iter().zip(&s).enumerate().filter(|(_, (c, s))| c != s).collect();
        assert!(off.is_empty(), "{what}: {} of {} differ (core, server), first {:?}", off.len(), c.len(), &off[..off.len().min(3)]);
    }
    assert_eq!(saved.len(), 5);
}
