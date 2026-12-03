package dev.jync.companion.deck

import android.graphics.BitmapFactory
import android.util.Base64
import android.util.Log
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.connection.WireProtocol
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONObject
import java.util.concurrent.ConcurrentHashMap

data class DeckApp(
    val bundleId: String,
    val name: String,
    val isRunning: Boolean,
    val isMinimized: Boolean,
    val isFullscreen: Boolean,
    val isFrontmost: Boolean,
    val displayIndex: Int? = null,
    val displayCount: Int = 1,
    val isOnOtherSpace: Boolean = false,
    val iconBitmap: ImageBitmap?
)

/**
 * Live state store for monitor- & Space-aware Mac Deck apps synced over `CH_CONTROL` (`0x40`).
 */
object DeckStore {
    private const val TAG = "JyncDeckStore"

    private val _apps = MutableStateFlow<List<DeckApp>>(emptyList())
    val apps: StateFlow<List<DeckApp>> = _apps.asStateFlow()

    private val iconCache = ConcurrentHashMap<String, ImageBitmap>()

    fun updateFromJson(json: JSONObject) {
        val arr = json.optJSONArray("apps") ?: return
        val parsed = ArrayList<DeckApp>(arr.length())
        for (i in 0 until arr.length()) {
            val obj = arr.optJSONObject(i) ?: continue
            val bundleId = obj.optString("bundleId")
            if (bundleId.isBlank()) continue

            val name = obj.optString("name", bundleId)
            val isRunning = obj.optBoolean("isRunning", false)
            val isMinimized = obj.optBoolean("isMinimized", false)
            val isFullscreen = obj.optBoolean("isFullscreen", false)
            val isFrontmost = obj.optBoolean("isFrontmost", false)
            val displayIndex = if (obj.has("displayIndex") && !obj.isNull("displayIndex")) {
                obj.optInt("displayIndex").takeIf { it > 0 }
            } else {
                null
            }
            val displayCount = obj.optInt("displayCount", 1).coerceAtLeast(1)
            val isOnOtherSpace = obj.optBoolean("isOnOtherSpace", false)

            var bitmap = iconCache[bundleId]
            if (bitmap == null) {
                val b64 = obj.optString("iconPngBase64", "")
                if (b64.isNotBlank()) {
                    bitmap = decodeBase64Bitmap(b64)
                    if (bitmap != null) {
                        iconCache[bundleId] = bitmap
                    }
                }
            }

            parsed.add(
                DeckApp(
                    bundleId = bundleId,
                    name = name,
                    isRunning = isRunning,
                    isMinimized = isMinimized,
                    isFullscreen = isFullscreen,
                    isFrontmost = isFrontmost,
                    displayIndex = displayIndex,
                    displayCount = displayCount,
                    isOnOtherSpace = isOnOtherSpace,
                    iconBitmap = bitmap
                )
            )
        }
        _apps.value = parsed
    }

    fun markAllDisconnected() {
        val current = _apps.value
        if (current.isEmpty()) return
        _apps.value = current.map {
            it.copy(
                isRunning = false,
                isMinimized = false,
                isFullscreen = false,
                isFrontmost = false,
                displayIndex = null,
                isOnOtherSpace = false
            )
        }
    }

    fun sendAction(bundleId: String, action: String) {
        val payload = JSONObject()
            .put("bundleId", bundleId)
            .put("action", action)
        MuxServer.sendJson(
            WireProtocol.Channel.CONTROL,
            WireProtocol.ControlOpcode.DECK_ACTION,
            payload
        )
    }

    /**
     * Authoritative Smart Tap evaluated on macOS:
     * - Closed -> Launch
     * - Minimized -> Restore & Focus on its display/Space
     * - Open & Unfocused -> Switch to its Space/Monitor preserving Fullscreen state
     * - Already Focused -> Toggle Fullscreen
     */
    fun performSmartTap(app: DeckApp): String {
        sendAction(app.bundleId, "smartTap")
        return when {
            !app.isRunning -> "Launching ${app.name}"
            app.isMinimized -> "Restoring ${app.name}"
            !app.isFrontmost -> {
                val suffix = buildString {
                    if (app.isFullscreen) append(" · Fullscreen")
                    if (app.displayCount > 1 && app.displayIndex != null) append(" · D${app.displayIndex}")
                }
                "Switched to ${app.name}$suffix"
            }
            else -> if (app.isFullscreen) "Exiting fullscreen · ${app.name}" else "Fullscreen · ${app.name}"
        }
    }

    /** Swipe Down on icon -> instant Minimize. */
    fun performSwipeDownMinimize(app: DeckApp): String {
        if (!app.isRunning) return ""
        sendAction(app.bundleId, "minimize")
        return "Minimized ${app.name}"
    }

    /** Swipe Up on icon -> instant Fullscreen toggle (or launch if closed). */
    fun performSwipeUpFullscreen(app: DeckApp): String {
        if (!app.isRunning) {
            sendAction(app.bundleId, "launch")
            return "Launching ${app.name}"
        }
        sendAction(app.bundleId, "toggleFullscreen")
        return if (app.isFullscreen) "Exiting fullscreen · ${app.name}" else "Fullscreen · ${app.name}"
    }

    private fun decodeBase64Bitmap(base64: String): ImageBitmap? {
        return try {
            val bytes = Base64.decode(base64, Base64.DEFAULT)
            BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
        } catch (e: Exception) {
            Log.w(TAG, "Failed to decode Deck icon: ${e.message}")
            null
        }
    }
}
