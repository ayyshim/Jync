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

data class DeckWindow(
    val windowId: Long,
    val pid: Int,
    val title: String,
    val isFocused: Boolean,
    val isMinimized: Boolean,
    val isFullscreen: Boolean,
    val displayIndex: Int? = null,
    val isOnOtherSpace: Boolean = false
)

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
    val windows: List<DeckWindow> = emptyList(),
    val iconBitmap: ImageBitmap?
)

/**
 * Live state store for monitor-, Space-, and multi-window-aware Mac Deck apps synced over `CH_CONTROL` (`0x40`).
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

            val windows = ArrayList<DeckWindow>()
            val winArr = obj.optJSONArray("windows")
            if (winArr != null) {
                for (wIdx in 0 until winArr.length()) {
                    val wObj = winArr.optJSONObject(wIdx) ?: continue
                    val wId = wObj.optLong("windowId", 0L)
                    if (wId == 0L) continue
                    val wDisp = if (wObj.has("displayIndex") && !wObj.isNull("displayIndex")) {
                        wObj.optInt("displayIndex").takeIf { it > 0 }
                    } else {
                        null
                    }
                    windows.add(
                        DeckWindow(
                            windowId = wId,
                            pid = wObj.optInt("pid", 0),
                            title = wObj.optString("title", "Window ${wIdx + 1}"),
                            isFocused = wObj.optBoolean("isFocused", false),
                            isMinimized = wObj.optBoolean("isMinimized", false),
                            isFullscreen = wObj.optBoolean("isFullscreen", false),
                            displayIndex = wDisp,
                            isOnOtherSpace = wObj.optBoolean("isOnOtherSpace", false)
                        )
                    )
                }
            }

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
                    windows = windows,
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
                isOnOtherSpace = false,
                windows = emptyList()
            )
        }
    }

    fun sendAction(
        bundleId: String,
        action: String,
        windowId: Long? = null,
        pid: Int? = null,
        windowTitle: String? = null
    ) {
        val payload = JSONObject()
            .put("bundleId", bundleId)
            .put("action", action)
        if (windowId != null) payload.put("windowId", windowId)
        if (pid != null && pid > 0) payload.put("pid", pid)
        if (!windowTitle.isNullOrBlank()) payload.put("windowTitle", windowTitle)

        MuxServer.sendJson(
            WireProtocol.Channel.CONTROL,
            WireProtocol.ControlOpcode.DECK_ACTION,
            payload
        )
    }

    fun performSmartTap(app: DeckApp): String {
        sendAction(app.bundleId, "smartTap")
        if (app.isRunning && (app.isMinimized || !app.isFrontmost)) {
            applyOptimisticFocus(app.bundleId, app.windows.firstOrNull()?.windowId)
        }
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

    fun performWindowSmartTap(app: DeckApp, window: DeckWindow): String {
        sendAction(
            bundleId = app.bundleId,
            action = "smartTap",
            windowId = window.windowId,
            pid = window.pid,
            windowTitle = window.title
        )
        if (window.isMinimized || !window.isFocused) {
            applyOptimisticFocus(app.bundleId, window.windowId)
        }
        return when {
            window.isMinimized -> "Restored · ${window.title}"
            !window.isFocused -> "Focused · ${window.title}"
            else -> if (window.isFullscreen) "Exiting fullscreen · ${window.title}" else "Fullscreen · ${window.title}"
        }
    }

    fun performWindowAction(app: DeckApp, window: DeckWindow, action: String, label: String): String {
        sendAction(
            bundleId = app.bundleId,
            action = action,
            windowId = window.windowId,
            pid = window.pid,
            windowTitle = window.title
        )
        if (action == "focus") {
            applyOptimisticFocus(app.bundleId, window.windowId)
        }
        return "$label · ${window.title}"
    }

    fun performSwipeDownMinimize(app: DeckApp): String {
        if (!app.isRunning) return ""
        val isLinux = MuxServer.peerOs.value.isLinuxLike
        sendAction(app.bundleId, "minimize")
        if (isLinux && app.isMinimized) {
            applyOptimisticFocus(app.bundleId, app.windows.firstOrNull()?.windowId)
            return "Restored ${app.name}"
        }
        if (app.windows.size <= 1) {
            _apps.value = _apps.value.map { item ->
                if (item.bundleId == app.bundleId) {
                    item.copy(
                        isFrontmost = false,
                        isMinimized = true,
                        windows = item.windows.map { it.copy(isFocused = false, isMinimized = true) }
                    )
                } else {
                    item
                }
            }
        }
        return if (isLinux) "Hidden ${app.name}" else "Minimized ${app.name}"
    }

    fun performSwipeUpFullscreen(app: DeckApp): String {
        if (!app.isRunning) {
            sendAction(app.bundleId, "launch")
            return "Launching ${app.name}"
        }
        sendAction(app.bundleId, "toggleFullscreen")
        return if (app.isFullscreen) "Exiting fullscreen · ${app.name}" else "Fullscreen · ${app.name}"
    }

    fun performSwipeLeftDisplay(app: DeckApp): String {
        val isLinux = MuxServer.peerOs.value.isLinuxLike
        if (!app.isRunning || (!isLinux && app.displayCount <= 1)) return ""
        sendAction(app.bundleId, "moveToLeftDisplay")
        if (app.displayCount <= 1 && isLinux) {
            return "Moved ${app.name} → Prev Workspace"
        }
        val target = app.displayIndex?.let { (it - 1).coerceAtLeast(1) }
        if (target != null) {
            applyOptimisticDisplayMove(app.bundleId, target)
        }
        return if (target != null) "Moved ${app.name} → Display $target" else "Moved ${app.name} left"
    }

    fun performSwipeRightDisplay(app: DeckApp): String {
        val isLinux = MuxServer.peerOs.value.isLinuxLike
        if (!app.isRunning || (!isLinux && app.displayCount <= 1)) return ""
        sendAction(app.bundleId, "moveToRightDisplay")
        if (app.displayCount <= 1 && isLinux) {
            return "Moved ${app.name} → Next Workspace"
        }
        val target = app.displayIndex?.let { (it + 1).coerceAtMost(app.displayCount) }
        if (target != null) {
            applyOptimisticDisplayMove(app.bundleId, target)
        }
        return if (target != null) "Moved ${app.name} → Display $target" else "Moved ${app.name} right"
    }

    private fun applyOptimisticFocus(bundleId: String, windowId: Long?) {
        _apps.value = _apps.value.map { item ->
            if (item.bundleId == bundleId) {
                val updatedWins = item.windows.map { w ->
                    val target = (windowId != null && w.windowId == windowId) || (windowId == null && w == item.windows.firstOrNull())
                    if (target) w.copy(isFocused = true, isMinimized = false, isOnOtherSpace = false)
                    else w.copy(isFocused = false)
                }
                item.copy(
                    isFrontmost = true,
                    isMinimized = false,
                    isOnOtherSpace = false,
                    windows = updatedWins
                )
            } else if (item.isFrontmost || item.windows.any { it.isFocused }) {
                item.copy(
                    isFrontmost = false,
                    windows = item.windows.map { if (it.isFocused) it.copy(isFocused = false) else it }
                )
            } else {
                item
            }
        }
    }

    private fun applyOptimisticDisplayMove(bundleId: String, targetDisplay: Int) {
        _apps.value = _apps.value.map { item ->
            if (item.bundleId == bundleId) {
                item.copy(
                    isFrontmost = true,
                    isMinimized = false,
                    displayIndex = targetDisplay
                )
            } else if (item.isFrontmost) {
                item.copy(isFrontmost = false)
            } else {
                item
            }
        }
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
