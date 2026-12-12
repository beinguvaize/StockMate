//! b4-chaos [seed] [devices] [bills_per_device] [fault_rate]
fn main() {
    let a: Vec<String> = std::env::args().collect();
    let seed = a.get(1).and_then(|s| s.parse().ok()).unwrap_or(20261212);
    let dev = a.get(2).and_then(|s| s.parse().ok()).unwrap_or(2);
    let n = a.get(3).and_then(|s| s.parse().ok()).unwrap_or(1200);
    let fr = a.get(4).and_then(|s| s.parse().ok()).unwrap_or(0.35);
    let r = b4_outbox::chaos::run(seed, dev, n, fr);
    println!("{}", r.text);
    if !r.failures.is_empty() { std::process::exit(1); }
}
