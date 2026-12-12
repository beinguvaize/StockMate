//! Kill-around-refresh harness.
use crate::mock::{self, Cfg, Rule};
use crate::{AuthError, Client, KillAt, Store};
use rand::{rngs::StdRng, Rng, SeedableRng};
use std::collections::BTreeMap;
use std::sync::Arc;
use std::time::Duration;

pub struct Outcome {
    pub text: String,
    pub revoked: bool,
    pub lost: bool,
}

pub fn run(rule: Rule, iterations: usize, seed: u64, make_store: &dyn Fn() -> Box<dyn Store>) -> Outcome {
    let interval = Duration::from_millis(120); // stands in for the 10 s default
    let m = mock::start(Cfg { rule, reuse_interval: interval, access_ttl: Duration::from_millis(40) });
    let mut rng = StdRng::seed_from_u64(seed);
    {
        let (at, rt) = m.state.lock().unwrap().sign_in(1, Duration::from_millis(40));
        make_store().save(&crate::Session { access: at, access_exp_ms: 0, refresh: rt }).unwrap();
    }
    let mut per_kill: BTreeMap<String, (u64, u64)> = BTreeMap::new(); // (runs, runs that ended revoked)
    let mut api_ok = 0u64;
    let mut transport = 0u64;
    let mut first_revoke: Option<String> = None;
    let mut revoked = false;
    for it in 0..iterations {
        let kill = if rng.random::<f64>() < kill_prob() {
            Some([KillAt::BeforeSend, KillAt::AfterSendBeforeReply, KillAt::AfterReplyBeforeSave, KillAt::AfterSave][rng.random_range(0..4)])
        } else { None };
        let slow_restart = rng.random::<bool>();
        let client = Arc::new(Client::new(&m.addr, make_store()));
        if let Some(k) = kill { client.arm_kill(rng.random_range(1..3), k); }
        // 6 concurrent callers racing to renew.
        let hs: Vec<_> = (0..6).map(|_| {
            let c = client.clone();
            std::thread::spawn(move || {
                let (mut ok, mut tr, mut rev) = (0u64, 0u64, None);
                for _ in 0..12 {
                    match c.api() {
                        Ok(()) => ok += 1,
                        Err(AuthError::Killed) => break,
                        Err(AuthError::Revoked(e)) => { rev = Some(e); break }
                        Err(_) => tr += 1,
                    }
                    std::thread::sleep(Duration::from_millis(7));
                }
                (ok, tr, rev)
            })
        }).collect();
        let mut this_rev = false;
        for h in hs {
            let (ok, tr, rev) = h.join().unwrap();
            api_ok += ok;
            transport += tr;
            if let Some(e) = rev { this_rev = true; if first_revoke.is_none() { first_revoke = Some(format!("iteration {it}, kill {kill:?}, slow restart {slow_restart}: {e}")); } }
        }
        let key = format!("{kill:?} / restart {}", if slow_restart { "after interval" } else { "immediate" });
        let ent = per_kill.entry(key).or_default();
        ent.0 += 1;
        if m.state.lock().unwrap().is_revoked(1).is_some() { ent.1 += 1; revoked = true; break; }
        if this_rev { revoked = true; break; }
        // "Restart": wait (sometimes past the reuse interval) and build a new client from the store.
        std::thread::sleep(if slow_restart { interval + Duration::from_millis(80) } else { Duration::from_millis(1) });
    }
    // Final: the stored session still works after everything.
    let lost = if revoked { true } else { Client::new(&m.addr, make_store()).api().is_err() };
    let st = m.state.lock().unwrap();
    let mut stats: Vec<_> = st.stats.iter().collect();
    stats.sort();
    let text = format!(
        "rule={rule:?} store={} iterations={iterations} seed={seed}\nserver stats: {stats:?}\nsuccessful API calls: {api_ok}; transport errors: {transport}\nper kill point (runs, runs ending revoked): {per_kill:?}\nfirst revocation: {}\nRESULT: {}\n",
        make_store().name(),
        first_revoke.or(st.is_revoked(1)).unwrap_or_else(|| "none".into()),
        if !revoked && !lost { "PASS - session never revoked, never lost" } else { "SESSION REVOKED/LOST" },
    );
    Outcome { text, revoked, lost }
}

fn kill_prob() -> f64 {
    std::env::var("B5_KILL_PROB").ok().and_then(|v| v.parse().ok()).unwrap_or(0.85)
}
