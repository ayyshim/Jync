package dev.jync.companion

import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.nio.ByteBuffer
import java.nio.ByteOrder

class WireProtocolTest {

    @Test
    fun wireFrameEncodeDecodeRoundTrip() {
        val payload = "{\"deviceName\":\"Pixel 9 Pro\"}".toByteArray(Charsets.UTF_8)
        val original = WireFrame(
            channel = WireProtocol.Channel.CONTROL,
            type = WireProtocol.ControlOpcode.HELLO,
            sequence = 42,
            payload = payload
        )

        val encoded = original.encode()
        assertEquals(WireProtocol.HEADER_SIZE + payload.size, encoded.size)
        assertEquals(WireProtocol.MAGIC_0, encoded[0])
        assertEquals(WireProtocol.MAGIC_1, encoded[1])

        val decoded = WireFrame.readFrom(DataInputStream(ByteArrayInputStream(encoded)))
        assertEquals(original.channel, decoded.channel)
        assertEquals(original.type, decoded.type)
        assertEquals(original.sequence, decoded.sequence)
        assertArrayEquals(original.payload, decoded.payload)
    }

    @Test
    fun videoPacketPrefixesBigEndianPts() {
        val annexB = byteArrayOf(0x00, 0x00, 0x00, 0x01, 0x65, 0x11)
        val packed = WireFrame.packVideoPacket(987_654_321L, annexB)
        assertEquals(8 + annexB.size, packed.size)

        val bb = ByteBuffer.wrap(packed).order(ByteOrder.BIG_ENDIAN)
        assertEquals(987_654_321L, bb.long)
        val tail = ByteArray(annexB.size)
        bb.get(tail)
        assertArrayEquals(annexB, tail)
    }
}
