package dev.jync.companion.trackpad

import android.content.Context
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Off-UI-thread tactile vibration engine for the wireless Mac Trackpad and Deck.
 * Dispatches all VibratorManager Binder IPC on a dedicated background worker so
 * 120Hz touch delivery is NEVER stalled by haptic calls.
 */
class TrackpadHaptics(context: Context) {
    private val appContext: Context = context.applicationContext

    init {
        ensureLoaded(appContext)
    }

    private val vibrator: Vibrator? = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
        val manager = appContext.getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as? VibratorManager
        manager?.defaultVibrator
    } else {
        @Suppress("DEPRECATION")
        appContext.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
    }

    private val hasMotor: Boolean = vibrator?.hasVibrator() == true
    private val supportsLowTick: Boolean = hasMotor &&
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
        vibrator?.areAllPrimitivesSupported(VibrationEffect.Composition.PRIMITIVE_LOW_TICK) == true
    private val supportsClick: Boolean = hasMotor &&
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
        vibrator?.areAllPrimitivesSupported(VibrationEffect.Composition.PRIMITIVE_CLICK) == true
    private val supportsThud: Boolean = hasMotor &&
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
        vibrator?.areAllPrimitivesSupported(VibrationEffect.Composition.PRIMITIVE_THUD) == true

    // Pre-built immutable effects — zero per-frame allocations!
    private val touchDownEffect: VibrationEffect? = if (!hasMotor) null else {
        if (supportsLowTick && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_LOW_TICK, 0.45f)
                .compose()
        } else {
            VibrationEffect.createPredefined(VibrationEffect.EFFECT_TICK)
        }
    }

    private val clickEffect: VibrationEffect? = if (!hasMotor) null else {
        if (supportsClick && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_CLICK, 0.78f)
                .compose()
        } else {
            VibrationEffect.createPredefined(VibrationEffect.EFFECT_CLICK)
        }
    }

    private val dragStartEffect: VibrationEffect? = if (!hasMotor) null else {
        if (supportsThud && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_THUD, 0.82f)
                .compose()
        } else {
            VibrationEffect.createPredefined(VibrationEffect.EFFECT_HEAVY_CLICK)
        }
    }

    private val lightDragTickEffect: VibrationEffect? = if (!hasMotor) null else {
        if (supportsLowTick && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_LOW_TICK, 0.30f)
                .compose()
        } else {
            VibrationEffect.createOneShot(7L, 50)
        }
    }

    private val heavyDragTickEffect: VibrationEffect? = if (!hasMotor) null else {
        if (supportsLowTick && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            VibrationEffect.startComposition()
                .addPrimitive(VibrationEffect.Composition.PRIMITIVE_LOW_TICK, 0.52f)
                .compose()
        } else {
            VibrationEffect.createOneShot(10L, 85)
        }
    }

    private val releaseEffect: VibrationEffect? =
        if (!hasMotor) null else VibrationEffect.createPredefined(VibrationEffect.EFFECT_TICK)

    private val confirmEffect: VibrationEffect? =
        if (!hasMotor) null else VibrationEffect.createPredefined(VibrationEffect.EFFECT_DOUBLE_CLICK)

    private val lastDragTickMs = AtomicLong(0L)

    companion object {
        private const val PREFS_NAME = "jync_trackpad_prefs"
        private const val KEY_HAPTICS_ENABLED = "haptics_enabled"

        private val worker = Executors.newSingleThreadExecutor { r ->
            Thread(r, "JyncHaptics").apply { isDaemon = true }
        }

        private val loaded = AtomicBoolean(false)
        private val enabledFlag = AtomicBoolean(true)
        private val _isEnabled = MutableStateFlow(true)
        val isEnabled: StateFlow<Boolean> = _isEnabled.asStateFlow()

        private fun ensureLoaded(context: Context) {
            if (loaded.compareAndSet(false, true)) {
                val saved = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                    .getBoolean(KEY_HAPTICS_ENABLED, true)
                enabledFlag.set(saved)
                _isEnabled.value = saved
            }
        }

        fun setEnabled(context: Context, enabled: Boolean) {
            loaded.set(true)
            enabledFlag.set(enabled)
            _isEnabled.value = enabled
            context.applicationContext
                .getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .edit()
                .putBoolean(KEY_HAPTICS_ENABLED, enabled)
                .apply()
        }

        fun toggle(context: Context): Boolean {
            val next = !enabledFlag.get()
            setEnabled(context, next)
            return next
        }
    }

    private fun fire(effect: VibrationEffect?) {
        if (!enabledFlag.get()) return
        val v = vibrator ?: return
        val eff = effect ?: return
        worker.execute {
            try {
                v.vibrate(eff)
            } catch (_: Exception) {}
        }
    }

    fun touchDown() = fire(touchDownEffect)
    fun click() = fire(clickEffect)
    fun dragStart() = fire(dragStartEffect)
    fun dragRelease() = fire(releaseEffect)
    fun gestureConfirm() = fire(confirmEffect)

    fun dragTick(heavy: Boolean = false) {
        if (!hasMotor || !enabledFlag.get()) return
        val now = System.currentTimeMillis()
        val cooldown = if (heavy) 50L else 65L
        val prev = lastDragTickMs.get()
        if (now - prev < cooldown) return
        if (lastDragTickMs.compareAndSet(prev, now)) {
            fire(if (heavy) heavyDragTickEffect else lightDragTickEffect)
        }
    }
}
