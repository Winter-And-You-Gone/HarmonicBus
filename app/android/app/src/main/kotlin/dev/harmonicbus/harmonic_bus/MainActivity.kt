package dev.harmonicbus.harmonic_bus

import android.Manifest
import android.app.Activity
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import dev.harmonicbus.harmonic_bus.capture.ActivityCaptureEffects
import dev.harmonicbus.harmonic_bus.capture.CaptureAuthStateMachine
import dev.harmonicbus.harmonic_bus.capture.CaptureBridge
import dev.harmonicbus.harmonic_bus.capture.CaptureForegroundService
import dev.harmonicbus.harmonic_bus.capture.ConsentGrant
import io.flutter.embedding.android.FlutterFragmentActivity
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/**
 * Flutter host + capture-flow wiring (采集通路第 4 期). The Dart UI never
 * touches capture: the Kotlin side polls the Rust session (isSenderActive)
 * and drives the MediaProjection authorization state machine — consent
 * dialog → foreground service → AudioRecord → JNI feed (docs/ffi.md
 * 「Android JNI」; audio never crosses Dart).
 *
 * Host is FlutterFragmentActivity (not FlutterActivity): the modern Activity
 * Result API (registerForActivityResult, 任务 1) needs androidx
 * ComponentActivity, which only the FragmentActivity flavor provides.
 */
class MainActivity : FlutterFragmentActivity() {

    private lateinit var machine: CaptureAuthStateMachine

    private val notificationPermissionLauncher =
        registerForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            machine.onNotificationPermissionResult(granted)
        }

    private val consentLauncher =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { result ->
            machine.onConsentResult(
                result.resultCode == Activity.RESULT_OK,
                ConsentGrant(result.resultCode, result.data),
            )
        }

    private var poller: java.util.concurrent.ScheduledExecutorService? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        machine = CaptureAuthStateMachine(
            effects = ActivityCaptureEffects(
                appContext = applicationContext,
                activity = this,
                notificationPermissionLauncher = notificationPermissionLauncher,
                consentLauncher = consentLauncher,
            ),
            stopper = CaptureBridge,
            permissionGate = {
                // Android 13+: FGS notification needs the runtime permission
                // to be visible; denial must not block capture.
                Build.VERSION.SDK_INT >= 33 &&
                    ContextCompat.checkSelfPermission(
                        this,
                        Manifest.permission.POST_NOTIFICATIONS,
                    ) != PackageManager.PERMISSION_GRANTED
            },
        )
        CaptureForegroundService.setListener(machine)
    }

    override fun onStart() {
        super.onStart()
        startPoller()
    }

    override fun onResume() {
        super.onResume()
        machine.onHostResumed()
    }

    override fun onPause() {
        machine.onHostPaused()
        super.onPause()
    }

    override fun onStop() {
        stopPoller()
        super.onStop()
    }

    override fun onDestroy() {
        machine.onHostDestroyed()
        CaptureForegroundService.setListener(null)
        super.onDestroy()
    }

    /**
     * Polls the Rust session flag; the poller thread only feeds the
     * synchronized state machine, whose effects hop to the main thread.
     */
    private fun startPoller() {
        if (poller != null) return
        val executor = Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "hb-capture-poll").apply { isDaemon = true }
        }
        executor.scheduleWithFixedDelay(
            { machine.onTick(CaptureBridge.isSenderActive()) },
            POLL_DELAY_MS,
            POLL_DELAY_MS,
            TimeUnit.MILLISECONDS,
        )
        poller = executor
    }

    private fun stopPoller() {
        poller?.shutdownNow()
        poller = null
    }

    private companion object {
        /** Session start → consent dialog latency budget (one poll tick). */
        const val POLL_DELAY_MS = 150L
    }
}
