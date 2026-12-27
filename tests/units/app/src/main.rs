#[cfg(generated)]
include!(concat!(env!("OUT_DIR"), "/generated.rs"));

fn main() {
    println!("{}={}", env!("ANSWER_LABEL"), macros::double!(VALUE));
}
