//! Internal session layer: the same wiring as the command-line host
//! (crates/hb_host receiver.rs / sender.rs), packaged as start/stop objects
//! with shared snapshot state. Not bridged — `src/api` holds the FRB
//! surface; this module is also the seam for the future Android JNI
//! capture host.

pub(crate) mod pcm_ring;
pub(crate) mod receiver;
pub(crate) mod sender;
pub(crate) mod snapshot;

#[cfg(test)]
mod loopback;

pub(crate) use receiver::{ReceiverCore, ReceiverOptions};
pub(crate) use sender::{CaptureMode, SenderCore, SenderOptions};
