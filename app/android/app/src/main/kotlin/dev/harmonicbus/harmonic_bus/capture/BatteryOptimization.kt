package dev.harmonicbus.harmonic_bus.capture

/**
 * Battery-optimization exemption guidance (pure parts unit tested). The
 * foreground-service notification carries a "去设置" action when the app is
 * still being optimized, jumping to the system allowlist page — a long
 * capture session on WiFi is exactly what Doze/App Standby throttles.
 */
object BatteryOptimization {
    /** Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS (constant inlined to stay framework-free). */
    const val SETTINGS_ACTION = "android.settings.IGNORE_BATTERY_OPTIMIZATION_SETTINGS"

    /** Show the guidance entry point only when the app is NOT exempt yet. */
    fun needsHint(isIgnoringBatteryOptimizations: Boolean): Boolean = !isIgnoringBatteryOptimizations
}
