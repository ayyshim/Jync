package dev.jync.companion.monitor

import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaCodecList
import android.media.MediaFormat
import android.os.Build
import android.os.Handler
import android.os.HandlerThread
import android.os.Process
import android.util.Log
import android.view.Surface
import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol
import java.nio.ByteBuffer
import java.nio.ByteOrder

/**
 * Ultra-low-latency asynchronous hardware H.264 decoder (`MediaCodec.Callback`) rendering
 * incoming Mac display frames (`CH_MAC_DISPLAY_VIDEO = 0x06`) zero-copy straight onto an
 * Android `SurfaceView` the microsecond hardware decode completes.
 */
object MacDisplayDecoder {
    private const val TAG = "JyncMacDisplayDec"
    private const val MIME_AVC = MediaFormat.MIMETYPE_VIDEO_AVC
    private const val MAX_PENDING_PACKETS = 4

    private data class PendingPacket(
        val data: ByteArray,
        val ptsUs: Long,
        val flags: Int
    )

    private val thread = HandlerThread("JyncMacDisplayDec", Process.THREAD_PRIORITY_URGENT_DISPLAY).apply {
        isDaemon = true
        start()
    }
    private val handler = Handler(thread.looper)

    private var surface: Surface? = null
    private var codec: MediaCodec? = null
    private var codecGen: Long = 0L
    private var configuredWidth: Int = 0
    private var configuredHeight: Int = 0
    private var configuredFps: Int = 60
    private var cachedConfigAnnexB: ByteArray? = null
    private var cachedLastIDR: PendingPacket? = null
    private var waitingForIDR: Boolean = true
    private var lastKeyframeRequestMs: Long = 0L

    private val availableInputIndices = ArrayDeque<Int>(16)
    private val pendingPackets = ArrayDeque<PendingPacket>(8)

    fun attachSurface(newSurface: Surface?) {
        handler.post {
            if (surface === newSurface) return@post
            releaseCodecLocked()
            surface = newSurface
            waitingForIDR = true
            if (newSurface != null && newSurface.isValid) {
                val state = MacDisplayStore.state.value
                val fps = if (state.fps > 0) state.fps else 60
                applySurfaceFrameRate(newSurface, fps)

                val cfg = cachedConfigAnnexB
                if (cfg != null) {
                    configureCodecLocked(
                        newSurface,
                        if (state.width > 0) state.width else 1600,
                        if (state.height > 0) state.height else 900,
                        fps,
                        cfg
                    )
                    // Immediately replay the latest IDR if one arrived before SurfaceView mounted
                    // (critical for static extended desktops where macOS only emits Frame #1 initially).
                    cachedLastIDR?.let { idr ->
                        waitingForIDR = false
                        pendingPackets.addLast(idr)
                        pumpInputsLocked()
                    }
                }
                if (state.active) {
                    MacDisplayStore.requestKeyframe()
                }
            }
        }
    }

    fun reset() {
        handler.post {
            releaseCodecLocked()
            cachedConfigAnnexB = null
            cachedLastIDR = null
            waitingForIDR = true
        }
    }

