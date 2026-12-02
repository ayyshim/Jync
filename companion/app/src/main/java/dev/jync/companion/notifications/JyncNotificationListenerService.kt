package dev.jync.companion.notifications

import android.app.Notification
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.util.Base64
import android.util.Log
import dev.jync.companion.connection.MuxServer
import dev.jync.companion.connection.WireFrame
import dev.jync.companion.connection.WireProtocol
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.concurrent.ConcurrentHashMap

/**
 * Captures posted/removed Android notifications and supports RemoteInput inline replies
 * and two-way dismissals triggered from macOS `UNUserNotificationCenter`.
 */
class JyncNotificationListenerService : NotificationListenerService() {

    private data class ReplyActionRef(
        val pendingIntent: PendingIntent,
        val remoteInput: RemoteInput
    )

    companion object {
        private const val TAG = "JyncNotifListener"

        @Volatile
        var instance: JyncNotificationListenerService? = null
            private set

        fun isEnabled(): Boolean = instance != null
    }

    private val replyActions = ConcurrentHashMap<String, ReplyActionRef>()

    override fun onListenerConnected() {
        super.onListenerConnected()
        instance = this
        Log.i(TAG, "NotificationListenerService connected")
    }

    override fun onListenerDisconnected() {
        instance = null
        replyActions.clear()
        super.onListenerDisconnected()
    }

    override fun onNotificationPosted(sbn: StatusBarNotification?) {
        if (sbn == null) return
        if (sbn.packageName == packageName) return
        if (sbn.isOngoing) return

        val extras = sbn.notification.extras
        val title = extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val bigText = extras.getCharSequence(Notification.EXTRA_BIG_TEXT)?.toString()
        val bodyText = bigText ?: extras.getCharSequence(Notification.EXTRA_TEXT)?.toString().orEmpty()
        if (title.isBlank() && bodyText.isBlank()) return

        val appName = runCatching {
            val ai = packageManager.getApplicationInfo(sbn.packageName, 0)
            packageManager.getApplicationLabel(ai).toString()
        }.getOrDefault(sbn.packageName)

        val iconBase64 = runCatching {
            val drawable = packageManager.getApplicationIcon(sbn.packageName)
            encodeDrawableToPngBase64(drawable, 64)
        }.getOrNull()

        var replyKey: String? = null
        var replyLabel: String? = null
        val actions = sbn.notification.actions
        if (actions != null) {
            for (action in actions) {
                val remoteInput = action.remoteInputs?.firstOrNull() ?: continue
                if (action.actionIntent != null) {
                    val resultKey = remoteInput.resultKey
                    replyKey = resultKey
                    replyLabel = remoteInput.label?.toString() ?: "Reply"
                    replyActions[sbn.key] = ReplyActionRef(action.actionIntent, remoteInput)
                    break
                }
            }
        }

        val json = JSONObject().apply {
            put("key", sbn.key)
            put("packageName", sbn.packageName)
            put("appName", appName)
            put("title", title)
            put("text", bodyText)
            put("timestampMs", sbn.postTime)
            if (iconBase64 != null) put("iconPngBase64", iconBase64)
            if (replyKey != null) put("replyActionKey", replyKey)
            if (replyLabel != null) put("replyLabel", replyLabel)
        }
        MuxServer.sendJson(
            WireProtocol.Channel.NOTIFICATIONS,
            WireProtocol.NotificationOpcode.POSTED,
            json
        )
    }

    override fun onNotificationRemoved(sbn: StatusBarNotification?) {
        if (sbn == null) return
        replyActions.remove(sbn.key)
        val json = JSONObject().put("key", sbn.key)
        MuxServer.sendJson(
            WireProtocol.Channel.NOTIFICATIONS,
            WireProtocol.NotificationOpcode.REMOVED,
            json
        )
    }

    fun handleIncomingFrame(frame: WireFrame) {
        val text = frame.payload.toString(Charsets.UTF_8)
        val json = runCatching { JSONObject(text) }.getOrNull() ?: return

        when (frame.type) {
            WireProtocol.NotificationOpcode.DISMISS -> {
                val key = json.optString("key")
                if (key.isNotEmpty()) {
                    replyActions.remove(key)
                    runCatching { cancelNotification(key) }
                }
            }
            WireProtocol.NotificationOpcode.REPLY -> {
                val key = json.optString("key")
                val replyText = json.optString("text")
                if (key.isNotEmpty() && replyText.isNotEmpty()) {
                    dispatchInlineReply(key, replyText)
                }
            }
        }
    }

    private fun dispatchInlineReply(notificationKey: String, replyText: String) {
        val ref = replyActions[notificationKey] ?: return
        val results = Bundle().apply {
            putCharSequence(ref.remoteInput.resultKey, replyText)
        }
        val fillInIntent = Intent()
        RemoteInput.addResultsToIntent(arrayOf(ref.remoteInput), fillInIntent, results)

        runCatching {
            ref.pendingIntent.send(this, 0, fillInIntent)
            replyActions.remove(notificationKey)
        }.onFailure { err ->
            Log.w(TAG, "Failed to dispatch RemoteInput reply: ${err.message}")
        }
    }

    private fun encodeDrawableToPngBase64(drawable: Drawable, sizePx: Int): String {
        val bitmap = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, sizePx, sizePx)
        drawable.draw(canvas)
        val out = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.PNG, 85, out)
        bitmap.recycle()
        return Base64.encodeToString(out.toByteArray(), Base64.NO_WRAP)
    }
}
