package dev.harmonicbus.harmonic_bus.playback

import android.content.Context
import android.net.wifi.WifiManager
import android.util.Log

private const val TAG = "hb-receiver"
private const val LOCK_TAG = "hb-mdns"

/** The platform lock operations, injectable so the controller is JVM-testable. */
interface LockOps {
    fun acquire()

    fun release()
}

/**
 * Reference-counted holder for the mDNS multicast lock (WifiManager
 * MulticastLock, tag "hb-mdns"). The Dart side may start/stop discovery
 * repeatedly and from several entry points; the platform lock must be
 * acquired on the first reference and released only when the last one drops.
 * All methods are synchronized and idempotent.
 */
class MulticastLockController(private val ops: LockOps) {

    private var refCount = 0

    @Synchronized
    fun setHeld(held: Boolean) {
        if (held) {
            if (refCount == 0) ops.acquire()
            refCount++
        } else {
            if (refCount == 0) return
            refCount--
            if (refCount == 0) ops.release()
        }
    }

    /** Drops every reference; safe when nothing is held (idempotent). */
    @Synchronized
    fun releaseAll() {
        if (refCount == 0) return
        refCount = 0
        ops.release()
    }

    val isHeld: Boolean
        @Synchronized get() = refCount > 0

    companion object {
        @Volatile
        private var shared: MulticastLockController? = null

        /** Android entry point used by the platform channel; each call toggles one reference. */
        fun setHeld(context: Context, held: Boolean) {
            sharedInstance(context).setHeld(held)
        }

        /** Android entry point used on activity teardown. */
        fun releaseAll() {
            shared?.releaseAll()
        }

        /** Diagnostics: whether any reference is currently held. */
        fun isHeld(): Boolean = shared?.isHeld ?: false

        @Synchronized
        private fun sharedInstance(context: Context): MulticastLockController {
            shared?.let { return it }
            val wifi = context.applicationContext
                .getSystemService(Context.WIFI_SERVICE) as WifiManager
            val lock = wifi.createMulticastLock(LOCK_TAG).apply { setReferenceCounted(false) }
            return MulticastLockController(WifiManagerLockOps(lock)).also { shared = it }
        }
    }
}

/** Platform implementation; lock errors are logged, never propagated. */
private class WifiManagerLockOps(private val lock: WifiManager.MulticastLock) : LockOps {
    override fun acquire() {
        try {
            lock.acquire()
        } catch (t: RuntimeException) {
            Log.w(TAG, "multicast lock acquire failed", t)
        }
    }

    override fun release() {
        try {
            lock.release()
        } catch (t: RuntimeException) {
            Log.w(TAG, "multicast lock release failed", t)
        }
    }
}
