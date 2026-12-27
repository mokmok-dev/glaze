use proc_macro::TokenStream;

#[proc_macro]
pub fn double(input: TokenStream) -> TokenStream {
    format!("({input}) * 2").parse().unwrap()
}
