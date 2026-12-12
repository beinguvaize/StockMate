fn main() {
    // "fluent" only matters for the one std widget used (AboutSlint in the About dialog).
    // Translations: every visible string in ui/ is @tr("..."), English source text.
    // To bundle languages later: add .with_bundled_translations("lang") here and put
    // lang/<lang>/LC_MESSAGES/bookledger-till.po files in the package.
    let cfg = slint_build::CompilerConfiguration::new().with_style("fluent".into());
    slint_build::compile_with_config("ui/app.slint", cfg).unwrap();
}
