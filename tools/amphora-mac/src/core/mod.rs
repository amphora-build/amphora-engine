//! Pure control-plane modules designed for clean extraction into `amphora-core`
//! (Rust + UniFFI shared across Android, macOS SwiftUI, and Linux GTK4/amphorad).
//!
//! Keep all CLI argument parsing, process exit codes, and stdout/stderr UX in
//! `main.rs`; keep domain types, manifest/prefix/backend/registry/backup/launch-plan
//! logic inside `core::*`.

pub mod backend;
pub mod backup;
pub mod manifest;
pub mod prefix;
pub mod registry;
pub mod runner;
