//! Randomised chaos run: N devices, each with its own SQLite file and ONE sender,
//! billing while the mock drops, delays, 5xx/401s, and the sender is "killed" at
//! random points (connection dropped, file reopened).

use crate::{label, mock, send_one, Failure, KillAt};
use b3_db::db::{open, save_bill, CartLine};
use b3_db::rusqlite::params;
use rand::{rngs::StdRng, Rng, SeedableRng};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::time::{Duration, Instant};

pub struct Report {
    pub text: String,
    pub failures: Vec<String>,
}

struct DeviceResult {
    created: Vec<(String, bool)>, // (id, poison)
    labels: HashMap<String, HashSet<&'static str>>,
    attempts: Vec<(String, String, Option<Failure>, bool)>, // attempt, op, class, killed
    kills: BTreeMap<String, u64>,
    steps: u64,
    stuck: bool,
    final_states: HashMap<String, String>,
}

fn run_device(seed: u64, dev: usize, n_bills: usize, addr: String, dir: std::path::PathBuf) -> DeviceResult {
    let mut rng = StdRng::seed_from_u64(seed.wrapping_mul(31).wrapping_add(dev as u64));
    let device = format!("dev-{dev}");
    let path = dir.join(format!("{device}.db"));
    for e in ["", "-wal", "-shm"] { let _ = std::fs::remove_file(format!("{}{e}", path.display())); }
    let p = path.to_str().unwrap().to_string();
    let mut db = open(&p, None).unwrap();
    let mut token = "tok-0".to_string();
    let mut r = DeviceResult { created: vec![], labels: HashMap::new(), attempts: vec![], kills: BTreeMap::new(), steps: 0, stuck: false, final_states: HashMap::new() };
    let mut attempt_no = 0u64;
    let t0 = Instant::now();
    loop {
        // Billing continues while the sender struggles.
        if r.created.len() < n_bills && rng.random::<f64>() < 0.6 {
            for _ in 0..rng.random_range(1..4) {
                if r.created.len() >= n_bills { break; }
                let seq = r.created.len() as i64;
                let id = format!("SAL-{device}-{seq:05}-{:08x}", rng.random::<u32>());
                let lines: Vec<CartLine> = (0..rng.random_range(1..4)).map(|j| CartLine {
                    product_id: format!("P{j}"), name: "ചായ".into(), qty_milli: 1000 * rng.random_range(1..4), rate_paise: rng.random_range(500..20_000), tax_bp: 500,
                }).collect();
                save_bill(&mut db, &id, &device, seq, &lines, 0, "Kerala", "Kerala").unwrap();
                let poison = rng.random::<f64>() < 0.01;
                if poison {
                    db.execute("UPDATE outbox SET payload = substr(payload, 1, length(payload)-1) || ',\"poison\":true}' WHERE op_id=?1", params![id]).unwrap();
                }
                r.created.push((id.clone(), poison));
                r.labels.entry(id).or_default().insert(label("pending"));
            }
        }
        let kill = if rng.random::<f64>() < 0.05 {
            [KillAt::AfterPick, KillAt::AfterMarkUnconfirmed, KillAt::AfterSendBeforeReply, KillAt::AfterReplyBeforeSave][rng.random_range(0..4)]
        } else { KillAt::None };
        attempt_no += 1;
        r.steps += 1;
        let step = send_one(&db, &addr, &mut token, Duration::from_millis(150), kill, attempt_no + (dev as u64) * 10_000_000);
        match step {
            None => {
                if r.created.len() >= n_bills { break; }
            }
            Some(s) => {
                let st: String = db.query_row("SELECT state FROM outbox WHERE op_id=?1", params![s.op_id], |x| x.get(0)).unwrap();
                r.labels.entry(s.op_id.clone()).or_default().insert(label(&st));
                r.attempts.push((s.attempt.clone(), s.op_id.clone(), s.class, s.killed));
                if s.killed {
                    *r.kills.entry(format!("{kill:?}")).or_default() += 1;
                    drop(db); // the process "dies": nothing in memory survives
                    db = open(&p, None).unwrap(); // restart: reopen the file
                    token = "tok-restart".into();
                } else if matches!(s.class, Some(Failure::Transport) | Some(Failure::NeverLeft)) {
                    std::thread::sleep(Duration::from_millis(rng.random_range(0..3)));
                }
            }
        }
        if t0.elapsed() > Duration::from_secs(600) { r.stuck = true; break; }
    }
    let mut st = db.prepare("SELECT op_id, state FROM outbox").unwrap();
    r.final_states = st.query_map([], |x| Ok((x.get(0)?, x.get(1)?))).unwrap().map(|x| x.unwrap()).collect();
    let n: i64 = db.query_row("SELECT COUNT(*) FROM bills", [], |x| x.get(0)).unwrap();
    assert_eq!(n as usize, r.created.len());
    r
}

