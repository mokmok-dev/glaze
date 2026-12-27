fn main() {
    let name = std::env::args().nth(1);
    println!("{}", hello::message(name.as_deref()));
}
