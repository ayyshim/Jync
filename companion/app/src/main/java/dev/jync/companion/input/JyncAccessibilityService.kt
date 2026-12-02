package dev.jync.companion.input

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Path
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.KeyEvent
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.inputmethod.InputMethodManager
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs
import kotlin.math.hypot

/**
 * Unrooted input & window-state bridge:
 * 1. Injects pointer taps, curved swipes/drags, long-presses, scroll gestures, keys,
 *    navigation actions, and text from Jync macOS app frames.
 * 2. Detects foreground Android app / Home launcher switches via `TYPE_WINDOW_STATE_CHANGED`
 *    and syncs them to macOS (`FOREGROUND_APP` / `0x16`) so Mac app frames minimize,
 *    re-open, and freeze to greyscale in lockstep.
 */
class JyncAccessibilityService : AccessibilityService() {

    companion object {
        private const val TAG = "JyncA11yInput"

        @Volatile
        var instance: JyncAccessibilityService? = null
            private set

        fun isEnabled(): Boolean = instance != null
    }

    private val mainHandler = Handler(Looper.getMainLooper())

    private var touchDownX: Float = 0f
    private var touchDownY: Float = 0f
    private var touchDownTimeMs: Long = 0L
    private val activeTouchPoints = ArrayList<Pair<Float, Float>>(64)

    // Scroll burst coalescer so rapid macOS trackpad ticks become one smooth Android drag gesture.
    private var scrollStartX: Float = 0f
    private var scrollStartY: Float = 0f
    private var scrollAccumDx: Float = 0f
    private var scrollAccumDy: Float = 0f
    private var scrollPending = false
    private val flushScrollRunnable = Runnable { flushCoalescedScroll() }

    private var homeLauncherPackages: Set<String> = emptySet()
    private var imePackages: Set<String> = emptySet()

    @Volatile
    private var lastForegroundPackage: String? = null