pub fn run(seed: u64, devices: usize, bills_per_device: usize, fault_rate: f64) -> Report {
    let m = mock::start(seed, fault_rate);
    let dir = std::env::temp_dir().join(format!("b4-chaos-{seed}"));
    std::fs::create_dir_all(&dir).unwrap();
    let t0 = Instant::now();
    let handles: Vec<_> = (0..devices).map(|d| {
        let (a, dir) = (m.addr.clone(), dir.clone());
        std::thread::spawn(move || run_device(seed, d, bills_per_device, a, dir))
    }).collect();
    let results: Vec<DeviceResult> = handles.into_iter().map(|h| h.join().unwrap()).collect();
    std::thread::sleep(Duration::from_millis(700)); // let abandoned / delayed requests land
    let elapsed = t0.elapsed();
    let st = m.store.lock().unwrap();
    let mut f = vec![];
    let mut total = 0usize;
    let mut poison_n = 0usize;
    let all_ids: HashSet<String> = results.iter().flat_map(|r| r.created.iter().map(|c| c.0.clone())).collect();
    for (dev, r) in results.iter().enumerate() {
        if r.stuck { f.push(format!("dev-{dev}: run did not drain within 10 min (stuck)")); }
        for (id, poison) in &r.created {
            total += 1;
            let on_server = st.writes.get(id).copied().unwrap_or(0);
            let state = r.final_states.get(id).map(String::as_str).unwrap_or("MISSING");
            if *poison {
                poison_n += 1;
                if on_server != 0 { f.push(format!("{id}: poison bill reached the server")); }
                if state != "refused" { f.push(format!("{id}: poison bill ended '{state}', expected refused")); }
            } else {
                if on_server != 1 { f.push(format!("{id}: on server {on_server} times (want exactly 1)")); }
                if state != "done" { f.push(format!("{id}: ended '{state}' (stuck or wrong)")); }
                if on_server == 1 && r.labels[id].contains(label("refused")) { f.push(format!("{id}: was shown 'refused' but it is saved")); }
            }
        }
        // FIFO: the server's first-write order for this device must follow device_seq.
        let seqs: Vec<i64> = st.order.iter().filter(|o| o.0 == format!("dev-{dev}")).map(|o| o.1).collect();
        if seqs.windows(2).any(|w| w[0] >= w[1]) { f.push(format!("dev-{dev}: server saw bills out of FIFO order")); }
        // Honesty: a "definitely not written" verdict must never meet a server write.
        for (att, op, class, killed) in &r.attempts {
            let srv = st.attempts.get(att).copied().unwrap_or("never-arrived");
            match class {
                Some(Failure::NeverLeft) if srv != "never-arrived" => f.push(format!("{att}: client said never-left, server {srv}")),
                Some(Failure::Refused) if srv != "refused" => f.push(format!("{att}: client said refused, server {srv}")),
                Some(Failure::Auth) if srv == "wrote" => f.push(format!("{att}: client said auth, server wrote")),
                None if !killed && srv == "never-arrived" => f.push(format!("{att} ({op}): client says saved, server never saw it")),
                _ => {}
            }
        }
    }
    for id in st.writes.keys() { if !all_ids.contains(id) { f.push(format!("server has unknown bill {id}")); } }
    let ambiguous_written = results.iter().flat_map(|r| &r.attempts).filter(|a| a.2 == Some(Failure::Transport) && st.attempts.get(&a.0) == Some(&"wrote")).count();
    let dup = st.attempts.values().filter(|v| **v == "duplicate").count();
    let mut kills: BTreeMap<String, u64> = BTreeMap::new();
    for r in &results { for (k, v) in &r.kills { *kills.entry(k.clone()).or_default() += v; } }
    let steps: u64 = results.iter().map(|r| r.steps).sum();
    let mut faults: Vec<_> = st.fault_counts.iter().collect();
    faults.sort();
    let text = format!(
        "seed={seed} devices={devices} bills={total} (poison/refusable={poison_n}) fault_rate={fault_rate} elapsed={elapsed:?}\n\
         server: {} bills written, {} duplicate deliveries answered {{duplicate:true}}\n\
         sender steps={steps}; ambiguous failures where the server HAD written={ambiguous_written}\n\
         faults injected: {faults:?}\n\
         kills: {kills:?}\n\
         RESULT: {}\n{}",
        st.writes.len(), dup,
        if f.is_empty() { "PASS - every bill on the server exactly once, FIFO per device, none lost, none stuck, no ambiguous failure reported as not saved" } else { "FAIL" },
        f.iter().take(50).cloned().collect::<Vec<_>>().join("\n"),
    );
    let _ = std::fs::remove_dir_all(&dir);
    Report { text, failures: f }
}