    fun handleVideoFrame(frame: WireFrame) {
        if (frame.payload.size <= 8) return
        val bb = ByteBuffer.wrap(frame.payload, 0, 8).order(ByteOrder.BIG_ENDIAN)
        val ptsUs = bb.long
        val annexB = frame.payload.copyOfRange(8, frame.payload.size)
        val type = frame.type

        handler.post {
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
            val fps = if (state.fps > 0) state.fps else 60

            if (targetSurface != null && targetSurface.isValid &&
                (codec == null || configChanged || configuredWidth != w || configuredHeight != h || configuredFps != fps)
            ) {
                applySurfaceFrameRate(targetSurface, fps)
                configureCodecLocked(targetSurface, w, h, fps, annexB)
            }
            return
        }

        val isIDR = (type == WireProtocol.VideoOpcode.FRAME_IDR)
        if (isIDR) {
            cachedLastIDR = PendingPacket(annexB, ptsUs, MediaCodec.BUFFER_FLAG_KEY_FRAME)
        }
        val targetSurface = surface
        if (targetSurface == null || !targetSurface.isValid) return

        if (codec == null) {
            val cfg = cachedConfigAnnexB ?: return
            val state = MacDisplayStore.state.value
            val fps = if (state.fps > 0) state.fps else 60
            applySurfaceFrameRate(targetSurface, fps)
            configureCodecLocked(
                targetSurface,
                if (state.width > 0) state.width else 1600,
                if (state.height > 0) state.height else 900,
                fps,
                cfg
            )
        }

        if (codec == null) return
        if (waitingForIDR && !isIDR) {
            return
        }
        if (isIDR) {
            waitingForIDR = false
            // Fresh IDR supersedes any older queued frames — drop stale backlog immediately!
            pendingPackets.removeAll { (it.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 }
        } else if (pendingPackets.size >= MAX_PENDING_PACKETS) {
            // Decoder fell behind — clear stale deltas and ask Mac for a clean IDR so lag never accumulates
            pendingPackets.removeAll { (it.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) == 0 }
            waitingForIDR = true
            val now = System.currentTimeMillis()
            if (now - lastKeyframeRequestMs > 350L) {
                lastKeyframeRequestMs = now
                MacDisplayStore.requestKeyframe()
            }
            return
        }

        val flags = if (isIDR) MediaCodec.BUFFER_FLAG_KEY_FRAME else 0
        pendingPackets.addLast(PendingPacket(annexB, ptsUs, flags))
        pumpInputsLocked()
    }

    private fun pumpInputsLocked() {
        val activeCodec = codec ?: return
        while (availableInputIndices.isNotEmpty() && pendingPackets.isNotEmpty()) {
            val idx = availableInputIndices.removeFirst()
            val pkt = pendingPackets.removeFirst()
            try {
                val inputBuf = activeCodec.getInputBuffer(idx)
                if (inputBuf != null) {
                    inputBuf.clear()
                    inputBuf.put(pkt.data)
                    activeCodec.queueInputBuffer(idx, 0, pkt.data.size, pkt.ptsUs, pkt.flags)
                }
            } catch (e: Exception) {
                Log.w(TAG, "Async queueInputBuffer error — resetting decoder: ${e.message}")
                recoverDecoderLocked()
                return
            }
        }
    }

    private fun configureCodecLocked(
        targetSurface: Surface,
        width: Int,
        height: Int,
        fps: Int,
        configAnnexB: ByteArray
    ) {
        releaseCodecLocked()
        val myGen = ++codecGen
        try {
            val decoder = createLowLatencyAvcDecoder()
            val format = MediaFormat.createVideoFormat(MIME_AVC, width, height)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            }
            format.setInteger(MediaFormat.KEY_PRIORITY, 0)
            format.setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            format.setInteger(MediaFormat.KEY_OPERATING_RATE, 240)
            // Qualcomm Snapdragon / MediaTek / generic zero-reorder low-latency decoder hints
            format.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
            format.setInteger("vendor.qti-ext-dec-picture-order.enable", 1)
            format.setInteger("vendor.low-latency.enable", 1)
            format.setInteger("low-latency", 1)

            val nalUnits = splitAnnexBNals(configAnnexB)
            val sps = nalUnits.firstOrNull { (it.getOrNull(4)?.toInt()?.and(0x1F)) == 7 }
            val pps = nalUnits.firstOrNull { (it.getOrNull(4)?.toInt()?.and(0x1F)) == 8 }
            if (sps != null) format.setByteBuffer("csd-0", ByteBuffer.wrap(sps))
            if (pps != null) format.setByteBuffer("csd-1", ByteBuffer.wrap(pps))

            decoder.setCallback(object : MediaCodec.Callback() {
                override fun onInputBufferAvailable(mc: MediaCodec, index: Int) {
                    if (myGen != codecGen || mc !== codec) return
                    availableInputIndices.addLast(index)
                    pumpInputsLocked()
                }

                override fun onOutputBufferAvailable(
                    mc: MediaCodec,
                    index: Int,
                    info: MediaCodec.BufferInfo
                ) {
                    if (myGen != codecGen || mc !== codec) return
                    try {
                        // Present immediately on SurfaceView without PTS frame-pacing delay
                        mc.releaseOutputBuffer(index, true)
                    } catch (e: Exception) {
                        Log.w(TAG, "Async releaseOutputBuffer error: ${e.message}")
                        recoverDecoderLocked()
                    }
                }

                override fun onError(mc: MediaCodec, e: MediaCodec.CodecException) {
                    if (myGen != codecGen || mc !== codec) return
                    Log.w(TAG, "Hardware decoder error (${e.diagnosticInfo}) — resetting")
                    recoverDecoderLocked()
                }

                override fun onOutputFormatChanged(mc: MediaCodec, newFormat: MediaFormat) {
                    if (myGen != codecGen || mc !== codec) return
                    Log.d(TAG, "Decoder output format: $newFormat")
                }
            }, handler)

            decoder.configure(format, targetSurface, null, 0)
            decoder.start()

            // Enqueue in-band CSD as first packet for vendor decoders that prefer inline config
            pendingPackets.addLast(
                PendingPacket(configAnnexB, 0L, MediaCodec.BUFFER_FLAG_CODEC_CONFIG)
            )

            codec = decoder
            configuredWidth = width
            configuredHeight = height
            configuredFps = fps
            waitingForIDR = true
            Log.i(TAG, "Async low-latency H.264 decoder configured (${width}x${height} @ ${fps}Hz)")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to configure hardware H.264 decoder: ${e.message}")
            releaseCodecLocked()
        }
    }

