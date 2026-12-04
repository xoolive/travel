//! `cargo run --bin uniffi-bindgen -- generate --library <libtravel_ffi.a>
//! --language swift --out-dir <dir>`: one Swift file per binding crate.
fn main() {
    uniffi::uniffi_bindgen_main()
}
