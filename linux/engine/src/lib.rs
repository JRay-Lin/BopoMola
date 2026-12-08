//! The pure parts of the Linux engine (LINUX-C1 §2.2): key mapping and IBus value builders, tested on every platform.
pub mod keys;
#[cfg(unix)]
pub mod ibus_types;
