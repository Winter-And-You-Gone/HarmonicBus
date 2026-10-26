package dev.harmonicbus.harmonic_bus.capture

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Battery-optimization hint gating (pure parts). */
class BatteryOptimizationTest {

    @Test
    fun `hint is shown only while the app is still optimized`() {
        assertTrue(BatteryOptimization.needsHint(isIgnoringBatteryOptimizations = false))
        assertFalse(BatteryOptimization.needsHint(isIgnoringBatteryOptimizations = true))
    }

    @Test
    fun `settings action constant matches the platform value`() {
        // android.provider.Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS
        assertEquals("android.settings.IGNORE_BATTERY_OPTIMIZATION_SETTINGS", BatteryOptimization.SETTINGS_ACTION)
    }
}
