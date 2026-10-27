//! Preallocated SPSC PCM handoff from the capture callback (RT thread) to
//! the sender thread. Mirrors `hb_host/src/pcm_ring.rs` (that copy is
//! crate-private): docs/ffi.md forbids allocation/locks/syscalls in audio
//! callbacks — `rtrb` only, same discipline as hb_core's internal rings.
//!
//! Chunks are framed by a parallel metadata ring `(capture_ts_ns, frames)`
//! pushed *after* the samples, so the consumer always finds the payload of
//! a popped chunk fully present. When either ring cannot hold a chunk whole,
//! the chunk is dropped and counted (never partially enqueued).

use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};

use rtrb::RingBuffer;

/// Metadata entry: chunk capture timestamp + frame count.
type ChunkMeta = (u64, u32);

/// Producer half (capture callback / feed side; `&mut self`, allocation-free).
pub(crate) struct PcmRingTx {
    data: rtrb::Producer<f32>,
    meta: rtrb::Producer<ChunkMeta>,
    dropped: Arc<AtomicU64>,
}

/// Consumer half (sender thread side).
pub(crate) struct PcmRingRx {
    data: rtrb::Consumer<f32>,
    meta: rtrb::Consumer<ChunkMeta>,
    dropped: Arc<AtomicU64>,
}

/// Build a ring holding `cap_frames` frames (2 interleaved samples each)
/// and metadata for up to 512 chunks.
pub(crate) fn pcm_ring(cap_frames: usize) -> (PcmRingTx, PcmRingRx) {
    let (data_tx, data_rx) = RingBuffer::new(cap_frames * 2);
    let (meta_tx, meta_rx) = RingBuffer::new(512);
    let dropped = Arc::new(AtomicU64::new(0));
    (
        PcmRingTx {
            data: data_tx,
            meta: meta_tx,
            dropped: Arc::clone(&dropped),
        },
        PcmRingRx {
            data: data_rx,
            meta: meta_rx,
            dropped,
        },
    )
}

impl PcmRingTx {
    /// RT-safe: push one interleaved chunk. Returns `false` (and counts a
    /// drop) when the ring cannot hold it whole or the sample count is odd.
    /// Allocates nothing; the only synchronisation is rtrb's SPSC atomics.
    pub(crate) fn push(&mut self, pcm: &[f32], ts_ns: u64) -> bool {
        if pcm.is_empty() || !pcm.len().is_multiple_of(2) {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            return false;
        }
        if self.data.slots() >= pcm.len() && self.meta.slots() >= 1 {
            for &s in pcm {
                let _ = self.data.push(s); // vacancy checked above
            }
            let _ = self.meta.push((ts_ns, (pcm.len() / 2) as u32));
            true
        } else {
            self.dropped.fetch_add(1, Ordering::Relaxed);
            false
        }
    }
}

impl PcmRingRx {
    /// Pop one chunk into `out` (cleared; caller keeps capacity so the
    /// steady-state loop never reallocates). Returns
    /// `(capture_ts_ns, frames)` or `None` when empty.
    pub(crate) fn pop(&mut self, out: &mut Vec<f32>) -> Option<(u64, u32)> {
        let (ts, frames) = self.meta.pop().ok()?;
        let samples = frames as usize * 2;
        out.clear();
        for _ in 0..samples {
            // The producer pushes data before meta, so underflow cannot happen.
            out.push(self.data.pop().ok()?);
        }
        Some((ts, frames))
    }

    /// Frames currently queued (consumer view). The sender thread uses this
    /// to discard stale backlog after a scheduling stall instead of dumping
    /// seconds of audio at the receiver in one burst.
    pub(crate) fn pending_frames(&self) -> usize {
        self.data.slots() / 2
    }

    /// Chunks dropped by the producer (ring full or malformed).
    pub(crate) fn dropped(&self) -> u64 {
        self.dropped.load(Ordering::Relaxed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ring_frames_chunks_and_counts_drops() {
        let (mut tx, mut rx) = pcm_ring(480);
        assert!(tx.push(&[0.0; 960], 7)); // 480 frames
        assert!(!tx.push(&[0.0; 3], 8)); // odd sample count → dropped
        assert_eq!(rx.dropped(), 1);

        let mut out = Vec::with_capacity(2048);
        let (ts, frames) = rx.pop(&mut out).unwrap();
        assert_eq!((ts, frames), (7, 480));
        assert_eq!(out.len(), 960);
        assert!(rx.pop(&mut out).is_none());

        // Capacity is one 480-frame chunk: the next two overflow.
        assert!(tx.push(&[0.5; 960], 9));
        assert!(!tx.push(&[0.5; 960], 10));
        assert_eq!(rx.dropped(), 2);
        let (_, f2) = rx.pop(&mut out).unwrap();
        assert_eq!(f2, 480);
        assert_eq!(out[0], 0.5);
    }

    #[test]
    fn pending_frames_tracks_queued_frames() {
        let (mut tx, mut rx) = pcm_ring(480);
        assert_eq!(rx.pending_frames(), 0);
        assert!(tx.push(&[0.0; 960], 1));
        assert_eq!(rx.pending_frames(), 480);
        let mut out = Vec::with_capacity(2048);
        assert!(rx.pop(&mut out).is_some());
        assert_eq!(rx.pending_frames(), 0);
    }

    #[test]
    fn empty_push_is_rejected() {
        let (mut tx, mut rx) = pcm_ring(480);
        assert!(!tx.push(&[], 1));
        let mut out = Vec::new();
        assert!(rx.pop(&mut out).is_none());
        assert_eq!(rx.dropped(), 1);
    }
}
