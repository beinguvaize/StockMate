#[test]
fn chaos_several_seeds() {
    for seed in [1u64, 2, 3, 4, 5] {
        let r = b4_outbox::chaos::run(seed, 2, 150, 0.35);
        println!("{}", r.text);
        assert!(r.failures.is_empty(), "seed {seed} failed: {:?}", &r.failures[..r.failures.len().min(10)]);
    }
}
#[test]
fn classification() {
    use b4_outbox::{classify_status, Failure::*};
    assert_eq!(classify_status(503), Transport);
    assert_eq!(classify_status(502), Transport);
    assert_eq!(classify_status(429), Transport);
    assert_eq!(classify_status(401), Auth);
    assert_eq!(classify_status(400), Refused);
    assert_eq!(classify_status(409), Refused);
    for s in ["pending", "unconfirmed", "done", "refused"] { assert!(!b4_outbox::label(s).to_lowercase().contains("not saved")); }
}
