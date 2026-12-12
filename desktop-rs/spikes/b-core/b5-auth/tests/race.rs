// No kills: 6 threads race to renew; with the single renewal path the server must
// never see the same refresh token twice (no reuse at all), and nothing is revoked.
#[test]
fn concurrent_callers_never_reuse_a_token() {
    unsafe { std::env::set_var("B5_KILL_PROB", "0") };
    let p = std::env::temp_dir().join("b5-race.json");
    let fs = move || -> Box<dyn b5_auth::Store> { Box::new(b5_auth::FileStore(p.clone())) };
    let o = b5_auth::harness::run(b5_auth::mock::Rule::IntervalOnly, 40, 9, &fs);
    println!("{}", o.text);
    assert!(!o.revoked && !o.lost);
    assert!(!o.text.contains("reuse_in_interval"), "a token was sent twice: {}", o.text);
}
