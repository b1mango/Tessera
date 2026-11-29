use std::{env, fs, path::PathBuf};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let ffi = "src/ffi.rs";
    let config = "cbindgen.toml";
    let include = PathBuf::from(env::var("CARGO_MANIFEST_DIR")?).join("../../include");
    let header = include.join("tessera_core.h");
    println!("cargo:rerun-if-changed={ffi}");
    println!("cargo:rerun-if-changed={config}");
    println!("cargo:rerun-if-changed={}", header.display());

    let bindings = cbindgen::Builder::new()
        .with_config(cbindgen::Config::from_file(config)?)
        .with_src(ffi)
        .generate()?;
    let mut contents = Vec::new();
    bindings.write(&mut contents);
    if !fs::read(&header).is_ok_and(|previous| previous == contents) {
        fs::create_dir_all(include)?;
        fs::write(header, contents)?;
    }
    Ok(())
}
