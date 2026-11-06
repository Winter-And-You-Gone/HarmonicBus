package xyz.haoea.harmonicbus.capture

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

    /**
     * 所有 native 调用都必须经 try/catch：JNI 符号与 Kotlin 包名不匹配时抛出的是
     * `UnsatisfiedLinkError`（一个 Error，不是 Exception），漏掉一处就会让整个进程
     * 闪退——2026-11-07 现场：包名改到 `xyz.haoea.harmonicbus` 后 Rust 侧符号没跟着
     * 改，`attachFeed()` 没有兜底，用户一授权录屏就闪退。
     */
    override fun attachFeed(): Long = try {
        if (available) nativeAttachFeed() else 0L
    } catch (t: Throwable) {
        android.util.Log.w(TAG, "nativeAttachFeed failed", t)
        0L
    }

    override fun pushPcm(handle: Long, samples: FloatArray, tsNs: Long): Boolean = try {
        available && nativePushPcm(handle, samples, tsNs)
    } catch (t: Throwable) {
        // RT 路径：只在异常时打日志（正常每 10ms 一次，日志会淹掉 logcat）。
        android.util.Log.w(TAG, "nativePushPcm failed", t)
        false
    }

    override fun detachFeed(handle: Long) {
        try {
            if (available && handle != 0L) nativeDetachFeed(handle)
        } catch (t: Throwable) {
            android.util.Log.w(TAG, "nativeDetachFeed failed", t)
        }
    }

    override fun requestStopSession() {
        try {
            if (available) nativeRequestStopSession()
        } catch (t: Throwable) {
            android.util.Log.w(TAG, "nativeRequestStopSession failed", t)
        }
    }

    // Symbol names must stay in lockstep with android_feed.rs (JNI mangling:
    // Java_xyz_haoea_harmonicbus_capture_CaptureBridge_<name>). 改包名/改类名
    // 必须同时改两边，否则 native 方法解析失败。scripts/check-jni-symbols.py 会拦。
    private external fun nativeSenderActive(): Boolean

    private external fun nativeAttachFeed(): Long

    private external fun nativePushPcm(handle: Long, samples: FloatArray, tsNs: Long): Boolean

    private external fun nativeDetachFeed(handle: Long)

    private external fun nativeRequestStopSession()
}
