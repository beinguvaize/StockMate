//! Short crash test through the real binary (the CI runs the long one: `--chaos 300`).

#[test]
fn killed_mid_save_leaves_no_half_bill() {
    let dir = std::env::temp_dir().join(format!("bookledger-till-chaos-test-{}", std::process::id()));
    let out = std::process::Command::new(env!("CARGO_BIN_EXE_bookledger-till"))
        .args(["--chaos", "40"])
        .arg(&dir)
        .output()
        .expect("run the till binary");
    let text = String::from_utf8_lossy(&out.stdout);
    println!("{text}");
    assert!(out.status.success(), "chaos run failed:\n{text}");
    assert!(text.contains("problems=0"), "{text}");
}
