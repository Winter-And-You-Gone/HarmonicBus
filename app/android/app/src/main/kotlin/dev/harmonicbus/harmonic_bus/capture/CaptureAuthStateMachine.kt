package dev.harmonicbus.harmonic_bus.capture

/**
 * Pure state machine for the MediaProjection authorization + capture
 * lifecycle (unit tested on the JVM; all platform access goes through
 * [CaptureFlowEffects] / [SessionStopper] / [NotificationPermissionGate]).
 *
 * Trigger model: the host polls the Rust session state (`isSenderActive`)
 * and feeds [onTick]; the UI start/stop buttons never talk to Kotlin
 * directly — the session becoming active IS the request to begin the
 * authorization flow (docs/ffi.md「Android JNI」seam: audio never crosses
 * Dart, so Kotlin owns capture start/end).
 *
 * Fallbacks (任务 1)：consent denied / capture failed / projection revoked
 * all stop the Rust session (bye) so the Flutter UI returns to idle via the
 * 1 Hz snapshot stream, plus a toast for immediate feedback.
 *
 * All methods are synchronized: events arrive from the poller thread, the
 * ActivityResult callbacks (main) and the service callbacks (main).
 */
class CaptureAuthStateMachine(
    private val effects: CaptureFlowEffects,
    private val stopper: SessionStopper,
    private val permissionGate: NotificationPermissionGate,
) : CaptureServiceEvents {
    var state: CaptureAuthState = CaptureAuthState.IDLE
        private set

    /** Host activity in a resumed state (dialog/service launches need it). */
    private var hostResumed = false

    @Synchronized
    fun onHostResumed() {
        hostResumed = true
        if (state == CaptureAuthState.REQUEST_DEFERRED) {
            beginRequest()
        }
    }

    @Synchronized
    fun onHostPaused() {
        hostResumed = false
    }

    /** Host is going away: tear everything down (session included). */
    @Synchronized
    fun onHostDestroyed() {
        teardown(requestStop = true, toast = null)
    }

    /**
     * Poller tick with the current session-active observation. Becoming
     * active starts the flow; becoming inactive mid-flow tears the capture
     * side down (the session is already gone — stopping it again is a no-op).
     */
    @Synchronized
    fun onTick(sessionActive: Boolean) {
        when {
            sessionActive && state == CaptureAuthState.IDLE -> beginRequest()
            !sessionActive && state == CaptureAuthState.CAPTURING -> teardown(
                requestStop = false,
                toast = null,
            )
            !sessionActive && state != CaptureAuthState.IDLE -> cancelPendingRequest()
            else -> {}
        }
    }

    /** Notification permission result: proceed to the consent dialog either way (non-fatal). */
    @Synchronized
    fun onNotificationPermissionResult(granted: Boolean) {
        if (state != CaptureAuthState.AWAITING_NOTIFICATION_GRANT) return
        if (!granted) {
            // FGS notification will be invisible on Android 13+; capture itself still works.
            effects.showToast(MSG_NOTIFICATION_DENIED)
        }
        effects.launchConsentDialog()
        state = CaptureAuthState.AWAITING_CONSENT
    }

    /**
     * Dart-side session transition (platform channel), the authoritative
     * trigger in addition to the 150 ms poller. A fresh start supersedes any
     * stale dialog state left by an earlier attempt — a dismissed system
     * dialog without a result would otherwise swallow every later request.
     */
    @Synchronized
    fun onSenderActiveChanged(active: Boolean) {
        if (!active) {
            onTick(sessionActive = false)
            return
        }
        if (state == CaptureAuthState.AWAITING_CONSENT ||
            state == CaptureAuthState.AWAITING_NOTIFICATION_GRANT ||
            state == CaptureAuthState.REQUEST_DEFERRED
        ) {
            state = CaptureAuthState.IDLE
        }
        onTick(sessionActive = true)
    }

    /** System consent dialog result (RESULT_OK = granted). */
    @Synchronized
    fun onConsentResult(granted: Boolean, grant: ConsentGrant) {
        if (state != CaptureAuthState.AWAITING_CONSENT) return // stale dialog after a stop: ignore
        if (granted) {
            effects.startCaptureService(grant)
            state = CaptureAuthState.STARTING
        } else {
            // 兜底：拒绝授权 = 本次发送作废，会话发 bye，UI 经快照流回空态。
            stopper.requestStopSession()
            effects.showToast(MSG_CONSENT_DENIED)
            state = CaptureAuthState.IDLE
        }
    }

    /** Foreground service reports the AudioRecord reader is feeding. */
    @Synchronized
    override fun onCaptureReady() {
        if (state == CaptureAuthState.STARTING) {
            state = CaptureAuthState.CAPTURING
        }
    }

    /** Foreground service reports a capture setup/start failure. */
    @Synchronized
    override fun onCaptureFailed(reason: String) {
        if (state == CaptureAuthState.STARTING || state == CaptureAuthState.CAPTURING) {
            teardown(requestStop = true, toast = "采集启动失败：$reason，已停止发送")
        }
    }

    /** MediaProjection revoked mid-flight (user stopped it from the system UI). */
    @Synchronized
    override fun onProjectionRevoked() {
        if (state == CaptureAuthState.CAPTURING || state == CaptureAuthState.STARTING) {
            teardown(requestStop = true, toast = MSG_PROJECTION_REVOKED)
        }
    }

    private fun beginRequest() {
        if (!hostResumed) {
            state = CaptureAuthState.REQUEST_DEFERRED
            return
        }
        if (permissionGate.needsUserGrant()) {
            effects.requestNotificationPermission()
            state = CaptureAuthState.AWAITING_NOTIFICATION_GRANT
            return
        }
        effects.launchConsentDialog()
        state = CaptureAuthState.AWAITING_CONSENT
    }

    /** Session went inactive while waiting for user/service: nothing to tear down yet. */
    private fun cancelPendingRequest() {
        state = CaptureAuthState.IDLE
    }

    private fun teardown(requestStop: Boolean, toast: String?) {
        if (requestStop) stopper.requestStopSession()
        effects.stopCaptureService()
        if (toast != null) effects.showToast(toast)
        state = CaptureAuthState.IDLE
    }

    companion object {
        const val MSG_CONSENT_DENIED = "录屏授权被拒绝，已停止发送"
        const val MSG_PROJECTION_REVOKED = "屏幕采集已被系统停止，已断开发送"
        const val MSG_NOTIFICATION_DENIED = "未授予通知权限，前台通知可能不显示"
    }
}
