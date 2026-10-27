package dev.harmonicbus.harmonic_bus.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test

/**
 * Authorization state machine tests (deterministic, no Android framework, no
 * sleeps): effects are recorded by fakes, the session-active flag is driven
 * by hand exactly as the 150 ms poller would deliver it.
 */
class CaptureAuthStateMachineTest {

    private lateinit var effects: FakeEffects
    private lateinit var stopper: FakeStopper
    private lateinit var machine: CaptureAuthStateMachine

    /** Default gate: no runtime notification permission request needed. */
    private var permissionNeeded = false

    @Before
    fun setUp() {
        effects = FakeEffects()
        stopper = FakeStopper()
        machine = CaptureAuthStateMachine(
            effects = effects,
            stopper = stopper,
            permissionGate = { permissionNeeded },
        )
    }

    // —— 启动与弹窗 ——

    @Test
    fun `session becoming active launches consent dialog`() {
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        assertEquals(CaptureAuthState.AWAITING_CONSENT, machine.state)
        assertEquals(1, effects.consentLaunches)
        assertEquals(0, effects.permissionRequests)
    }

    @Test
    fun `repeated active ticks do not re-launch the dialog`() {
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        machine.onTick(sessionActive = true)
        machine.onTick(sessionActive = true)
        assertEquals(1, effects.consentLaunches)
    }

    @Test
    fun `a fresh dart start supersedes a stale consent state`() {
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        assertEquals(CaptureAuthState.AWAITING_CONSENT, machine.state)

        // A system dialog dismissed without a result leaves the machine in
        // AWAITING_CONSENT; a new Dart-side start must still request consent.
        machine.onSenderActiveChanged(active = true)
        assertEquals(CaptureAuthState.AWAITING_CONSENT, machine.state)
        assertEquals(2, effects.consentLaunches)
    }

    @Test
    fun `dart stop tears the capture side down`() {
        captureStarted()
        machine.onSenderActiveChanged(active = false)
        assertEquals(CaptureAuthState.IDLE, machine.state)
        assertEquals(1, effects.serviceStops)
        // The session was stopped from the UI already — no second stop.
        assertEquals(0, stopper.stopRequests)
    }

    @Test
    fun `notification permission is requested first when needed and denial is non-fatal`() {
        permissionNeeded = true
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        assertEquals(CaptureAuthState.AWAITING_NOTIFICATION_GRANT, machine.state)
        assertEquals(1, effects.permissionRequests)
        assertEquals(0, effects.consentLaunches)

        machine.onNotificationPermissionResult(granted = false)
        assertEquals(CaptureAuthState.AWAITING_CONSENT, machine.state)
        assertEquals(1, effects.consentLaunches)
        assertTrue(effects.toasts.any { it == CaptureAuthStateMachine.MSG_NOTIFICATION_DENIED })
    }

    @Test
    fun `request is deferred while host is paused and starts on resume`() {
        machine.onTick(sessionActive = true) // host not resumed yet
        assertEquals(CaptureAuthState.REQUEST_DEFERRED, machine.state)
        assertEquals(0, effects.consentLaunches)

        machine.onHostResumed()
        assertEquals(CaptureAuthState.AWAITING_CONSENT, machine.state)
        assertEquals(1, effects.consentLaunches)
    }

    // —— 授权同意 → 捕获 ——

    @Test
    fun `consent granted starts the service then capture ready enters capturing`() {
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        machine.onConsentResult(granted = true, ConsentGrant(-1, Any()))
        assertEquals(CaptureAuthState.STARTING, machine.state)
        assertEquals(1, effects.serviceStarts)

        machine.onCaptureReady()
        assertEquals(CaptureAuthState.CAPTURING, machine.state)
    }

    @Test
    fun `consent denied stops the session and returns to idle`() {
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        machine.onConsentResult(granted = false, ConsentGrant(0, null))
        assertEquals(CaptureAuthState.IDLE, machine.state)
        assertEquals(1, stopper.stopRequests)
        assertEquals(0, effects.serviceStarts)
        assertTrue(effects.toasts.contains(CaptureAuthStateMachine.MSG_CONSENT_DENIED))
    }

    @Test
    fun `stale consent result after the session stopped is ignored`() {
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        machine.onTick(sessionActive = false) // user stopped the sender, dialog still up
        assertEquals(CaptureAuthState.IDLE, machine.state)

        machine.onConsentResult(granted = true, ConsentGrant(-1, Any()))
        assertEquals(CaptureAuthState.IDLE, machine.state)
        assertEquals(0, effects.serviceStarts)
        assertEquals(0, stopper.stopRequests)
    }

    // —— 中途撤销 / 会话消失 ——

    @Test
    fun `projection revoked mid-capture stops session and service`() {
        captureStarted()
        machine.onProjectionRevoked()
        assertEquals(CaptureAuthState.IDLE, machine.state)
        assertEquals(1, stopper.stopRequests)
        assertEquals(1, effects.serviceStops)
        assertTrue(effects.toasts.contains(CaptureAuthStateMachine.MSG_PROJECTION_REVOKED))
    }

    @Test
    fun `capture start failure stops session and service with a toast`() {
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        machine.onConsentResult(granted = true, ConsentGrant(-1, Any()))
        machine.onCaptureFailed("no feed")
        assertEquals(CaptureAuthState.IDLE, machine.state)
        assertEquals(1, stopper.stopRequests)
        assertEquals(1, effects.serviceStops)
        assertTrue(effects.toasts.single().contains("采集启动失败"))
    }

    @Test
    fun `session stop from the ui while capturing tears the capture side down`() {
        captureStarted()
        machine.onTick(sessionActive = false)
        assertEquals(CaptureAuthState.IDLE, machine.state)
        // The session was stopped by the UI (already sent bye) — no second stop.
        assertEquals(0, stopper.stopRequests)
        assertEquals(1, effects.serviceStops)
    }

    @Test
    fun `host destroyed tears everything down`() {
        captureStarted()
        machine.onHostDestroyed()
        assertEquals(CaptureAuthState.IDLE, machine.state)
        assertEquals(1, stopper.stopRequests)
        assertEquals(1, effects.serviceStops)
    }

    // —— helpers ——

    /** Drive the machine from "nothing" to a capturing session. */
    private fun captureStarted() {
        machine.onHostResumed()
        machine.onTick(sessionActive = true)
        machine.onConsentResult(granted = true, ConsentGrant(-1, Any()))
        machine.onCaptureReady()
    }

    private class FakeEffects : CaptureFlowEffects {
        var consentLaunches = 0
        var permissionRequests = 0
        var serviceStarts = 0
        var serviceStops = 0
        val toasts = mutableListOf<String>()

        override fun launchConsentDialog() {
            consentLaunches++
        }

        override fun requestNotificationPermission() {
            permissionRequests++
        }

        override fun startCaptureService(grant: ConsentGrant) {
            serviceStarts++
        }

        override fun stopCaptureService() {
            serviceStops++
        }

        override fun showToast(message: String) {
            toasts += message
        }
    }

    private class FakeStopper : SessionStopper {
        var stopRequests = 0
        override fun requestStopSession() {
            stopRequests++
        }
    }
}
