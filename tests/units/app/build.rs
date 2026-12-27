fn main() {
    let path = std::path::PathBuf::from(std::env::var_os("OUT_DIR").unwrap());
    std::fs::write(path.join("generated.rs"), helper::code()).unwrap();
    println!("cargo::rustc-env=ANSWER_LABEL=answer");
    println!("cargo::rustc-cfg=generated");
}
