package dev.jync.companion.camera

import android.annotation.SuppressLint
import android.content.Context
import android.hardware.camera2.CameraCaptureSession
import android.hardware.camera2.CameraCharacteristics
import android.hardware.camera2.CameraDevice
import android.hardware.camera2.CameraManager
import android.hardware.camera2.CameraMetadata
import android.hardware.camera2.CaptureRequest
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.util.Log
import android.util.Range
import android.view.Surface
import androidx.lifecycle.LifecycleOwner
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject

data class ContinuityCameraState(
    val active: Boolean = false,
    val paused: Boolean = false,
    val lens: String = "rear",
    val torch: Boolean = false,
    val width: Int = 1280,
    val height: Int = 720,
    val fps: Int = 30,
    val rotationDegrees: Int = 90
)

/**
 * Dual-surface Camera2 + hardware `MediaCodec` H.264 Continuity Camera streamer.
 *
 * Streams zero-copy hardware frames to macOS (`CH_CAMERA_VIDEO` / `0x03`) while
 * simultaneously rendering to an attachable Android viewfinder `Surface` so the
 * user sees live what is being captured on the phone.
 */
class ContinuityCameraStreamer(
    private val context: Context,
    @Suppress("UNUSED_PARAMETER") lifecycleOwner: LifecycleOwner
) {
    companion object {
        private const val TAG = "JyncContinuityCam"
    }

    private val cameraManager = context.getSystemService(Context.CAMERA_SERVICE) as CameraManager

    private var cameraThread: HandlerThread? = null
    private var cameraHandler: Handler? = null
    private var codecThread: HandlerThread? = null

    private var cameraDevice: CameraDevice? = null
    private var captureSession: CameraCaptureSession? = null
    private var codec: MediaCodec? = null
    private var encoderSurface: Surface? = null

    @Volatile
    private var previewSurface: Surface? = null

    private var activeSessionPreviewSurface: Surface? = null

    @Volatile
    private var lastCodecConfig: ByteArray? = null

    private val _state = MutableStateFlow(ContinuityCameraState())
    val state: StateFlow<ContinuityCameraState> = _state.asStateFlow()

    /**
     * Attaches the Android Camera tab's live viewfinder Surface. If already streaming,
     * seamlessly reconfigures the Camera2 capture session to include both surfaces.
     */
    fun attachPreviewSurface(surface: Surface?) {
        previewSurface = surface
        val handler = cameraHandler ?: return
        handler.post {
            if (cameraDevice != null && encoderSurface != null) {
                createCaptureSessionLocked()
            }
        }
    }

    fun start(
        lens: String = _state.value.lens,
        width: Int = _state.value.width,
        height: Int = _state.value.height,
        fps: Int = _state.value.fps,
        bitrate: Int = 4_000_000
    ) {
        ensureCameraThread()
        cameraHandler?.post {
            stopLocked(emitState = false)

            val encWidth = width and 1.inv()
            val encHeight = height and 1.inv()
            val normalizedLens = if (lens == "front") "front" else "rear"

            val cameraId = findCameraId(normalizedLens)
            if (cameraId == null) {
                Log.e(TAG, "No camera found for lens=$normalizedLens")
                stopLocked(emitState = true)
                return@post
            }

            val chars = cameraManager.getCameraCharacteristics(cameraId)
            val sensorOrientation = chars.get(CameraCharacteristics.SENSOR_ORIENTATION) ?: 90
            // Front camera sensors are typically mounted 270°; map to clockwise rotation for macOS display.
            val macRotation = ((sensorOrientation % 360) + 360) % 360

            try {
                startEncoderLocked(encWidth, encHeight, fps, bitrate)
                val torchAllowed = normalizedLens == "rear" && _state.value.torch
                _state.value = ContinuityCameraState(
                    active = true,
                    paused = false,
                    lens = normalizedLens,
                    torch = torchAllowed,
                    width = encWidth,
                    height = encHeight,
                    fps = fps,
                    rotationDegrees = macRotation
                )
                openCameraLocked(cameraId)
                broadcastState()
            } catch (e: Exception) {
                Log.e(TAG, "Failed to start Camera2 continuity stream: ${e.message}", e)
                stopLocked(emitState = true)
            }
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

        val needsReopen = current.active && (
            newLens != current.lens ||
                newWidth != current.width ||
                newHeight != current.height ||
                newFps != current.fps
            )

        if (needsReopen) {
            _state.value = current.copy(torch = if (newLens == "front") false else newTorch)
            start(lens = newLens, width = newWidth, height = newHeight, fps = newFps)
            return
        }

        ensureCameraThread()
        cameraHandler?.post {
            val effectiveTorch = if (newLens == "rear") newTorch else false
            _state.value = current.copy(
                lens = newLens,
                torch = effectiveTorch,
                paused = newPaused,
                width = newWidth,
                height = newHeight,
                fps = newFps
            )
            applyRepeatingRequestLocked()
            broadcastState()
        }
    }

    fun stop() {
        val handler = cameraHandler
        if (handler != null) {
            handler.post { stopLocked(emitState = true) }
        } else {
            stopLocked(emitState = true)
        }
    }

    @SuppressLint("MissingPermission")
    private fun openCameraLocked(cameraId: String) {
        val handler = cameraHandler ?: return
        cameraManager.openCamera(
            cameraId,
            object : CameraDevice.StateCallback() {
                override fun onOpened(camera: CameraDevice) {
                    cameraDevice = camera
                    createCaptureSessionLocked()
                }

                override fun onDisconnected(camera: CameraDevice) {
                    Log.w(TAG, "CameraDevice disconnected")
                    stopLocked(emitState = true)
                }

                override fun onError(camera: CameraDevice, error: Int) {
                    Log.e(TAG, "CameraDevice error: $error")
                    stopLocked(emitState = true)
                }
            },
            handler
        )
    }

    @Suppress("DEPRECATION")
    private fun createCaptureSessionLocked() {
        val device = cameraDevice ?: return
        val encSurface = encoderSurface ?: return
        val handler = cameraHandler ?: return

        try { captureSession?.close() } catch (_: Exception) {}
        captureSession = null

        val targets = mutableListOf(encSurface)
        val uiSurface = previewSurface
        val attachedPreview = if (uiSurface != null && uiSurface.isValid) {
            targets.add(uiSurface)
            uiSurface
        } else {
            null
        }
        activeSessionPreviewSurface = attachedPreview

        try {
            device.createCaptureSession(
                targets,
                object : CameraCaptureSession.StateCallback() {
                    override fun onConfigured(session: CameraCaptureSession) {
                        captureSession = session
                        applyRepeatingRequestLocked()
                    }

                    override fun onConfigureFailed(session: CameraCaptureSession) {
                        Log.e(TAG, "CameraCaptureSession configuration failed")
                    }
                },
                handler
            )
        } catch (e: Exception) {
            Log.e(TAG, "Failed to create CameraCaptureSession: ${e.message}", e)
        }
    }

    private fun applyRepeatingRequestLocked() {
        val device = cameraDevice ?: return
        val session = captureSession ?: return
        val encSurface = encoderSurface ?: return
        val s = _state.value

        try {
            val builder = device.createCaptureRequest(CameraDevice.TEMPLATE_RECORD).apply {
                addTarget(encSurface)
                val uiSurface = activeSessionPreviewSurface
                if (uiSurface != null && uiSurface.isValid) {
                    addTarget(uiSurface)
                }
                set(CaptureRequest.CONTROL_AF_MODE, CaptureRequest.CONTROL_AF_MODE_CONTINUOUS_VIDEO)
                set(CaptureRequest.CONTROL_AE_TARGET_FPS_RANGE, Range(s.fps, s.fps))
                set(
                    CaptureRequest.FLASH_MODE,
                    if (s.torch && s.lens == "rear") CameraMetadata.FLASH_MODE_TORCH else CameraMetadata.FLASH_MODE_OFF
                )
            }
            session.setRepeatingRequest(builder.build(), null, cameraHandler)
        } catch (e: Exception) {
            Log.w(TAG, "Failed to apply repeating request: ${e.message}")
        }
    }

    private fun startEncoderLocked(width: Int, height: Int, fps: Int, bitrate: Int) {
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
        encoderSurface = surface
        lastCodecConfig = null
    }

    private fun stopLocked(emitState: Boolean) {
        try { captureSession?.stopRepeating() } catch (_: Exception) {}
        try { captureSession?.close() } catch (_: Exception) {}
        captureSession = null

        try { cameraDevice?.close() } catch (_: Exception) {}
        cameraDevice = null

        try { codec?.stop() } catch (_: Exception) {}
        try { codec?.release() } catch (_: Exception) {}
        codec = null

        try { encoderSurface?.release() } catch (_: Exception) {}
        encoderSurface = null

        codecThread?.quitSafely()
        codecThread = null
        lastCodecConfig = null

        _state.value = _state.value.copy(active = false, paused = false, torch = false)
        if (emitState) broadcastState()
    }

    private fun ensureCameraThread() {
        if (cameraThread?.isAlive == true) return
        val t = HandlerThread("JyncCamera2Thread").apply { start() }
        cameraThread = t
        cameraHandler = Handler(t.looper)
    }

    private fun findCameraId(lens: String): String? {
        val desiredFacing = if (lens == "front") {
            CameraCharacteristics.LENS_FACING_FRONT
        } else {
            CameraCharacteristics.LENS_FACING_BACK
        }
        return cameraManager.cameraIdList.firstOrNull { id ->
            val facing = cameraManager.getCameraCharacteristics(id)
                .get(CameraCharacteristics.LENS_FACING)
            facing == desiredFacing
        } ?: cameraManager.cameraIdList.firstOrNull()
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
            put("rotationDegrees", s.rotationDegrees)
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
                            lastCodecConfig = bytes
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
