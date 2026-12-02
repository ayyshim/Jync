package dev.jync.companion.trackpad

import android.content.Context
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager

/**
 * Tactile vibration engine for the wireless Mac Trackpad.
 * Produces crisp Apple Force-Touch-style ticks on press, drag movement, clicks, and gestures.
 */
class TrackpadHaptics(context: Context) {
    private val vibrator: Vibrator? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val manager = context.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
        manager?.defaultVibrator
    } else {
        @Suppress("DEPRECATION")
        context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
    }

    private var lastDragTickMs: Long = 0L

    private fun hasVibrator(): Boolean = vibrator?.hasVibrator() == true

    /** Subtle crisp tick when a finger lands on the trackpad. */
    fun touchDown() {
        if (!hasVibrator()) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            vibrator?.areAllPrimitivesSupported(VibrationEffect.Composition.PRIMITIVE_LOW_TICK) == true
        ) {
            val effect = VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_LOW_TICK, 0.50f)
                .compose()
            vibrator.vibrate(effect)
        } else {
            vibrator?.vibrate(VibrationEffect.createPredefined(VibrationEffect.EFFECT_TICK))
        }
    }

    /** Crisp click pulse for taps, left/right clicks, and trackpad buttons. */
    fun click() {
        if (!hasVibrator()) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
            vibrator?.areAllPrimitivesSupported(VibrationEffect.Composition.PRIMITIVE_CLICK) == true
        ) {
            val effect = VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_CLICK, 0.78f)
                .compose()
            vibrator.vibrate(effect)
        } else {
            vibrator?.vibrate(VibrationEffect.createPredefined(VibrationEffect.EFFECT_CLICK))
        }
    }

    /** Distinct firm thud when latching onto a drag (tap-drag / drag lock / hold-for-Deck). */
    fun dragStart() {
        if (!hasVibrator()) return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            vibrator?.areAllPrimitivesSupported(VibrationEffect.Composition.PRIMITIVE_THUD) == true
        ) {
            val effect = VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_THUD, 0.85f)
                .compose()
            vibrator.vibrate(effect)
        } else {
            vibrator?.vibrate(VibrationEffect.createPredefined(VibrationEffect.EFFECT_HEAVY_CLICK))
        }
    }

    /** Throttled micro-vibration pulse fired continuously as the user presses and drags across the pad. */
    fun dragTick(heavy: Boolean = false) {
        if (!hasVibrator()) return
        val now = System.currentTimeMillis()
        val cooldown = if (heavy) 38L else 48L
        if (now - lastDragTickMs < cooldown) return
        lastDragTickMs = now

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            vibrator?.areAllPrimitivesSupported(VibrationEffect.Composition.PRIMITIVE_LOW_TICK) == true
        ) {
            val scale = if (heavy) 0.55f else 0.34f
            val effect = VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_LOW_TICK, scale)
                .compose()
            vibrator.vibrate(effect)
        } else {
            val amp = if (heavy) 90 else 55
            val duration = if (heavy) 12L else 8L
            vibrator?.vibrate(VibrationEffect.createOneShot(duration, amp))
        }
    }

    /** Light release tick when lifting after a drag. */
    fun dragRelease() {
        if (!hasVibrator()) return
        vibrator?.vibrate(VibrationEffect.createPredefined(VibrationEffect.EFFECT_TICK))
    }

    /** Satisfying double-pulse when a macOS gesture triggers (Spaces, Mission Control, Zoom, Deck). */
    fun gestureConfirm() {
        if (!hasVibrator()) return
        vibrator?.vibrate(VibrationEffect.createPredefined(VibrationEffect.EFFECT_DOUBLE_CLICK))
    }
}
