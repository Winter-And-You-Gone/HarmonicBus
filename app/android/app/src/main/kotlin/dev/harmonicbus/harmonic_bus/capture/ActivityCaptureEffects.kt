package dev.harmonicbus.harmonic_bus.capture

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.os.Handler
import android.os.Looper
import android.widget.Toast

/**
 * [CaptureFlowEffects] production implementation. The state machine runs on
 * the poller thread, but ActivityResult launchers / startForegroundService /
 * Toast must run on the main thread — every effect hops via the main looper.
 */
class ActivityCaptureEffects(
    private val appContext: Context,
    private val activity: Activity,
    private val notificationPermissionLauncher: androidx.activity.result.ActivityResultLauncher<String>,
    private val consentLauncher: androidx.activity.result.ActivityResultLauncher<Intent>,
) : CaptureFlowEffects {

    private val main = Handler(Looper.getMainLooper())

    private val projectionManager: MediaProjectionManager
        get() = activity.getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager

    override fun launchConsentDialog() {
        main.post { consentLauncher.launch(projectionManager.createScreenCaptureIntent()) }
    }

    override fun requestNotificationPermission() {
        main.post { notificationPermissionLauncher.launch(Manifest.permission.POST_NOTIFICATIONS) }
    }

    override fun startCaptureService(grant: ConsentGrant) {
        main.post {
            val data = grant.data as? Intent ?: return@post
            val intent = Intent(appContext, CaptureForegroundService::class.java)
                .putExtra(CaptureForegroundService.EXTRA_RESULT_CODE, grant.resultCode)
                .putExtra(CaptureForegroundService.EXTRA_RESULT_DATA, data)
            appContext.startForegroundService(intent)
        }
    }

    override fun stopCaptureService() {
        main.post {
            appContext.stopService(Intent(appContext, CaptureForegroundService::class.java))
        }
    }

    override fun showToast(message: String) {
        main.post { Toast.makeText(appContext, message, Toast.LENGTH_LONG).show() }
    }
}
