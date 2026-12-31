//! Short sync crash test through the real binary, against the local mock server
//! (the CI runs the long one: `--sync-chaos 200`).

#[test]
fn killed_mid_send_loses_nothing_and_sends_once() {
    let dir = std::env::temp_dir().join(format!("bookledger-till-sync-chaos-test-{}", std::process::id()));
    let out = std::process::Command::new(env!("CARGO_BIN_EXE_bookledger-till"))
        .args(["--sync-chaos", "12"])
        .arg(&dir)
        .output()
        .expect("run the till binary");
    let text = String::from_utf8_lossy(&out.stdout);
    println!("{text}");
    assert!(out.status.success(), "sync chaos run failed:\n{text}\n{}", String::from_utf8_lossy(&out.stderr));
    assert!(text.contains("problems=0"), "{text}");
}
