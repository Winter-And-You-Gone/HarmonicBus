package dev.harmonicbus.harmonic_bus.capture

/**
 * JNI bindings into libhb_bridge.so (the same library FRB's Dart loader
 * opens — dlopen refcounting makes the double load share one instance).
 * Symbol contract: crates/hb_bridge/src/session/android_feed.rs.
 *
 * `available` guards every call: if the library is missing (broken build)
 * the capture flow degrades to "session never active" instead of crashing.
 */
object CaptureBridge : NativeCaptureLink, SessionStopper {
    private const val LIB_NAME = "hb_bridge"
    private const val TAG = "hb-capture"

    /** 0 = untried, 1 = loaded, 2 = failed. */
    @Volatile
    private var loadState = 0

    /** Lazily loads libhb_bridge.so into the JVM; idempotent and thread-safe (benign race). */
    val available: Boolean
        get() {
            if (loadState == 0) {
                loadState = try {
                    System.loadLibrary(LIB_NAME)
                    1
                } catch (t: Throwable) {
                    // A silent false here looks exactly like "session never
                    // starts" downstream; surface the cause to logcat.
                    android.util.Log.w(TAG, "libhb_bridge.so load failed; native probes disabled", t)
                    2
                }
            }
            return loadState == 1
        }

    override fun isSenderActive(): Boolean = try {
        available && nativeSenderActive()
    } catch (t: Throwable) {
        // An old/mismatched .so must degrade to "no session", never kill the
        // poller thread that drives the whole capture flow.
        android.util.Log.w(TAG, "nativeSenderActive failed", t)
        false
    }

    override fun attachFeed(): Long = if (available) nativeAttachFeed() else 0L

    override fun pushPcm(handle: Long, samples: FloatArray, tsNs: Long): Boolean =
        available && nativePushPcm(handle, samples, tsNs)

    override fun detachFeed(handle: Long) {
        if (available && handle != 0L) nativeDetachFeed(handle)
    }

    override fun requestStopSession() {
        if (available) nativeRequestStopSession()
    }

    // Symbol names must stay in lockstep with android_feed.rs (JNI mangling:
    // Java_dev_harmonicbus_harmonic_1bus_capture_CaptureBridge_<name>).
    private external fun nativeSenderActive(): Boolean

    private external fun nativeAttachFeed(): Long

    private external fun nativePushPcm(handle: Long, samples: FloatArray, tsNs: Long): Boolean

    private external fun nativeDetachFeed(handle: Long)

    private external fun nativeRequestStopSession()
}
