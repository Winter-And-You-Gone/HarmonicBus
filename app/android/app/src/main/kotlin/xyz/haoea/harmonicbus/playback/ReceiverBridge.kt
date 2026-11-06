package xyz.haoea.harmonicbus.playback

/**
 * JNI bindings into libhb_bridge.so for the receiver keep-alive path (symbol
 * contract: crates/hb_bridge/src/session/receiver_android.rs).
 *
 * `available` guards every call: if the library is missing (broken build) the
 * receiver flow degrades to "session never active" instead of crashing.
 */
object ReceiverBridge {
    private const val LIB_NAME = "hb_bridge"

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
                    2
                }
            }
            return loadState == 1
        }

    /** Mirrors the receiver session running flag (polled by MainActivity). */
    fun isReceiverActive(): Boolean = try {
        available && nativeReceiverActive()
    } catch (t: Throwable) {
        android.util.Log.w("hb-receiver", "nativeReceiverActive failed", t)
        false
    }

    /**
     * Full receiver stop (bye + worker teardown + registry clear) for the
     * notification's "停止接收" action. Idempotent and non-RT.
     */
    fun requestStopSession() {
        try {
            if (available) nativeRequestStopReceiverSession()
        } catch (t: Throwable) {
            android.util.Log.w("hb-receiver", "nativeRequestStopReceiverSession failed", t)
        }
    }

    // Symbol names must stay in lockstep with receiver_android.rs (JNI
    // mangling: Java_xyz_haoea_harmonicbus_playback_ReceiverBridge_<name>).
    private external fun nativeReceiverActive(): Boolean

    private external fun nativeRequestStopReceiverSession()
}
