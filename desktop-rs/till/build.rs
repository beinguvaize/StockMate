fn main() {
    let var = |n: &str| std::env::var(n).unwrap_or_default();
    if var("CARGO_CFG_TARGET_ENV") == "msvc" && var("PROFILE") == "release" && !var("CARGO_CFG_TARGET_FEATURE").split(',').any(|f| f == "crt-static") {
        panic!("this exe would need VCRUNTIME140.dll on the shop PC: build in desktop-rs, without RUSTFLAGS (see .cargo/config.toml)");
    }
    // Slint's compiler calls itself for every element inside an element. These screens need just over 1 MB of
    // stack for that, and 1 MB is all that the main thread of a Windows program has.
    std::thread::Builder::new().stack_size(64 << 20).spawn(screens).unwrap().join().expect("the screens were not compiled");
}

fn screens() {
    // "fluent" only matters for the one std widget used (AboutSlint in the About dialog).
    // Translations: every visible string in ui/ is @tr("..."), English source text.
    // To bundle languages later: add .with_bundled_translations("lang") here and put
    // lang/<lang>/LC_MESSAGES/bookledger-till.po files in the package.
    // The logo (assets/logo-clear.png, the web's own file) is embedded in the exe.
    let cfg = slint_build::CompilerConfiguration::new()
        .with_style("fluent".into())
        .embed_resources(slint_build::EmbedResourcesKind::EmbedFiles);
    slint_build::compile_with_config("ui/app.slint", cfg).unwrap();
}
