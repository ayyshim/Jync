package dev.jync.companion.connection

import java.io.DataInputStream
import java.io.EOFException
import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Shared 12-byte big-endian multiplexed wire protocol matching `protocol/README.md`
 * and `app/Multiplexer/WireFrame.swift`.
 */
object WireProtocol {
    const val MAGIC_0: Byte = 0x4A // 'J'
    const val MAGIC_1: Byte = 0x59 // 'Y'
    const val UDP_MAGIC_0: Byte = 0x4A // 'J'
    const val UDP_MAGIC_1: Byte = 0x55 // 'U'
    const val UDP_TOKEN_LEN: Int = 8
    const val HEADER_SIZE: Int = 12
    const val MAX_PAYLOAD_BYTES: Int = 16 * 1024 * 1024
    const val ABSTRACT_SOCKET_NAME: String = "jync_mux"

    object Channel {
        const val CONTROL: Byte = 0x01
        const val SCREEN_VIDEO: Byte = 0x02
        const val CAMERA_VIDEO: Byte = 0x03
        const val NOTIFICATIONS: Byte = 0x04
        const val INPUT: Byte = 0x05
        const val MAC_DISPLAY_VIDEO: Byte = 0x06
    }

    object ControlOpcode {
        const val HELLO: Byte = 0x01
        const val PING: Byte = 0x02
        const val PONG: Byte = 0x03
        const val LAN_CONFIG: Byte = 0x04
        const val APP_CATALOG_REQ: Byte = 0x10
        const val APP_CATALOG_RES: Byte = 0x11
        const val LAUNCH_APP: Byte = 0x12
        const val SCREEN_START: Byte = 0x13
        const val SCREEN_STOP: Byte = 0x14
        const val SCREEN_KEYFRAME: Byte = 0x15
        const val FOREGROUND_APP: Byte = 0x16
        const val CAMERA_START: Byte = 0x20
        const val CAMERA_STOP: Byte = 0x21
        const val CAMERA_CONTROL: Byte = 0x22
        const val CAMERA_STATE: Byte = 0x23
        const val CLIPBOARD_SYNC: Byte = 0x30
        const val DECK_STATE: Byte = 0x40
        const val DECK_ACTION: Byte = 0x41
        const val MAC_DISPLAY_START: Byte = 0x50
        const val MAC_DISPLAY_STOP: Byte = 0x51
        const val MAC_DISPLAY_STATE: Byte = 0x52
        const val MAC_DISPLAY_KEYFRAME: Byte = 0x53
    }

    object VideoOpcode {
        const val CONFIG_H264: Byte = 0x01
        const val CONFIG_H265: Byte = 0x02
        const val FRAME_IDR: Byte = 0x03
        const val FRAME_DELTA: Byte = 0x04
    }

    object NotificationOpcode {
        const val POSTED: Byte = 0x01
        const val REMOVED: Byte = 0x02
        const val DISMISS: Byte = 0x03
        const val REPLY: Byte = 0x04
    }

    object InputOpcode {
        const val ANDROID_TOUCH: Byte = 0x01
        const val ANDROID_SCROLL: Byte = 0x02
        const val ANDROID_KEY: Byte = 0x03
        const val ANDROID_TEXT: Byte = 0x04
        const val ANDROID_NAV: Byte = 0x05

        const val MAC_MOUSE_MOVE: Byte = 0x10
        const val MAC_MOUSE_BUTTON: Byte = 0x11
        const val MAC_SCROLL: Byte = 0x12
        const val MAC_KEY_EVENT: Byte = 0x13
        const val MAC_TEXT_INPUT: Byte = 0x14
        const val MAC_GESTURE: Byte = 0x15
        const val MAC_DISPLAY_TOUCH: Byte = 0x16
    }
}

data class WireFrame(
    val channel: Byte,
    val type: Byte,
    val sequence: Int = 0,
    val payload: ByteArray = ByteArray(0)
) {
    fun encode(): ByteArray {
        val buf = ByteBuffer.allocate(WireProtocol.HEADER_SIZE + payload.size)
            .order(ByteOrder.BIG_ENDIAN)
        buf.put(WireProtocol.MAGIC_0)
        buf.put(WireProtocol.MAGIC_1)
        buf.put(channel)
        buf.put(type)
        buf.putInt(payload.size)
        buf.putInt(sequence)
        buf.put(payload)
        return buf.array()
    }

    fun encodeUdpPacket(token8: ByteArray): ByteArray {
        val raw = encode()
        val out = ByteArray(2 + WireProtocol.UDP_TOKEN_LEN + raw.size)
        out[0] = WireProtocol.UDP_MAGIC_0
        out[1] = WireProtocol.UDP_MAGIC_1
        System.arraycopy(token8, 0, out, 2, WireProtocol.UDP_TOKEN_LEN)
        System.arraycopy(raw, 0, out, 2 + WireProtocol.UDP_TOKEN_LEN, raw.size)
        return out
    }

    companion object {
        @Throws(EOFException::class, IllegalArgumentException::class)
        fun readFrom(input: DataInputStream): WireFrame {
            val header = ByteArray(WireProtocol.HEADER_SIZE)
            input.readFully(header)
            if (header[0] != WireProtocol.MAGIC_0 || header[1] != WireProtocol.MAGIC_1) {
                throw IllegalArgumentException("Invalid Jync frame magic: ${header[0]}, ${header[1]}")
            }
            val bb = ByteBuffer.wrap(header).order(ByteOrder.BIG_ENDIAN)
            bb.position(2)
            val channel = bb.get()
            val type = bb.get()
            val length = bb.int
            val sequence = bb.int
            if (length < 0 || length > WireProtocol.MAX_PAYLOAD_BYTES) {
                throw IllegalArgumentException("Invalid Jync payload length: $length")
            }
            val payload = ByteArray(length)
            if (length > 0) {
                input.readFully(payload)
            }
            return WireFrame(channel = channel, type = type, sequence = sequence, payload = payload)
        }

        fun packVideoPacket(ptsUs: Long, annexB: ByteArray): ByteArray {
            val buf = ByteBuffer.allocate(8 + annexB.size).order(ByteOrder.BIG_ENDIAN)
            buf.putLong(ptsUs)
            buf.put(annexB)
            return buf.array()
        }
    }
}

fun OutputStream.writeWireFrame(frame: WireFrame) {
    write(frame.encode())
    flush()
}
