package xyz.haoea.harmonicbus

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioDeviceInfo
import android.media.AudioManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.provider.Settings
import androidx.activity.result.ActivityResultLauncher
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.content.ContextCompat
import xyz.haoea.harmonicbus.capture.ActivityCaptureEffects
import xyz.haoea.harmonicbus.capture.BatteryOptimization
import xyz.haoea.harmonicbus.capture.CaptureAuthStateMachine
import xyz.haoea.harmonicbus.capture.CaptureBridge
import xyz.haoea.harmonicbus.capture.CaptureForegroundService
import xyz.haoea.harmonicbus.capture.ConsentGrant
import xyz.haoea.harmonicbus.playback.MulticastLockController
import xyz.haoea.harmonicbus.playback.ReceiverBridge
import xyz.haoea.harmonicbus.playback.ReceiverForegroundService
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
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

    /** Last poller snapshot pushed to logcat (state-change logging only). */
    private var lastLoggedState: String? = null

    /** Poller results hop here; service start/stop must run on the main thread. */
    private val mainHandler = Handler(Looper.getMainLooper())

    private var platformChannel: MethodChannel? = null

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

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // mDNS needs a MulticastLock on Android; Dart toggles it through this
        // channel (the UI is the only discovery lifecycle owner).
        platformChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            PLATFORM_CHANNEL,
        ).apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "setMulticastLock" -> {
                        val held = call.arguments as? Boolean
                        if (held == null) {
                            result.error("bad_args", "setMulticastLock expects a Boolean argument", null)
                        } else {
                            MulticastLockController.setHeld(applicationContext, held)
                            result.success(null)
                        }
                    }
                    "diagnostics" -> result.success(buildDiagnostics())
                    "logDir" -> {
                        // 日志目录：优先用**外部私有目录**
                        // （/sdcard/Android/data/<包名>/files），原因：
                        //   1. App 无需任何权限即可写；
                        //   2. adb pull / USB 文件传输能直接读，现场取证不用 root、不用 debug 包；
                        //   3. 卸载即清理，不会在用户存储里留垃圾。
                        // 外部存储未挂载时退回应用内部 files 目录（仍可用，只是 adb 读不到）。
                        val external = applicationContext.getExternalFilesDir(null)
                        val dir = external ?: applicationContext.filesDir
                        result.success(dir.absolutePath)
                    }
                    "captureStatus" -> result.success(
                        "${machine.state} frames=${CaptureForegroundService.framesRead.get()} " +
                            "bridge=${CaptureBridge.available} active=${CaptureBridge.isSenderActive()}",
                    )
                    "senderActive" -> {
                        val active = call.arguments as? Boolean
                        if (active == null) {
                            result.error("bad_args", "senderActive expects a Boolean argument", null)
                        } else {
                            // Authoritative Dart-side trigger (the poller is
                            // diagnostics-only): a fresh start must not be
                            // swallowed by a stale dialog state, and a false
                            // poll tick must not cancel it.
                            android.util.Log.i("hb-host", "senderActive channel: $active")
                            mainHandler.post { machine.onSenderActiveChanged(active) }
                            result.success(null)
                        }
                    }
                    "isIgnoringBatteryOptimizations" -> {
                        val pm = applicationContext.getSystemService(Context.POWER_SERVICE) as? PowerManager
                        val ignoring = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && pm != null) {
                            pm.isIgnoringBatteryOptimizations(packageName)
                        } else {
                            true
                        }
                        result.success(ignoring)
                    }
                    "openBatteryOptimizationSettings" -> {
                        try {
                            val intent = Intent(BatteryOptimization.SETTINGS_ACTION).apply {
                                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                            }
                            startActivity(intent)
                        } catch (_: Throwable) {
                            try {
                                val fallback = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                                    data = Uri.fromParts("package", packageName, null)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(fallback)
                            } catch (t: Throwable) {
                                android.util.Log.w("hb-host", "openBatteryOptimizationSettings failed", t)
                            }
                        }
                        result.success(null)
                    }
                    "outputAudioDevice" -> {
                        result.success(queryOutputAudioDevice())
                    }
                    else -> result.notImplemented()
                }
            }
        }
    }

    /**
     * Queries the active external/Bluetooth output audio endpoint on Android
     * so the receiver UI can show e.g. "Bluetooth · HUAWEI FreeClip" instead
     * of a blank output-device row.
     */
    private fun queryOutputAudioDevice(): Map<String, Any> {
        val am = applicationContext.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            ?: return mapOf("isBluetooth" to false, "name" to "")
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) {
            return mapOf("isBluetooth" to false, "name" to "")
        }
        val outputs = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        val btTypes = setOf(
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
            if (Build.VERSION.SDK_INT >= 31) AudioDeviceInfo.TYPE_BLE_HEADSET else -1,
            if (Build.VERSION.SDK_INT >= 31) AudioDeviceInfo.TYPE_BLE_SPEAKER else -1,
        )
        val bt = outputs.firstOrNull { it.type in btTypes }
        if (bt != null) {
            val label = bt.productName?.toString()?.trim().orEmpty()
            return mapOf("isBluetooth" to true, "name" to label)
        }
        val wired = outputs.firstOrNull {
            it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                it.type == AudioDeviceInfo.TYPE_WIRED_HEADPHONES ||
                it.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                it.type == AudioDeviceInfo.TYPE_USB_DEVICE
        }
        if (wired != null) {
            val label = wired.productName?.toString()?.trim().orEmpty()
            return mapOf("isBluetooth" to false, "name" to label)
        }
        return mapOf("isBluetooth" to false, "name" to "")
    }

    /**
     * Kotlin half of the in-app diagnostics panel: capture authorization
     * state, notification permission, multicast lock and receiver keep-alive.
     * Rust appends interfaces/session/discovery; together they explain
     * "connected but silent" and "discovery empty" field reports.
     */
    private fun buildDiagnostics(): String {
        val notifications =
            androidx.core.app.NotificationManagerCompat.from(this).areNotificationsEnabled()
        return buildString {
            appendLine("android:")
            appendLine("  captureAuth=${machine.state}")
            appendLine("  bridgeAvailable=${CaptureBridge.available}")
            appendLine("  captureService=${CaptureForegroundService.isRunning}")
            appendLine("  captureFrames=${CaptureForegroundService.framesRead.get()}")
            appendLine("  notificationsEnabled=$notifications")
            appendLine("  multicastLock=${MulticastLockController.isHeld()}")
            appendLine("  receiverService=${ReceiverForegroundService.isRunning}")
            appendLine("  receiverWifiLock=${ReceiverForegroundService.isWifiLockHeld}")
        }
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
        platformChannel?.setMethodCallHandler(null)
        platformChannel = null
        MulticastLockController.releaseAll()
        super.onDestroy()
    }

    /**
     * Polls the Rust session flags for diagnostics and the receiver keep-alive
     * decision. The capture authorization flow is driven by the Dart
     * `senderActive` channel instead: the JNI probe can legitimately return
     * false on devices where System.loadLibrary and Dart's dlopen disagree,
     * and a false poll tick would otherwise cancel a just-started consent
     * request (observed as "IDLE while connected").
     */
    private fun startPoller() {
        if (poller != null) return
        val executor = Executors.newSingleThreadScheduledExecutor { r ->
            Thread(r, "hb-capture-poll").apply { isDaemon = true }
        }
        executor.scheduleWithFixedDelay(
            {
                // One bad tick (e.g. a missing JNI symbol on an old .so) must
                // not kill the poller: scheduleWithFixedDelay suppresses every
                // later run after an uncaught throw, which would silently
                // disable the whole capture flow.
                try {
                    val senderActive = CaptureBridge.isSenderActive()
                    val receiverActive = ReceiverBridge.isReceiverActive()
                    logStateChange(senderActive, receiverActive)
                    mainHandler.post {
                        // A posted tick can outlive the activity; applicationContext
                        // keeps the sync safe and the service is process-scoped.
                        if (!isFinishing && !isDestroyed) {
                            ReceiverForegroundService.sync(applicationContext, receiverActive)
                        }
                    }
                } catch (t: Throwable) {
                    android.util.Log.w("hb-host", "poll tick failed", t)
                }
            },
            POLL_DELAY_MS,
            POLL_DELAY_MS,
            TimeUnit.MILLISECONDS,
        )
        poller = executor
    }

    /**
     * One logcat line per (sender, receiver, auth-state) transition — the
     * "connected but zero packets sent" class of field reports is otherwise
     * undiagnosable (a stuck authorization flow is invisible to the UI).
     */
    private fun logStateChange(senderActive: Boolean, receiverActive: Boolean) {
        val snapshot = "sender=$senderActive receiver=$receiverActive auth=${machine.state}"
        if (snapshot != lastLoggedState) {
            lastLoggedState = snapshot
            android.util.Log.i("hb-host", snapshot)
        }
    }

    private fun stopPoller() {
        poller?.shutdownNow()
        poller = null
    }

    private companion object {
        /** Session start → consent dialog latency budget (one poll tick). */
        const val POLL_DELAY_MS = 150L

        /** Flutter platform channel for Android-only helpers (mDNS multicast lock). */
        const val PLATFORM_CHANNEL = "xyz.haoea.harmonicbus/platform"
    }
}
