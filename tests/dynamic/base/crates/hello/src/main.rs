fn main() {
    #[cfg(feature = "side")]
    print!("{} ", side::VERSION);
    let name = std::env::args().nth(1);
    println!("{}", hello::message(name.as_deref()));
}
