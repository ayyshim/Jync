package dev.jync.companion.connection

import android.content.Context
import android.content.SharedPreferences
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import org.json.JSONArray
import org.json.JSONObject

/**
 * Connected desktop OS detected from `HELLO` (`0x01`) so Android Companion adapts
 * Pad keyboard shortcuts, gesture labels, and Deck 4-way swipe actions automatically.
 */
enum class HostOS(val wireId: String, val displayLabel: String) {
    MACOS("macos", "macOS"),
    OMARCHY("omarchy", "Omarchy"),
    LINUX("linux", "Linux"),
    UNKNOWN("unknown", "Desktop");

    val isLinuxLike: Boolean
        get() = this == OMARCHY || this == LINUX

    companion object {
        fun fromWireId(id: String?): HostOS = when (id?.trim()?.lowercase()) {
            "macos", "darwin", "osx" -> MACOS
            "omarchy" -> OMARCHY
            "linux" -> LINUX
            else -> UNKNOWN
        }

        fun detect(osField: String?, osVersion: String?, deviceName: String?): HostOS {
            val direct = fromWireId(osField)
            if (direct != UNKNOWN) return direct

            val combined = listOfNotNull(osVersion, deviceName).joinToString(" ").lowercase()
            return when {
                "omarchy" in combined || "hyprland" in combined -> OMARCHY
                "linux" in combined || "arch" in combined || "wayland" in combined -> LINUX
                "mac" in combined || "darwin" in combined || "version 1" in combined -> MACOS
                else -> UNKNOWN
            }
        }
    }
}

data class KnownHost(
    val id: String,
    val name: String,
    val os: HostOS,
    val osVersion: String,
    val lastIp: String,
    val lastSeenMs: Long
)

/**
 * Persists previously connected desktop hosts (macOS / Omarchy Linux) in SharedPreferences
 * so the Companion Status screen always remembers devices connected before.
 */
object KnownHostsStore {
    private const val PREFS_NAME = "jync_known_hosts"
    private const val KEY_HOSTS_JSON = "hosts_json"
    private const val MAX_HOSTS = 10

    private var prefs: SharedPreferences? = null
    private val lock = Any()

    private val _hosts = MutableStateFlow<List<KnownHost>>(emptyList())
    val hosts: StateFlow<List<KnownHost>> = _hosts.asStateFlow()

    fun init(context: Context) {
        synchronized(lock) {
            if (prefs != null) return
            prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            _hosts.value = loadLocked()
        }
    }

    fun remember(name: String, os: HostOS, osVersion: String, lastIp: String = "") {
        val cleanName = name.trim()
        if (cleanName.isBlank()) return
        val id = "${cleanName.lowercase()}::${os.wireId}"

        synchronized(lock) {
            val current = _hosts.value
            val prev = current.firstOrNull {
                it.id == id || it.name.equals(cleanName, ignoreCase = true)
            }
            val effectiveOs = if (os != HostOS.UNKNOWN) os else (prev?.os ?: HostOS.UNKNOWN)
            val effectiveIp = lastIp.trim().ifBlank { prev?.lastIp.orEmpty() }
            val effectiveVer = osVersion.trim().ifBlank { prev?.osVersion.orEmpty() }
            val entry = KnownHost(
                id = "${cleanName.lowercase()}::${effectiveOs.wireId}",
                name = cleanName,
                os = effectiveOs,
                osVersion = effectiveVer,
                lastIp = effectiveIp,
                lastSeenMs = System.currentTimeMillis()
            )
            val updated = buildList {
                add(entry)
                current.filterNot {
                    it.id == id || it.name.equals(cleanName, ignoreCase = true)
                }.forEach { add(it) }
            }.take(MAX_HOSTS)
            _hosts.value = updated
            saveLocked(updated)
        }
    }

    fun updateLastIp(hostName: String, ip: String) {
        val cleanIp = ip.trim()
        val cleanName = hostName.trim()
        if (cleanIp.isBlank() || cleanName.isBlank()) return

        synchronized(lock) {
            val current = _hosts.value
            var changed = false
            val updated = current.map { item ->
                if (item.name.equals(cleanName, ignoreCase = true) && item.lastIp != cleanIp) {
                    changed = true
                    item.copy(lastIp = cleanIp, lastSeenMs = System.currentTimeMillis())
                } else {
                    item
                }
            }
            if (changed) {
                _hosts.value = updated
                saveLocked(updated)
            }
        }
    }

    fun forget(id: String) {
        synchronized(lock) {
            val updated = _hosts.value.filterNot { it.id == id }
            _hosts.value = updated
            saveLocked(updated)
        }
    }

    private fun loadLocked(): List<KnownHost> {
        val raw = prefs?.getString(KEY_HOSTS_JSON, null) ?: return emptyList()
        return runCatching {
            val arr = JSONArray(raw)
            buildList {
                for (i in 0 until arr.length()) {
                    val o = arr.optJSONObject(i) ?: continue
                    val name = o.optString("name").trim()
                    if (name.isBlank()) continue
                    val os = HostOS.fromWireId(o.optString("os"))
                    add(
                        KnownHost(
                            id = o.optString("id", "${name.lowercase()}::${os.wireId}"),
                            name = name,
                            os = os,
                            osVersion = o.optString("osVersion", ""),
                            lastIp = o.optString("lastIp", ""),
                            lastSeenMs = o.optLong("lastSeenMs", 0L)
                        )
                    )
                }
            }
        }.getOrDefault(emptyList())
    }

    private fun saveLocked(list: List<KnownHost>) {
        val arr = JSONArray()
        list.forEach { h ->
            arr.put(
                JSONObject()
                    .put("id", h.id)
                    .put("name", h.name)
                    .put("os", h.os.wireId)
                    .put("osVersion", h.osVersion)
                    .put("lastIp", h.lastIp)
                    .put("lastSeenMs", h.lastSeenMs)
            )
        }
        prefs?.edit()?.putString(KEY_HOSTS_JSON, arr.toString())?.apply()
    }
}
