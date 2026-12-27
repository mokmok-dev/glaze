#[derive(serde::Serialize)]
struct Item(String);

fn main() {
    println!("{}", Item(fmt::number()).0);
}
