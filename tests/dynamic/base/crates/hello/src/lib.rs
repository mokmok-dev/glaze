pub fn message(name: Option<&str>) -> String {
    greeting::greet(name.unwrap_or("world"))
}
