//! Links every binding into `libtravel_ffi.a`; each keeps its own Swift
//! module (`Datalink`, `VoraciousFFI`), generated from this library.
pub use datalink_ffi;
pub use voracious_ffi;
