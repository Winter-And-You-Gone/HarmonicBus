package dev.harmonicbus.harmonic_bus.capture

/**
 * Pairs acquire/release around a platform lock (WifiLock today). Guarantees:
 * - acquire is a no-op while already held (no double acquire on the platform lock);
 * - release without a preceding acquire is a no-op (never unbalanced);
 * - re-acquire after release works (session restart).
 *
 * The capture service owns exactly one instance per session, so the lock is
 * always released exactly once per acquire — unit tested.
 */
class LockPair(
    private val onAcquire: () -> Unit,
    private val onRelease: () -> Unit,
) {
    var held: Boolean = false
        private set

    fun acquire() {
        if (!held) {
            onAcquire()
            held = true
        }
    }

    fun release() {
        if (held) {
            onRelease()
            held = false
        }
    }
}
