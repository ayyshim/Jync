package dev.jync.companion.input

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.graphics.Path
import android.os.Bundle
import android.util.Log
import android.view.KeyEvent
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol
import java.nio.ByteBuffer
import java.nio.ByteOrder
import kotlin.math.abs

/**
 * Unrooted input bridge receiving pointer, scroll, key, navigation, and text events
 * from Jync macOS app windows and injecting them via `AccessibilityService`.
 */
class JyncAccessibilityService : AccessibilityService() {

    companion object {
        private const val TAG = "JyncA11yInput"

        @Volatile
        var instance: JyncAccessibilityService? = null
            private set

        fun isEnabled(): Boolean = instance != null
    }

    private var touchDownX: Float = 0f
    private var touchDownY: Float = 0f
    private var touchDownTimeMs: Long = 0L

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
        Log.i(TAG, "Accessibility input service connected")
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        instance = null
        return super.onUnbind(intent)
    }

    override fun onDestroy() {
        instance = null
        super.onDestroy()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // No passive scraping needed; service acts strictly on user-initiated Mac events.
    }

    override fun onInterrupt() {}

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
        val px = normX * metrics.widthPixels
        val py = normY * metrics.heightPixels

        when (action) {
            0 -> { // DOWN
                touchDownX = px
                touchDownY = py
                touchDownTimeMs = System.currentTimeMillis()
            }
            2 -> { // UP -> dispatch tap or drag swipe gesture
                val duration = (System.currentTimeMillis() - touchDownTimeMs).coerceIn(30L, 600L)
                val moved = abs(px - touchDownX) > 12f || abs(py - touchDownY) > 12f
                val path = Path().apply {
                    moveTo(touchDownX, touchDownY)
                    if (moved) lineTo(px, py)
                }
                val stroke = GestureDescription.StrokeDescription(path, 0L, if (moved) duration else 40L)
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
        val startX = (normX * metrics.widthPixels).coerceIn(10f, metrics.widthPixels - 10f)
        val startY = (normY * metrics.heightPixels).coerceIn(10f, metrics.heightPixels - 10f)
        val endX = (startX + dx * 4f).coerceIn(10f, metrics.widthPixels - 10f)
        val endY = (startY + dy * 4f).coerceIn(10f, metrics.heightPixels - 10f)

        val path = Path().apply {
            moveTo(startX, startY)
            lineTo(endX, endY)
        }
        val stroke = GestureDescription.StrokeDescription(path, 0L, 120L)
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
