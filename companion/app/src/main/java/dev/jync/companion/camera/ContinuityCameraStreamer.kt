package dev.jync.companion.camera

import android.content.Context
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.util.Range
import android.util.Size
import android.view.Surface
import androidx.camera.core.Camera
import androidx.camera.core.CameraSelector
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

data class ContinuityCameraState(
    val active: Boolean = false,
    val paused: Boolean = false,
    val lens: String = "rear",
    val torch: Boolean = false,
    val width: Int = 1920,
    val height: Int = 1080,
    val fps: Int = 30
)

/**
 * Continuity Camera streamer using CameraX bound directly to a hardware `MediaCodec` H.264
 * input `Surface`, streaming low-latency Annex-B frames over `CH_CAMERA_VIDEO` (`0x03`)
 * to the macOS CoreMediaIO `CMIOExtension`.
 */
class ContinuityCameraStreamer(
    private val context: Context,
    private val lifecycleOwner: LifecycleOwner
) {
    companion object {
        private const val TAG = "JyncContinuityCam"
    }

    private val mainExecutor = ContextCompat.getMainExecutor(context)
    private val cameraExecutor: ExecutorService = Executors.newSingleThreadExecutor()

    private var cameraProvider: ProcessCameraProvider? = null
    private var boundCamera: Camera? = null
    private var codec: MediaCodec? = null
    private var inputSurface: Surface? = null
    private var codecThread: HandlerThread? = null

    private val _state = MutableStateFlow(ContinuityCameraState())
    val state: StateFlow<ContinuityCameraState> = _state.asStateFlow()

    fun start(
        lens: String = _state.value.lens,
        width: Int = _state.value.width,
        height: Int = _state.value.height,
        fps: Int = _state.value.fps,
        bitrate: Int = 4_000_000
    ) {
        mainExecutor.execute {
            stopInternal(emitState = false)

            val encWidth = width and 1.inv()
            val encHeight = height and 1.inv()
            val normalizedLens = if (lens == "front") "front" else "rear"

            val providerFuture = ProcessCameraProvider.getInstance(context)
            providerFuture.addListener({
                try {
                    val provider = providerFuture.get()
                    cameraProvider = provider

                    val surface = startEncoder(encWidth, encHeight, fps, bitrate)
                    val selector = if (normalizedLens == "front") {
                        CameraSelector.DEFAULT_FRONT_CAMERA
                    } else {
                        CameraSelector.DEFAULT_BACK_CAMERA
                    }

                    val resolutionSelector = ResolutionSelector.Builder()
                        .setResolutionStrategy(
                            ResolutionStrategy(
                                Size(encWidth, encHeight),
                                ResolutionStrategy.FALLBACK_RULE_CLOSEST_HIGHER_THEN_LOWER
                            )
                        )
                        .build()

                    val preview = Preview.Builder()
                        .setResolutionSelector(resolutionSelector)
                        .setTargetFrameRate(Range(fps, fps))
                        .build()

                    preview.setSurfaceProvider(cameraExecutor) { request ->
                        request.provideSurface(surface, cameraExecutor) { }
                    }

                    provider.unbindAll()
                    boundCamera = provider.bindToLifecycle(lifecycleOwner, selector, preview)

                    val torchAllowed = normalizedLens == "rear" && _state.value.torch
                    if (torchAllowed) {
                        boundCamera?.cameraControl?.enableTorch(true)
                    }

                    _state.value = ContinuityCameraState(
                        active = true,
                        paused = false,
                        lens = normalizedLens,
                        torch = torchAllowed,
                        width = encWidth,
                        height = encHeight,
                        fps = fps
                    )
                    broadcastState()
                    Log.i(TAG, "Continuity camera started ($normalizedLens ${encWidth}x${encHeight}@${fps})")
                } catch (e: Exception) {
                    Log.e(TAG, "Failed to start Continuity Camera: ${e.message}", e)
                    stopInternal(emitState = true)
                }
            }, mainExecutor)
        }
    }

    fun applyControl(json: JSONObject) {
        val current = _state.value
        val newLens = if (json.has("lens") && !json.isNull("lens")) json.getString("lens") else current.lens
        val newWidth = if (json.has("width") && !json.isNull("width")) json.getInt("width") else current.width
        val newHeight = if (json.has("height") && !json.isNull("height")) json.getInt("height") else current.height
        val newFps = if (json.has("fps") && !json.isNull("fps")) json.getInt("fps") else current.fps
        val newPaused = if (json.has("paused") && !json.isNull("paused")) json.getBoolean("paused") else current.paused
        val newTorch = if (json.has("torch") && !json.isNull("torch")) json.getBoolean("torch") else current.torch

        val needsRebind = current.active && (
            newLens != current.lens ||
                newWidth != current.width ||
                newHeight != current.height ||
                newFps != current.fps
            )

        if (needsRebind) {
            _state.value = current.copy(torch = if (newLens == "front") false else newTorch)
            start(lens = newLens, width = newWidth, height = newHeight, fps = newFps)
            return
        }

        mainExecutor.execute {
            val effectiveTorch = if (newLens == "rear") newTorch else false
            boundCamera?.cameraControl?.enableTorch(effectiveTorch)
            _state.value = current.copy(
                lens = newLens,
                torch = effectiveTorch,
                paused = newPaused,
                width = newWidth,
                height = newHeight,
                fps = newFps
            )
            broadcastState()
        }
    }

    fun stop() {
        mainExecutor.execute {
            stopInternal(emitState = true)
        }
    }

    private fun stopInternal(emitState: Boolean) {
        try { boundCamera?.cameraControl?.enableTorch(false) } catch (_: Exception) {}
        boundCamera = null
        try { cameraProvider?.unbindAll() } catch (_: Exception) {}

        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        codec = null

        try { inputSurface?.release() } catch (_: Exception) {}
        inputSurface = null

        codecThread?.quitSafely()
        codecThread = null

        _state.value = _state.value.copy(active = false, paused = false, torch = false)
        if (emitState) broadcastState()
    }

    private fun startEncoder(width: Int, height: Int, fps: Int, bitrate: Int): Surface {
        val thread = HandlerThread("JyncCameraEncoder").apply { start() }
        codecThread = thread
        val handler = Handler(thread.looper)

        val format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, width, height).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, bitrate)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 1)
            setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
        }

        val encoder = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        encoder.setCallback(encoderCallback, handler)
        encoder.configure(format, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        val surface = encoder.createInputSurface()
        encoder.start()

        codec = encoder
        inputSurface = surface
        return surface
    }

    private fun broadcastState() {
        val s = _state.value
        val json = JSONObject().apply {
            put("active", s.active)
            put("paused", s.paused)
            put("lens", s.lens)
            put("torch", s.torch)
            put("width", s.width)
            put("height", s.height)
            put("fps", s.fps)
        }
        MuxServer.sendJson(WireProtocol.Channel.CONTROL, WireProtocol.ControlOpcode.CAMERA_STATE, json)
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
                            MuxServer.send(
                                WireProtocol.Channel.CAMERA_VIDEO,
                                WireProtocol.VideoOpcode.CONFIG_H264,
                                bytes
                            )
                        } else if (!_state.value.paused) {
                            val opcode = if (isKey) {
                                WireProtocol.VideoOpcode.FRAME_IDR
                            } else {
                                WireProtocol.VideoOpcode.FRAME_DELTA
                            }
                            val packet = WireFrame.packVideoPacket(info.presentationTimeUs, bytes)
                            MuxServer.send(WireProtocol.Channel.CAMERA_VIDEO, opcode, packet)
                        }
                    }
                }
            } catch (e: Exception) {
                Log.w(TAG, "Error handling camera H.264 frame: ${e.message}")
            } finally {
                try { codec.releaseOutputBuffer(index, false) } catch (_: Exception) {}
            }
        }

        override fun onError(codec: MediaCodec, e: MediaCodec.CodecException) {
            Log.e(TAG, "Camera MediaCodec error: ${e.message}", e)
            stop()
        }

        override fun onOutputFormatChanged(codec: MediaCodec, format: MediaFormat) {}
    }
}