    @Volatile
    private var lastIsHome: Boolean = false

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        refreshSystemPackageSets()
        Log.i(TAG, "Accessibility input & foreground sync service connected (launchers=$homeLauncherPackages)")
    }

    override fun onUnbind(intent: Intent?): Boolean {
        instance = null
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        mainHandler.removeCallbacksAndMessages(null)
        instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        if (event == null || event.eventType != AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) return
        val pkg = event.packageName?.toString() ?: return
        if (pkg.isBlank()) return

        // Ignore transient overlays (status bar, volume HUD, keyboard, system dialogs)
        if (pkg == "com.android.systemui" || pkg == "android" || imePackages.contains(pkg)) {
            return
        }

        val isHome = homeLauncherPackages.contains(pkg) || isLauncherPackage(pkg)
        if (pkg == lastForegroundPackage && isHome == lastIsHome) {
            return
        }

        lastForegroundPackage = pkg
        lastIsHome = isHome
        emitForegroundApp(pkg, isHome)
    }

    override fun onInterrupt() {}

    fun broadcastCurrentForegroundApp() {
        val pkg = lastForegroundPackage ?: return
        emitForegroundApp(pkg, lastIsHome)
    }

    private fun emitForegroundApp(packageName: String, isHome: Boolean) {
        val payload = JSONObject()
            .put("packageName", packageName)
            .put("isHome", isHome)
        MuxServer.sendJson(
            WireProtocol.Channel.CONTROL,
            WireProtocol.ControlOpcode.FOREGROUND_APP,
            payload
        )
    }

    private fun refreshSystemPackageSets() {
        try {
            val homeIntent = Intent(Intent.ACTION_MAIN).addCategory(Intent.CATEGORY_HOME)
            val resolved = packageManager.queryIntentActivities(homeIntent, PackageManager.MATCH_DEFAULT_ONLY)
            homeLauncherPackages = resolved.mapNotNull { it.activityInfo?.packageName }.toSet()
        } catch (e: Exception) {
            Log.w(TAG, "Could not resolve home launcher packages: ${e.message}")
        }

        try {
            val imm = getSystemService(Context.INPUT_METHOD_SERVICE) as? InputMethodManager
            imePackages = imm?.enabledInputMethodList?.map { it.packageName }?.toSet() ?: emptySet()
        } catch (e: Exception) {
            Log.w(TAG, "Could not resolve IME packages: ${e.message}")
        }
    }

    private fun isLauncherPackage(pkg: String): Boolean {
        val lower = pkg.lowercase()
        return lower.contains("launcher") && !lower.contains("jync")
    }

    fun handleInputFrame(frame: WireFrame) {
        when (frame.type) {
            WireProtocol.InputOpcode.ANDROID_TOUCH -> handleTouch(frame.payload)
            WireProtocol.InputOpcode.ANDROID_SCROLL -> handleScroll(frame.payload)
            WireProtocol.InputOpcode.ANDROID_KEY -> handleKey(frame.payload)
            WireProtocol.InputOpcode.ANDROID_TEXT -> handleText(frame.payload)
            WireProtocol.InputOpcode.ANDROID_NAV -> handleNav(frame.payload)
        }
    }

    private fun handleTouch(payload: ByteArray) {
        if (payload.size != 5) return
        val bb = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
        val action = bb.get().toInt() and 0xFF
        val normX = (bb.short.toInt() and 0xFFFF) / 65535f
        val normY = (bb.short.toInt() and 0xFFFF) / 65535f

        val metrics = resources.displayMetrics
        val px = (normX * metrics.widthPixels).coerceIn(1f, (metrics.widthPixels - 1).toFloat())
        val py = (normY * metrics.heightPixels).coerceIn(1f, (metrics.heightPixels - 1).toFloat())

        when (action) {
            0 -> { // DOWN
                touchDownX = px
                touchDownY = py
                touchDownTimeMs = System.currentTimeMillis()
                synchronized(activeTouchPoints) {
                    activeTouchPoints.clear()
                    activeTouchPoints.add(px to py)
                }
            }
            1 -> { // MOVE — record curved drag path points
                synchronized(activeTouchPoints) {
                    val last = activeTouchPoints.lastOrNull()
                    if (last == null || hypot(px - last.first, py - last.second) >= 6f) {
                        if (activeTouchPoints.size < 120) {
                            activeTouchPoints.add(px to py)
                        }
                    }
                }
            }
            2 -> { // UP -> dispatch tap, long-press, or multi-point drag swipe
                val elapsed = System.currentTimeMillis() - touchDownTimeMs
                val points = synchronized(activeTouchPoints) {
                    val copy = ArrayList(activeTouchPoints)
                    copy.add(px to py)
                    activeTouchPoints.clear()
                    copy
                }

                val totalTravel = hypot(px - touchDownX, py - touchDownY)
                val maxExcursion = points.maxOfOrNull { hypot(it.first - touchDownX, it.second - touchDownY) } ?: 0f
                val moved = totalTravel > 12f || maxExcursion > 14f

                val path = Path()
                if (moved && points.size >= 2) {
                    path.moveTo(points[0].first, points[0].second)
                    for (i in 1 until points.size) {
                        path.lineTo(points[i].first, points[i].second)
                    }
                } else {
                    path.moveTo(touchDownX, touchDownY)
                }

                val duration = when {
                    moved -> elapsed.coerceIn(50L, 550L)
                    elapsed >= 420L -> elapsed.coerceIn(520L, 1200L) // real Android long-press
                    else -> 40L // crisp tap
                }

                val stroke = GestureDescription.StrokeDescription(path, 0L, duration)
                dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), null, null)
            }
        }
    }

    private fun handleScroll(payload: ByteArray) {
        if (payload.size != 8) return
        val bb = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
        val normX = (bb.short.toInt() and 0xFFFF) / 65535f
        val normY = (bb.short.toInt() and 0xFFFF) / 65535f
        val dx = bb.short.toFloat()
        val dy = bb.short.toFloat()

        val metrics = resources.displayMetrics
        val sx = (normX * metrics.widthPixels).coerceIn(24f, metrics.widthPixels - 24f)
        val sy = (normY * metrics.heightPixels).coerceIn(24f, metrics.heightPixels - 24f)

        mainHandler.post {
            if (!scrollPending) {
                scrollStartX = sx
                scrollStartY = sy
                scrollAccumDx = 0f
                scrollAccumDy = 0f
                scrollPending = true
                mainHandler.postDelayed(flushScrollRunnable, 48L)
            }
            scrollAccumDx += dx * 3.8f
            scrollAccumDy += dy * 3.8f
        }
    }

    private fun flushCoalescedScroll() {
        scrollPending = false
        val metrics = resources.displayMetrics
        if (abs(scrollAccumDx) < 4f && abs(scrollAccumDy) < 4f) return

        val clampedDx = scrollAccumDx.coerceIn(-metrics.widthPixels * 0.65f, metrics.widthPixels * 0.65f)
        val clampedDy = scrollAccumDy.coerceIn(-metrics.heightPixels * 0.55f, metrics.heightPixels * 0.55f)
        val endX = (scrollStartX + clampedDx).coerceIn(16f, metrics.widthPixels - 16f)
        val endY = (scrollStartY + clampedDy).coerceIn(16f, metrics.heightPixels - 16f)

        val path = Path().apply {
            moveTo(scrollStartX, scrollStartY)
            lineTo(endX, endY)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, 110L)
        dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), null, null)
    }

    private fun handleKey(payload: ByteArray) {
        if (payload.size != 3) return
        val bb = ByteBuffer.wrap(payload).order(ByteOrder.BIG_ENDIAN)
        val action = bb.get().toInt() and 0xFF
        val keyCode = bb.short.toInt() and 0xFFFF
        if (action != 0) return // act on key down

        when (keyCode) {
            KeyEvent.KEYCODE_BACK -> performGlobalAction(GLOBAL_ACTION_BACK)
            KeyEvent.KEYCODE_HOME -> performGlobalAction(GLOBAL_ACTION_HOME)
            KeyEvent.KEYCODE_DEL -> deleteLastCharacterInFocusedNode()
            KeyEvent.KEYCODE_ENTER -> submitFocusedNode()
        }
    }

    private fun handleText(payload: ByteArray) {
        val text = payload.toString(Charsets.UTF_8)
        if (text.isEmpty()) return
        val node = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return
        try {
            val existing = node.text?.toString() ?: ""
            val args = Bundle().apply {
                putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, existing + text)
            }
            node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        } finally {
            node.recycle()
        }
    }

    private fun handleNav(payload: ByteArray) {
        if (payload.isEmpty()) return
        when (payload[0].toInt() and 0xFF) {
            1 -> performGlobalAction(GLOBAL_ACTION_BACK)
            2 -> performGlobalAction(GLOBAL_ACTION_HOME)
            3 -> performGlobalAction(GLOBAL_ACTION_RECENTS)
        }
    }

    private fun deleteLastCharacterInFocusedNode() {
        val node = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return
        try {
            val existing = node.text?.toString() ?: return
            if (existing.isEmpty()) return
            val args = Bundle().apply {
                putCharSequence(
                    AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE,
                    existing.dropLast(1)
                )
            }
            node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
        } finally {
            node.recycle()
        }
    }

    private fun submitFocusedNode() {
        val node = findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: return
        try {
            node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
        } finally {
            node.recycle()
        }
    }
}
