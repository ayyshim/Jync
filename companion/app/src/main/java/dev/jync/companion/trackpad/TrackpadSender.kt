package dev.jync.companion.trackpad

import dev.jync.companion.connection.MuxServer
import dev.jync.companion.connection.WireProtocol
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Compact big-endian binary input encoder sending Android multi-touch trackpad gestures
 * and keyboard events over Channel `0x05` to macOS CoreGraphics `CGEvent`.
 */
object TrackpadSender {
    const val BUTTON_LEFT: Byte = 0
    const val BUTTON_RIGHT: Byte = 1
    const val BUTTON_MIDDLE: Byte = 2

    const val STATE_DOWN: Byte = 0
    const val STATE_UP: Byte = 1
    const val STATE_CLICK: Byte = 2
    const val STATE_DOUBLE_CLICK: Byte = 3

    const val KEY_STATE_DOWN: Byte = 0
    const val KEY_STATE_UP: Byte = 1
    const val KEY_STATE_PRESS: Byte = 2

    // Modifier bitmask matching `MacKeyModifiers` on macOS.
    const val MOD_CMD: Int = 1 shl 0
    const val MOD_SHIFT: Int = 1 shl 1
    const val MOD_OPTION: Int = 1 shl 2
    const val MOD_CTRL: Int = 1 shl 3

    // macOS Gesture opcodes matching `MacGestureKind`
    const val GESTURE_MISSION_CONTROL: Byte = 0x01
    const val GESTURE_APP_EXPOSE: Byte = 0x02
    const val GESTURE_SPACE_LEFT: Byte = 0x03
    const val GESTURE_SPACE_RIGHT: Byte = 0x04
    const val GESTURE_SHOW_DESKTOP: Byte = 0x05
    const val GESTURE_LAUNCHPAD: Byte = 0x06
    const val GESTURE_ZOOM_IN: Byte = 0x07
    const val GESTURE_ZOOM_OUT: Byte = 0x08
    const val GESTURE_NAV_BACK: Byte = 0x09
    const val GESTURE_NAV_FORWARD: Byte = 0x0A

    // Common macOS virtual keycodes (Carbon HIToolbox kVK_*)
    const val KVK_RETURN: Int = 36
    const val KVK_TAB: Int = 48
    const val KVK_SPACE: Int = 49
    const val KVK_DELETE: Int = 51
    const val KVK_ESCAPE: Int = 53
    const val KVK_C: Int = 8
    const val KVK_V: Int = 9
    const val KVK_Z: Int = 6
    const val KVK_W: Int = 13

    fun sendMouseMove(dx: Int, dy: Int) {
        val clampedDx = dx.coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
        val clampedDy = dy.coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
        if (clampedDx == 0.toShort() && clampedDy == 0.toShort()) return

        val payload = ByteBuffer.allocate(4).order(ByteOrder.BIG_ENDIAN)
            .putShort(clampedDx)
            .putShort(clampedDy)
            .array()
        MuxServer.send(WireProtocol.Channel.INPUT, WireProtocol.InputOpcode.MAC_MOUSE_MOVE, payload)
    }

    fun sendMouseButton(button: Byte, state: Byte) {
        val payload = byteArrayOf(button, state)
        MuxServer.send(WireProtocol.Channel.INPUT, WireProtocol.InputOpcode.MAC_MOUSE_BUTTON, payload)
    }

    fun sendScroll(dx: Int, dy: Int) {
        val clampedDx = dx.coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
        val clampedDy = dy.coerceIn(Short.MIN_VALUE.toInt(), Short.MAX_VALUE.toInt()).toShort()
        if (clampedDx == 0.toShort() && clampedDy == 0.toShort()) return

        val payload = ByteBuffer.allocate(4).order(ByteOrder.BIG_ENDIAN)
            .putShort(clampedDx)
            .putShort(clampedDy)
            .array()
        MuxServer.send(WireProtocol.Channel.INPUT, WireProtocol.InputOpcode.MAC_SCROLL, payload)
    }

    fun sendGesture(gestureCode: Byte) {
        MuxServer.send(WireProtocol.Channel.INPUT, WireProtocol.InputOpcode.MAC_GESTURE, byteArrayOf(gestureCode))
    }

    fun sendKeyPress(macKeyCode: Int, modifiers: Int = 0) {
        val payload = ByteBuffer.allocate(5).order(ByteOrder.BIG_ENDIAN)
            .put(KEY_STATE_PRESS)
            .putShort(macKeyCode.toShort())
            .putShort(modifiers.toShort())
            .array()
        MuxServer.send(WireProtocol.Channel.INPUT, WireProtocol.InputOpcode.MAC_KEY_EVENT, payload)
    }

    fun sendText(text: String) {
        if (text.isEmpty()) return
        MuxServer.send(
            WireProtocol.Channel.INPUT,
            WireProtocol.InputOpcode.MAC_TEXT_INPUT,
            text.toByteArray(Charsets.UTF_8)
        )
    }
}
