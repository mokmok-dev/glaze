fn main() {
    #[cfg(feature = "side")]
    print!("{} ", side::VERSION);
    let name = std::env::args().nth(1);
    println!("CLI: {}", hello::message(name.as_deref()));
}
