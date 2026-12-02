package dev.jync.companion.streaming

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.Drawable
import android.util.Base64
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayOutputStream

/**
 * Queries installed Android launcher applications (package name, label, PNG icon)
 * and launches requested packages on demand when triggered from macOS.
 */
class AppCatalogProvider(private val context: Context) {

    fun buildCatalogJson(): JSONObject {
        val pm = context.packageManager
        val mainIntent = Intent(Intent.ACTION_MAIN, null).apply {
            addCategory(Intent.CATEGORY_LAUNCHER)
        }

        val resolved = pm.queryIntentActivities(mainIntent, 0)
        val seen = HashSet<String>()
        val appsArray = JSONArray()

        for (info in resolved) {
            val pkg = info.activityInfo?.packageName ?: continue
            if (pkg == context.packageName || !seen.add(pkg)) continue

            val label = info.loadLabel(pm)?.toString() ?: pkg
            val iconBase64 = runCatching {
                encodeDrawableToPngBase64(info.loadIcon(pm), sizePx = 72)
            }.getOrNull()

            val entry = JSONObject().apply {
                put("packageName", pkg)
                put("label", label)
                if (iconBase64 != null) put("iconPngBase64", iconBase64)
            }
            appsArray.put(entry)
        }

        return JSONObject().put("apps", appsArray)
    }

    fun launchApp(packageName: String, activityName: String? = null): Boolean {
        val pm = context.packageManager
        val intent = if (!activityName.isNullOrBlank()) {
            Intent().setClassName(packageName, activityName)
        } else {
            pm.getLaunchIntentForPackage(packageName)
        } ?: return false

        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_RESET_TASK_IF_NEEDED)
        return runCatching {
            context.startActivity(intent)
            true
        }.getOrDefault(false)
    }

    private fun encodeDrawableToPngBase64(drawable: Drawable, sizePx: Int): String {
        val bitmap = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, sizePx, sizePx)
        drawable.draw(canvas)

        val stream = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.PNG, 90, stream)
        bitmap.recycle()
        return Base64.encodeToString(stream.toByteArray(), Base64.NO_WRAP)
    }
}
