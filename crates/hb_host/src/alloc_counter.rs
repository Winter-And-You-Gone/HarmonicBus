//! Counting global allocator: per-thread allocation counters used by
//! `selftest` to mechanically verify the RT zero-allocation contract
//! (docs/ffi.md: `mix_into` must not allocate; hb_core is unsafe-free and
//! cannot ship a counting allocator itself, so hb_host provides it).
//!
//! Counting is per-thread via a const-initialised `thread_local!` `Cell<u64>`
//! (no destructor, no lazy-init allocation inside the allocator), so
//! background threads allocating concurrently never pollute the measured
//! thread's delta. Only allocation events count; a bare free does not (the
//! contract forbids allocation, not deallocation). Accesses use `try_with`
//! so a teardown-phase allocation after TLS destruction degrades to an
//! uncounted pass-through instead of panicking inside the allocator.

use std::alloc::{GlobalAlloc, Layout, System};
use std::cell::Cell;
use std::sync::atomic::{AtomicU64, Ordering};

thread_local! {
    static THREAD_ALLOCS: Cell<u64> = const { Cell::new(0) };
}

/// Process-wide allocation total (informational only).
pub static TOTAL_ALLOCS: AtomicU64 = AtomicU64::new(0);

/// Process allocator: forwards to [`System`], bumping the calling thread's
/// counter on every allocation-shaped call.
pub struct CountingAlloc;

unsafe impl GlobalAlloc for CountingAlloc {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        bump();
        unsafe { System.alloc(layout) }
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        bump();
        unsafe { System.alloc_zeroed(layout) }
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        unsafe { System.dealloc(ptr, layout) }
    }

    unsafe fn realloc(&self, ptr: *mut u8, layout: Layout, new_size: usize) -> *mut u8 {
        // A moving realloc counts as one allocation event.
        bump();
        unsafe { System.realloc(ptr, layout, new_size) }
    }
}

fn bump() {
    let _ = THREAD_ALLOCS.try_with(|c| c.set(c.get().wrapping_add(1)));
    TOTAL_ALLOCS.fetch_add(1, Ordering::Relaxed);
}

/// Snapshot of this thread's allocation counter.
pub fn thread_alloc_mark() -> u64 {
    THREAD_ALLOCS.try_with(|c| c.get()).unwrap_or(0)
}

/// Allocation events performed by this thread since `mark`.
pub fn thread_alloc_delta(mark: u64) -> u64 {
    THREAD_ALLOCS
        .try_with(|c| c.get())
        .unwrap_or(mark)
        .wrapping_sub(mark)
}

#[global_allocator]
static GLOBAL: CountingAlloc = CountingAlloc;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_allocations_on_the_calling_thread() {
        let before = thread_alloc_mark();
        let v: Vec<u8> = (0..64).collect();
        assert!(thread_alloc_delta(before) >= 1, "collect allocates");

        let mark = thread_alloc_mark();
        let mut acc = 0u64;
        for i in 0..1000u64 {
            acc = acc.wrapping_add(i);
        }
        assert_eq!(
            thread_alloc_delta(mark),
            0,
            "pure arithmetic must not allocate"
        );
        assert_eq!(acc, 499_500);

        drop(v);
        assert_eq!(
            thread_alloc_delta(mark),
            0,
            "a bare free must not change the allocation count"
        );
    }
}