    private fun createLowLatencyAvcDecoder(): MediaCodec {
        try {
            val list = MediaCodecList(MediaCodecList.REGULAR_CODECS)
            var fallbackHwName: String? = null
            for (info in list.codecInfos) {
                if (info.isEncoder) continue
                if (!info.supportedTypes.any { it.equals(MIME_AVC, ignoreCase = true) }) continue
                val isSoftware = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    info.isSoftwareOnly
                } else {
                    info.name.startsWith("OMX.google.", ignoreCase = true) ||
                        info.name.startsWith("c2.android.", ignoreCase = true)
                }
                if (isSoftware) continue

                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val caps = runCatching { info.getCapabilitiesForType(MIME_AVC) }.getOrNull()
                    if (caps?.isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency) == true) {
                        Log.i(TAG, "Selected hardware low-latency decoder: ${info.name}")
                        return MediaCodec.createByCodecName(info.name)
                    }
                }
                if (fallbackHwName == null) {
                    fallbackHwName = info.name
                }
            }
            if (fallbackHwName != null) {
                Log.i(TAG, "Selected hardware decoder: $fallbackHwName")
                return MediaCodec.createByCodecName(fallbackHwName)
            }
        } catch (e: Exception) {
            Log.w(TAG, "Decoder discovery fallback: ${e.message}")
        }
        return MediaCodec.createDecoderByType(MIME_AVC)
    }

    private fun applySurfaceFrameRate(targetSurface: Surface, fps: Int) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            runCatching {
                targetSurface.setFrameRate(
                    fps.toFloat().coerceIn(30f, 120f),
                    Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE,
                    Surface.CHANGE_FRAME_RATE_ALWAYS
                )
            }
        } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            runCatching {
                targetSurface.setFrameRate(
                    fps.toFloat().coerceIn(30f, 120f),
                    Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE
                )
            }
        }
    }

    private fun recoverDecoderLocked() {
        releaseCodecLocked()
        waitingForIDR = true
        val now = System.currentTimeMillis()
        if (now - lastKeyframeRequestMs > 350L) {
            lastKeyframeRequestMs = now
            MacDisplayStore.requestKeyframe()
        }
    }

    private fun releaseCodecLocked() {
        codecGen++
        availableInputIndices.clear()
        pendingPackets.clear()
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
