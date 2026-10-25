//! HarmonicBus 核心状态机（纯逻辑，无 I/O、无线程、无 unsafe）。
//! 契约：docs/architecture.md、docs/ffi.md。

pub mod control;
pub mod engine;
pub mod packet;
pub mod types;
