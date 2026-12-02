package dev.jync.companion.streaming

import android.content.Context
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.view.Surface
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol

/**
 * Unrooted Android display streamer built directly on `MediaProjection` + `VirtualDisplay`
 * + hardware `MediaCodec` (H.264 / H.265) without any `scrcpy` dependency.
 *
 * Keeps the single-use Android 14/15 `MediaProjection` alive across Mac window switches,
 * caches codec SPS/PPS/VPS config packets so newly opened Mac windows decode immediately,
 * and notifies listeners if the OS revokes projection (e.g., screen lock).
 */
class ScreenStreamer(
    private val context: Context,
    private val onProjectionStopped: () -> Unit = {}
) {
    companion object {
        private const val TAG = "JyncScreenStreamer"
    }

    private var mediaProjection: MediaProjection? = null
    private var virtualDisplay: VirtualDisplay? = null
    private var codec: MediaCodec? = null
    private var inputSurface: Surface? = null
    private var codecThread: HandlerThread? = null
    private var isHevc: Boolean = false

    @Volatile
    private var lastCodecConfig: ByteArray? = null

    @Volatile
    private var transmitFrames: Boolean = false

    @Volatile
    var isStreaming: Boolean = false
        private set

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            Log.i(TAG, "MediaProjection revoked by system/user")
            releaseAll()
            onProjectionStopped()
        }
    }

    fun start(
        projection: MediaProjection,
        width: Int,
        height: Int,
        bitrate: Int,
        fps: Int,
        useHevc: Boolean
    ) {
        // On Android 14/15, MediaProjection is single-use: if already running with the
        // same projection instance, simply resume transmission, resend SPS/PPS, and force IDR.
        if (mediaProjection === projection && codec != null && virtualDisplay != null) {
            transmitFrames = true
            isStreaming = true
            resendConfigAndKeyframe()
            Log.i(TAG, "Resumed existing screen stream and resent codec config + IDR")
            return
        }

        releaseAll()

        val encWidth = width and 1.inv()
        val encHeight = height and 1.inv()
        val mime = if (useHevc) MediaFormat.MIMETYPE_VIDEO_HEVC else MediaFormat.MIMETYPE_VIDEO_AVC
        isHevc = useHevc
        lastCodecConfig = null

        val thread = HandlerThread("JyncScreenEncoder").apply { start() }
        codecThread = thread
        val handler = Handler(thread.looper)

        try {
            val format = MediaFormat.createVideoFormat(mime, encWidth, encHeight).apply {
                setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
                setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
                setInteger(MediaFormat.KEY_FRAME_RATE, fps)
                setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
                setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                setInteger(MediaFormat.KEY_PRIORITY, 0)
            }

            val encoder = MediaCodec.createEncoderByType(mime)
            encoder.setCallback(encoderCallback, handler)
            encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            val surface = encoder.createInputSurface()
            encoder.start()

            // Android 14+ requires registering a callback before creating a VirtualDisplay.
            projection.registerCallback(projectionCallback, handler)
            val densityDpi = context.resources.displayMetrics.densityDpi
            val display = projection.createVirtualDisplay(
                "JyncVirtualDisplay",
                encWidth,
                encHeight,
                densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR,
                surface,
                null,
                handler
            )

            mediaProjection = projection
            codec = encoder
            inputSurface = surface
            virtualDisplay = display
            transmitFrames = true
            isStreaming = true
            Log.i(TAG, "Screen stream started (${encWidth}x${encHeight} @ ${fps}fps, $mime)")
        } catch (e: Exception) {
            Log.e(TAG, "Failed to start screen stream: ${e.message}", e)
            releaseAll()
            onProjectionStopped()
        }
    }

    /**
     * Pauses frame transmission without destroying the single-use MediaProjection session.
     */
    fun pauseTransmission() {
        transmitFrames = false
        isStreaming = false
    }

    fun resendConfigAndKeyframe() {
        lastCodecConfig?.let { cfg ->
            val opcode = if (isHevc) {
                WireProtocol.VideoOpcode.CONFIG_H265
            } else {
                WireProtocol.VideoOpcode.CONFIG_H264
            }
            MuxServer.send(WireProtocol.Channel.SCREEN_VIDEO, opcode, cfg)
        }
        requestKeyframe()
    }

    fun requestKeyframe() {
        val encoder = codec ?: return
        try {
            val params = Bundle().apply {
                putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0)
            }
            encoder.setParameters(params)
        } catch (e: Exception) {
            Log.w(TAG, "Keyframe request failed: ${e.message}")
        }
    }

    fun releaseAll() {
        transmitFrames = false
        isStreaming = false
        lastCodecConfig = null

        try { virtualDisplay?.release() } catch (_: Exception) {}
        virtualDisplay = null

        try { mediaProjection?.unregisterCallback(projectionCallback) } catch (_: Exception) {}
        mediaProjection = null

        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        codec = null

        try { inputSurface?.release() } catch (_: Exception) {}
        inputSurface = null

        codecThread?.quitSafely()
        codecThread = null
    }

    private val encoderCallback = object : MediaCodec.Callback() {
        override fun onInputBufferAvailable(codec: MediaCodec, index: Int) {}

        override fun onOutputBufferAvailable(
            codec: MediaCodec,
            index: Int,
            info: MediaCodec.BufferInfo
        ) {
            try {
                if (info.size > 0) {
                    val outBuf = codec.getOutputBuffer(index)
                    if (outBuf != null) {
                        outBuf.position(info.offset)
                        outBuf.limit(info.offset + info.size)
                        val bytes = ByteArray(info.size)
                        outBuf.get(bytes)

                        val isConfig = (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG) != 0
                        val isKey = (info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME) != 0

                        if (isConfig) {
                            lastCodecConfig = bytes
                            if (transmitFrames) {
                                val opcode = if (isHevc) {
                                    WireProtocol.VideoOpcode.CONFIG_H265
                                } else {
                                    WireProtocol.VideoOpcode.CONFIG_H264
                                }
                                MuxServer.send(WireProtocol.Channel.SCREEN_VIDEO, opcode, bytes)
                            }
                        } else if (transmitFrames) {
                            val opcode = if (isKey) {
                                WireProtocol.VideoOpcode.FRAME_IDR
                            } else {
                                WireProtocol.VideoOpcode.FRAME_DELTA
                            }
                            val packet = WireFrame.packVideoPacket(info.presentationTimeUs, bytes)
                            MuxServer.send(WireProtocol.Channel.SCREEN_VIDEO, opcode, packet)
                        }
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "Error handling encoded screen frame: ${e.message}")
            } finally {
                try {
                    codec.releaseOutputBuffer(index, false)
                } catch (_: Exception) {}
            }
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            Log.e(TAG, "Screen MediaCodec error: ${e.message}", e)
            releaseAll()
            onProjectionStopped()
        }

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {
            Log.d(TAG, "Screen encoder output format changed: $format")
        }
    }
}
