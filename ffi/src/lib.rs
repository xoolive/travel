//! Links every binding into `libtravel_ffi.a`; each keeps its own Swift
//! module (`Datalink`, `VoraciousFFI`, `Uplink1030`, `ThrustFFI`), generated from this library;
//! Travel's own (`adsb`: Beast sources decoded by rs1090) too.
pub use datalink_ffi;
pub use thrust_ffi;
pub use uplink1030_ffi;
pub use voracious_ffi;

mod adsb;
mod recording;

uniffi::setup_scaffolding!("adsb");
