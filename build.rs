fn main() {
    println!("cargo:rerun-if-changed=ui/kite.png");
    slint_build::compile_with_config(
        "ui/app.slint",
        slint_build::CompilerConfiguration::new().with_style("fluent".into()),
    )
    .unwrap();
    if std::env::var("CARGO_CFG_TARGET_OS").as_deref() == Ok("windows") {
        let out = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap()).join("icon.o");
        let status = std::process::Command::new("x86_64-w64-mingw32-windres")
            .args(["Windows/veykite.rc", "-O", "coff", "-o"])
            .arg(&out)
            .status()
            .unwrap();
        assert!(status.success());
        println!("cargo:rustc-link-arg={}", out.display());
        println!("cargo:rerun-if-changed=Windows/VeyKite.ico");
        println!("cargo:rerun-if-changed=Windows/veykite.rc");
        println!("cargo:rerun-if-changed=Windows/app.manifest");
    }
}
