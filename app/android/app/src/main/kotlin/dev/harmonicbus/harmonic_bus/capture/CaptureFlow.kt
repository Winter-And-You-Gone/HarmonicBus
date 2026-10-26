package dev.harmonicbus.harmonic_bus.capture

/**
 * Pure capture-authorization flow vocabulary (no android.* types — unit
 * tested on the JVM; the Android host wraps platform objects into these).
 */

/** Authorization/capture state machine states (see [CaptureAuthStateMachine]). */
enum class CaptureAuthState {
    /** No active sender session, or the flow finished (teardown done). */
    IDLE,

    /** Sender session active but the host activity is not resumed: launch the consent dialog on resume. */
    REQUEST_DEFERRED,

    /** Runtime POST_NOTIFICATIONS request is up (Android 13+); non-fatal if denied. */
    AWAITING_NOTIFICATION_GRANT,

    /** System MediaProjection consent dialog is up. */
    AWAITING_CONSENT,

    /** Consent granted: foreground service starting / projection acquiring / AudioRecord building. */
    STARTING,

    /** AudioRecord reader thread is feeding PCM into the Rust session. */
    CAPTURING,
}

/**
 * Opaque carrier of a positive MediaProjection consent result. `data` is the
 * platform `Intent` in production; the pure state machine only forwards it.
 */
class ConsentGrant(val resultCode: Int, val data: Any? = null)

/** Outward side effects the state machine needs (implemented by the Android host, faked in tests). */
interface CaptureFlowEffects {
    /** Open the system MediaProjection consent dialog (ActivityResult launcher). */
    fun launchConsentDialog()

    /** Request the runtime POST_NOTIFICATIONS permission (Android 13+). */
    fun requestNotificationPermission()

    /** Start [dev.harmonicbus.harmonic_bus.capture.CaptureForegroundService] with the consent result. */
    fun startCaptureService(grant: ConsentGrant)

    /** Stop the foreground service (idempotent). */
    fun stopCaptureService()

    /** User-visible fallback feedback (toasts — the Flutter UI learns the rest via the session snapshot stream). */
    fun showToast(message: String)
}

/** Stop the Rust sender session (full path: bye + worker teardown). Idempotent. */
fun interface SessionStopper {
    fun requestStopSession()
}

/**
 * Foreground-service → state-machine callbacks (pure: the machine implements
 * this so JVM tests never load an android.* type).
 */
interface CaptureServiceEvents {
    /** AudioRecord reader thread is feeding PCM. */
    fun onCaptureReady()

    /** Capture setup/start failed with a user-presentable reason. */
    fun onCaptureFailed(reason: String)

    /** MediaProjection was revoked by the user/system mid-flight. */
    fun onProjectionRevoked()
}

/**
 * Whether the notification runtime permission still needs a user grant.
 * Android 13+ only needs it for the FGS notification to be visible; denial
 * must not block capture.
 */
fun interface NotificationPermissionGate {
    fun needsUserGrant(): Boolean
}
