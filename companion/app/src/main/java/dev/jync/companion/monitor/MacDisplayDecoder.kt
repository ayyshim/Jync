package dev.jync.companion.monitor

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.util.Log
import android.view.Surface
import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors

/**
 * Low-latency hardware H.264 decoder (`MediaCodec`) rendering incoming Mac display frames
 * (`CH_MAC_DISPLAY_VIDEO = 0x06`) zero-copy straight onto an Android `SurfaceView`.
 */
object MacDisplayDecoder {
    private const val TAG = "JyncMacDisplayDec"
    private const val MIME_AVC = MediaFormat.MIMETYPE_VIDEO_AVC

    private val worker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "JyncMacDisplayDec").apply {
            priority = Thread.MAX_PRIORITY
            isDaemon = true
        }
    }

    private var surface: Surface? = null
    private var codec: MediaCodec? = null
    private var configuredWidth: Int = 0
    private var configuredHeight: Int = 0
    private var cachedConfigAnnexB: ByteArray? = null
    private var waitingForIDR: Boolean = true
    private val bufferInfo = MediaCodec.BufferInfo()

    fun attachSurface(newSurface: Surface?) {
        worker.execute {
            if (surface === newSurface) return@execute
            releaseCodecLocked()
            surface = newSurface
            waitingForIDR = true
            if (newSurface != null && newSurface.isValid) {
                val cfg = cachedConfigAnnexB
                val state = MacDisplayStore.state.value
                if (cfg != null) {
                    configureCodecLocked(
                        newSurface,
                        if (state.width > 0) state.width else 1600,
                        if (state.height > 0) state.height else 900,
                        cfg
                    )
                }
                if (state.active) {
                    MacDisplayStore.requestKeyframe()
                }
            }
        }
    }

    fun reset() {
        worker.execute {
            releaseCodecLocked()
            cachedConfigAnnexB = null
            waitingForIDR = true
        }
    }

    fun handleVideoFrame(frame: WireFrame) {
        if (frame.payload.size <= 8) return
        val bb = ByteBuffer.wrap(frame.payload, 0, 8).order(ByteOrder.BIG_ENDIAN)
        val ptsUs = bb.long
        val annexB = frame.payload.copyOfRange(8, frame.payload.size)
        val type = frame.type

        worker.execute {
            processPacketLocked(type, ptsUs, annexB)
        }
    }

    private fun processPacketLocked(type: Byte, ptsUs: Long, annexB: ByteArray) {
        if (type == WireProtocol.VideoOpcode.CONFIG_H264) {
            val configChanged = cachedConfigAnnexB == null || !cachedConfigAnnexB!!.contentEquals(annexB)
            cachedConfigAnnexB = annexB
            val targetSurface = surface
            val state = MacDisplayStore.state.value
            val w = if (state.width > 0) state.width else 1600
            val h = if (state.height > 0) state.height else 900

            if (targetSurface != null && targetSurface.isValid &&
                (codec == null || configChanged || configuredWidth != w || configuredHeight != h)
            ) {
                configureCodecLocked(targetSurface, w, h, annexB)
            }
            return
        }

        val isIDR = (type == WireProtocol.VideoOpcode.FRAME_IDR)
        val targetSurface = surface
        if (targetSurface == null || !targetSurface.isValid) return

        if (codec == null) {
            val cfg = cachedConfigAnnexB ?: return
            val state = MacDisplayStore.state.value
            configureCodecLocked(
                targetSurface,
                if (state.width > 0) state.width else 1600,
                if (state.height > 0) state.height else 900,
                cfg
            )
        }

        val activeCodec = codec ?: return
        if (waitingForIDR && !isIDR) {
            return
        }
        if (isIDR) {
            waitingForIDR = false
        }

        try {
            val inIndex = activeCodec.dequeueInputBuffer(8_000L)
            if (inIndex >= 0) {
                val inputBuf = activeCodec.getInputBuffer(inIndex)
                if (inputBuf != null) {
                    inputBuf.clear()
                    inputBuf.put(annexB)
                    val flags = if (isIDR) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
                    activeCodec.queueInputBuffer(inIndex, 0, annexB.size, ptsUs, flags)
                }
            }
            drainOutputsLocked(activeCodec)
        } catch (e: Exception) {
            Log.w(TAG, "Decode error — resetting decoder: ${e.message}")
            releaseCodecLocked()
            waitingForIDR = true
            MacDisplayStore.requestKeyframe()
        }
    }

    private fun configureCodecLocked(targetSurface: Surface, width: Int, height: Int, configAnnexB: ByteArray) {
        releaseCodecLocked()
        try {
            val decoder = MediaCodec.createDecoderByType(MIME_AVC)
            val format = MediaFormat.createVideoFormat(MIME_AVC, width, height)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            format.setInteger(MediaFormat.KEY_PRIORITY, 0)

            val nalUnits = splitAnnexBNals(configAnnexB)
            val sps = nalUnits.firstOrNull { (it.getOrNull(4)?.toInt()?.and(0x1F)) == 7 }
            val pps = nalUnits.firstOrNull { (it.getOrNull(4)?.toInt()?.and(0x1F)) == 8 }
            if (sps != null) format.setByteBuffer("csd-0", ByteBuffer.wrap(sps))
            if (pps != null) format.setByteBuffer("csd-1", ByteBuffer.wrap(pps))

            decoder.configure(format, targetSurface, null, 0)
            decoder.start()

            // Also feed inline codec config buffer for vendor decoders that prefer in-band CSD
            val cfgIdx = decoder.dequeueInputBuffer(10_000L)
            if (cfgIdx >= 0) {
                decoder.getInputBuffer(cfgIdx)?.let { buf ->
                    buf.clear()
                    buf.put(configAnnexB)
                    decoder.queueInputBuffer(cfgIdx, 0, configAnnexB.size, 0L, MediaCodec.BUFFER_FLAG_CODEC_CONFIG)
                }
            }

            codec = decoder
            configuredWidth = width
            configuredHeight = height
            waitingForIDR = true
            Log.i(TAG, "Hardware H.264 decoder configured (${width}x${height})")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to configure hardware H.264 decoder: ${e.message}")
            releaseCodecLocked()
        }
    }

    private fun drainOutputsLocked(activeCodec: MediaCodec) {
        while (true) {
            val outIdx = activeCodec.dequeueOutputBuffer(bufferInfo, 0L)
            when {
                outIdx >= 0 -> activeCodec.releaseOutputBuffer(outIdx, true)
                outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                    Log.d(TAG, "Decoder output format: ${activeCodec.outputFormat}")
                }
                else -> break
            }
        }
    }

    private fun releaseCodecLocked() {
        val c = codec ?: return
        codec = null
        try { c.stop() } catch (_: Exception) {}
        try { c.release() } catch (_: Exception) {}
    }

    private fun splitAnnexBNals(data: ByteArray): List<ByteArray> {
        val starts = ArrayList<Int>()
        var i = 0
        while (i + 3 < data.size) {
            if (data[i] == 0.toByte() && data[i + 1] == 0.toByte() &&
                data[i + 2] == 0.toByte() && data[i + 3] == 1.toByte()
            ) {
                starts.add(i)
                i += 4
            } else {
                i += 1
            }
        }
        if (starts.isEmpty()) return listOf(data)
        val out = ArrayList<ByteArray>(starts.size)
        for (idx in starts.indices) {
            val s = starts[idx]
            val e = if (idx + 1 < starts.size) starts[idx + 1] else data.size
            if (e > s) out.add(data.copyOfRange(s, e))
        }
        return out
    }
}
