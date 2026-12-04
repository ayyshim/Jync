package dev.jync.companion.monitor

import dev.jync.companion.connection.MuxServer
import dev.jync.companion.connection.WireProtocol
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.nio.ByteBuffer
import java.nio.ByteOrder

data class MacDisplayOption(
    val index: Int,
    val displayId: Long,
    val name: String,
    val width: Int,
    val height: Int,
    val isVirtual: Boolean = false
)

data class MacDisplayState(
    val active: Boolean = false,
    val mode: String = "extend", // "extend" | "mirror"
    val activeDisplayIndex: Int? = null,
    val width: Int = 0,
    val height: Int = 0,
    val fps: Int = 60,
    val permissionGranted: Boolean = true,
    val errorMessage: String? = null,
    val displays: List<MacDisplayOption> = emptyList()
)

/**
 * Live state store and control/touch sender for Mac -> Android Monitor mode
 * (Extend as a virtual Jync Display or Mirror Mac D1 / D2 / ...).
 */
object MacDisplayStore {
    const val TOUCH_MOVE: Byte = 0
    const val TOUCH_DOWN: Byte = 1
    const val TOUCH_UP: Byte = 2
    const val TOUCH_CLICK: Byte = 3
    const val TOUCH_DOUBLE_CLICK: Byte = 4
    const val TOUCH_RIGHT_CLICK: Byte = 5

    private val _state = MutableStateFlow(MacDisplayState())
    val state: StateFlow<MacDisplayState> = _state.asStateFlow()

    fun updateFromJson(json: JSONObject) {
        val active = json.optBoolean("active", false)
        val mode = json.optString("mode", "extend")
        val activeIdx = if (json.has("activeDisplayIndex") && !json.isNull("activeDisplayIndex")) {
            json.optInt("activeDisplayIndex").takeIf { it > 0 }
        } else {
            null
        }
        val width = json.optInt("width", 0)
        val height = json.optInt("height", 0)
        val fps = json.optInt("fps", 60)
        val permissionGranted = json.optBoolean("permissionGranted", true)
        val errorMessage = if (json.has("errorMessage") && !json.isNull("errorMessage")) {
            json.optString("errorMessage").takeIf { it.isNotBlank() }
        } else {
            null
        }

        val displays = ArrayList<MacDisplayOption>()
        val arr = json.optJSONArray("displays")
        if (arr != null) {
            for (i in 0 until arr.length()) {
                val d = arr.optJSONObject(i) ?: continue
                displays.add(
                    MacDisplayOption(
                        index = d.optInt("index", i + 1),
                        displayId = d.optLong("displayId", 0L),
                        name = d.optString("name", "Display ${i + 1}"),
                        width = d.optInt("width", 1920),
                        height = d.optInt("height", 1080),
                        isVirtual = d.optBoolean("isVirtual", false)
                    )
                )
            }
        }

        _state.value = MacDisplayState(
            active = active,
            mode = mode,
            activeDisplayIndex = activeIdx,
            width = width,
            height = height,
            fps = fps,
            permissionGranted = permissionGranted,
            errorMessage = errorMessage,
            displays = displays
        )
    }

    fun markDisconnected() {
        _state.value = MacDisplayState()
        MacDisplayDecoder.reset()
    }

    fun startExtend(width: Int, height: Int, fps: Int = 60, bitrate: Int = 8_000_000) {
        val payload = JSONObject()
            .put("mode", "extend")
            .put("width", width)
            .put("height", height)
            .put("fps", fps)
            .put("bitrate", bitrate)
        MuxServer.sendJson(
            WireProtocol.Channel.CONTROL,
            WireProtocol.ControlOpcode.MAC_DISPLAY_START,
            payload
        )
    }

    fun startMirror(displayIndex: Int, fps: Int = 60, bitrate: Int = 8_000_000) {
        val payload = JSONObject()
            .put("mode", "mirror")
            .put("displayIndex", displayIndex)
            .put("fps", fps)
            .put("bitrate", bitrate)
        MuxServer.sendJson(
            WireProtocol.Channel.CONTROL,
            WireProtocol.ControlOpcode.MAC_DISPLAY_START,
            payload
        )
    }

    fun stop() {
        MuxServer.sendJson(
            WireProtocol.Channel.CONTROL,
            WireProtocol.ControlOpcode.MAC_DISPLAY_STOP,
            JSONObject()
        )
        MacDisplayDecoder.reset()
    }

    fun requestKeyframe() {
        MuxServer.sendJson(
            WireProtocol.Channel.CONTROL,
            WireProtocol.ControlOpcode.MAC_DISPLAY_KEYFRAME,
            JSONObject()
        )
    }

    /** Sends a normalized (0..1, 0..1) direct touch event over the 2ms Direct LAN UDP fast-path. */
    fun sendTouch(action: Byte, normX: Float, normY: Float) {
        val buf = ByteBuffer.allocate(10).order(ByteOrder.BIG_ENDIAN)
        buf.put(action)
        buf.put(0)
        buf.putFloat(normX.coerceIn(0f, 1f))
        buf.putFloat(normY.coerceIn(0f, 1f))
        MuxServer.send(
            WireProtocol.Channel.INPUT,
            WireProtocol.InputOpcode.MAC_DISPLAY_TOUCH,
            buf.array()
        )
    }
}
