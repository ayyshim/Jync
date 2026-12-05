package dev.jync.companion.connection

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionManager
import android.net.wifi.WifiManager
import android.os.Build
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleService
import dev.jync.companion.camera.ContinuityCameraState
import dev.jync.companion.camera.ContinuityCameraStreamer
import dev.jync.companion.deck.DeckStore
import dev.jync.companion.input.JyncAccessibilityService
import dev.jync.companion.monitor.MacDisplayDecoder
import dev.jync.companion.monitor.MacDisplayStore
import dev.jync.companion.notifications.JyncNotificationListenerService
import dev.jync.companion.streaming.AppCatalogProvider
import dev.jync.companion.streaming.ScreenStreamer
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import org.json.JSONObject

/**
 * Persistent foreground service owning the `jync_mux` local socket server,
 * screen streaming (`MediaProjection`), Continuity Camera (`CameraX`), and channel dispatch.
 */
class JyncForegroundService : LifecycleService() {

    companion object {
        private const val TAG = "JyncService"
        private const val CHANNEL_ID = "jync_continuity_service"
        private const val NOTIF_ID = 1001

        const val ACTION_START = "dev.jync.companion.ACTION_START"
        const val ACTION_SET_PROJECTION = "dev.jync.companion.ACTION_SET_PROJECTION"
        const val ACTION_STOP = "dev.jync.companion.ACTION_STOP"
        const val EXTRA_RESULT_CODE = "result_code"
        const val EXTRA_RESULT_DATA = "result_data"

        @Volatile
        var instance: JyncForegroundService? = null
            private set

        private val _screenConsentGranted = MutableStateFlow(false)
        val screenConsentGranted: StateFlow<Boolean> = _screenConsentGranted.asStateFlow()

        private val _screenStreaming = MutableStateFlow(false)
        val screenStreaming: StateFlow<Boolean> = _screenStreaming.asStateFlow()

        private val _cameraState = MutableStateFlow(ContinuityCameraState())
        val cameraState: StateFlow<ContinuityCameraState> = _cameraState.asStateFlow()

        fun start(context: Context) {
            val intent = Intent(context, JyncForegroundService::class.java).setAction(ACTION_START)
            ContextCompat.startForegroundService(context, intent)
        }

        fun provideMediaProjection(context: Context, resultCode: Int, data: Intent) {
            val intent = Intent(context, JyncForegroundService::class.java).apply {
                action = ACTION_SET_PROJECTION
                putExtra(EXTRA_RESULT_CODE, resultCode)
                putExtra(EXTRA_RESULT_DATA, data)
            }
            ContextCompat.startForegroundService(context, intent)
        }
    }

    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private lateinit var screenStreamer: ScreenStreamer
    private lateinit var appCatalog: AppCatalogProvider
    private lateinit var cameraStreamer: ContinuityCameraStreamer

    private var mediaProjection: MediaProjection? = null
    private var screenWakeLock: PowerManager.WakeLock? = null
    private var wifiLowLatencyLock: WifiManager.WifiLock? = null

    override fun onCreate() {
        super.onCreate()
        instance = this
        KnownHostsStore.init(this)
        createNotificationChannel()
        promoteForeground(includeMediaProjection = false, includeCamera = false)

        screenStreamer = ScreenStreamer(this) {
            // Invoked when Android 14/15 revokes MediaProjection (e.g., screen locked).
            mediaProjection = null
            _screenConsentGranted.value = false
            _screenStreaming.value = false
            releaseScreenWakeLock()
            Log.i(TAG, "MediaProjection ended — consent cleared")
        }
        appCatalog = AppCatalogProvider(this)
        cameraStreamer = ContinuityCameraStreamer(this, this)

        serviceScope.launch {
            cameraStreamer.state.collect { _cameraState.value = it }
        }

        MuxServer.onClientConnected = {
            acquireWifiLowLatencyLock()
            sendHello()
            JyncAccessibilityService.instance?.broadcastCurrentForegroundApp()
        }
        MuxServer.onClientDisconnected = {
            releaseWifiLowLatencyLock()
            // Pause frame transmission without destroying single-use MediaProjection.
            screenStreamer.pauseTransmission()
            _screenStreaming.value = false
            releaseScreenWakeLock()
            cameraStreamer.stop()
            DeckStore.markAllDisconnected()
            MacDisplayStore.markDisconnected()
        }

        MuxServer.registerHandler(WireProtocol.Channel.CONTROL) { frame ->
            handleControlFrame(frame)
        }
        MuxServer.registerHandler(WireProtocol.Channel.NOTIFICATIONS) { frame ->
            JyncNotificationListenerService.instance?.handleIncomingFrame(frame)
        }
        MuxServer.registerHandler(WireProtocol.Channel.INPUT) { frame ->
            JyncAccessibilityService.instance?.handleInputFrame(frame)
        }
        MuxServer.registerHandler(WireProtocol.Channel.MAC_DISPLAY_VIDEO) { frame ->
            MacDisplayDecoder.handleVideoFrame(frame)
        }

        MuxServer.start()
        Log.i(TAG, "JyncForegroundService created")
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        super.onStartCommand(intent, flags, startId)
        when (intent?.action) {
            ACTION_SET_PROJECTION -> {
                val resultCode = intent.getIntExtra(EXTRA_RESULT_CODE, Activity.RESULT_CANCELED)
                val resultData = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(EXTRA_RESULT_DATA, Intent::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(EXTRA_RESULT_DATA)
                }
                if (resultCode == Activity.RESULT_OK && resultData != null) {
                    promoteForeground(includeMediaProjection = true, includeCamera = hasCameraPermission())
                    val mpm = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as MediaProjectionManager
                    screenStreamer.releaseAll()
                    mediaProjection?.stop()
                    mediaProjection = mpm.getMediaProjection(resultCode, resultData)
                    _screenConsentGranted.value = (mediaProjection != null)
                    Log.i(TAG, "MediaProjection consent granted: ${_screenConsentGranted.value}")
                }
            }
            ACTION_STOP -> {
                stopSelf()
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        releaseWifiLowLatencyLock()
        releaseScreenWakeLock()
        screenStreamer.releaseAll()
        cameraStreamer.stop()
        mediaProjection?.stop()
        mediaProjection = null
        _screenConsentGranted.value = false
        _screenStreaming.value = false
        MuxServer.stop()
        serviceScope.cancel()
        instance = null
        super.onDestroy()
    }

    fun startContinuityCameraLocal(lens: String = "rear") {
        if (!hasCameraPermission()) return
        promoteForeground(includeMediaProjection = mediaProjection != null, includeCamera = true)
        cameraStreamer.start(lens = lens)
    }

    fun stopContinuityCameraLocal() {
        cameraStreamer.stop()
    }

    fun toggleContinuityTorch() {
        val next = !_cameraState.value.torch
        cameraStreamer.applyControl(JSONObject().put("torch", next))
    }

    fun flipContinuityLens() {
        val next = if (_cameraState.value.lens == "rear") "front" else "rear"
        cameraStreamer.applyControl(JSONObject().put("lens", next))
    }

    fun attachCameraPreviewSurface(surface: android.view.Surface?) {
        cameraStreamer.attachPreviewSurface(surface)
    }

    private fun handleControlFrame(frame: WireFrame) {
        val text = frame.payload.toString(Charsets.UTF_8)
        val json = runCatching { if (text.isBlank()) JSONObject() else JSONObject(text) }.getOrNull()
            ?: JSONObject()

        when (frame.type) {
            WireProtocol.ControlOpcode.HELLO -> {
                val name = json.optString("deviceName", "Host")
                val osField = json.optString("os", "")
                val osVersion = json.optString("osVersion", "")
                val detectedOs = HostOS.detect(osField, osVersion, name)
                MuxServer.updatePeerInfo(name, detectedOs)
                KnownHostsStore.remember(
                    name = name,
                    os = detectedOs,
                    osVersion = osVersion,
                    lastIp = LanDirectClient.lanHost.value.orEmpty()
                )
                sendHello()
            }
            WireProtocol.ControlOpcode.PING -> {
                MuxServer.sendJson(WireProtocol.Channel.CONTROL, WireProtocol.ControlOpcode.PONG, json)
            }
            WireProtocol.ControlOpcode.LAN_CONFIG -> {
                LanDirectClient.configureFromJson(json)
                val firstIp = json.optJSONArray("hosts")?.optString(0).orEmpty()
                val curPeer = MuxServer.peerName.value
                if (firstIp.isNotBlank() && curPeer.isNotBlank() && !curPeer.startsWith("Connected via") && !curPeer.startsWith("Waiting")) {
                    KnownHostsStore.updateLastIp(curPeer, firstIp)
                }
            }
            WireProtocol.ControlOpcode.APP_CATALOG_REQ -> {
                serviceScope.launch {
                    val catalog = appCatalog.buildCatalogJson()
                    MuxServer.sendJson(
                        WireProtocol.Channel.CONTROL,
                        WireProtocol.ControlOpcode.APP_CATALOG_RES,
                        catalog
                    )
                }
            }
            WireProtocol.ControlOpcode.LAUNCH_APP -> {
                val pkg = json.optString("packageName")
                val activity = json.optString("activityName").takeIf { it.isNotBlank() }
                if (pkg.isNotBlank()) {
                    appCatalog.launchApp(pkg, activity)
                }
            }
            WireProtocol.ControlOpcode.SCREEN_START -> {
                val projection = mediaProjection
                if (projection == null) {
                    Log.w(TAG, "SCREEN_START requested before MediaProjection permission granted")
                    _screenConsentGranted.value = false
                    _screenStreaming.value = false
                    return
                }
                acquireScreenWakeLock()
                val metrics = resources.displayMetrics
                val width = json.optInt("width", metrics.widthPixels).coerceAtMost(metrics.widthPixels)
                val height = json.optInt("height", metrics.heightPixels).coerceAtMost(metrics.heightPixels)
                val bitrate = json.optInt("bitrate", 8_000_000)
                val fps = json.optInt("fps", 60)
                val useHevc = json.optString("codec", "h264").equals("h265", ignoreCase = true)

                screenStreamer.start(projection, width, height, bitrate, fps, useHevc)
                _screenStreaming.value = screenStreamer.isStreaming
            }
            WireProtocol.ControlOpcode.SCREEN_STOP -> {
                screenStreamer.pauseTransmission()
                _screenStreaming.value = false
                releaseScreenWakeLock()
            }
            WireProtocol.ControlOpcode.SCREEN_KEYFRAME -> {
                screenStreamer.resendConfigAndKeyframe()
            }
            WireProtocol.ControlOpcode.CAMERA_START -> {
                if (!hasCameraPermission()) {
                    Log.w(TAG, "CAMERA_START requested without CAMERA permission")
                    return
                }
                promoteForeground(includeMediaProjection = mediaProjection != null, includeCamera = true)
                cameraStreamer.start(
                    lens = json.optString("lens", "rear"),
                    width = json.optInt("width", 1920),
                    height = json.optInt("height", 1080),
                    fps = json.optInt("fps", 30),
                    bitrate = json.optInt("bitrate", 4_000_000)
                )
            }
            WireProtocol.ControlOpcode.CAMERA_STOP -> {
                cameraStreamer.stop()
            }
            WireProtocol.ControlOpcode.CAMERA_CONTROL -> {
                cameraStreamer.applyControl(json)
            }
            WireProtocol.ControlOpcode.DECK_STATE -> {
                DeckStore.updateFromJson(json)
            }
            WireProtocol.ControlOpcode.MAC_DISPLAY_STATE -> {
                MacDisplayStore.updateFromJson(json)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun acquireScreenWakeLock() {
        try {
            if (screenWakeLock?.isHeld == true) return
            val pm = getSystemService(Context.POWER_SERVICE) as PowerManager
            // Keep screen dimly awake while streaming so Android 15 does not lock and revoke MediaProjection.
            val lock = pm.newWakeLock(
                PowerManager.SCREEN_DIM_WAKE_LOCK or PowerManager.ACQUIRE_CAUSES_WAKEUP,
                "Jync::ScreenStreamingWakeLock"
            )
            lock.setReferenceCounted(false)
            lock.acquire(60 * 60 * 1000L) // up to 1 hour, released immediately when streaming stops
            screenWakeLock = lock
        } catch (e: Exception) {
            Log.w(TAG, "Could not acquire screen wake lock: ${e.message}")
        }
    }

    private fun releaseScreenWakeLock() {
        try {
            if (screenWakeLock?.isHeld == true) {
                screenWakeLock?.release()
            }
        } catch (_: Exception) {}
        screenWakeLock = null
    }

    private fun acquireWifiLowLatencyLock() {
        try {
            if (wifiLowLatencyLock?.isHeld == true) return
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager ?: return
            val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY
            } else {
                @Suppress("DEPRECATION")
                WifiManager.WIFI_MODE_FULL_HIGH_PERF
            }
            val lock = wm.createWifiLock(mode, "Jync::LowLatencyWifi")
            lock.setReferenceCounted(false)
            lock.acquire()
            wifiLowLatencyLock = lock
            Log.i(TAG, "Acquired WIFI_MODE_FULL_LOW_LATENCY lock")
        } catch (e: Exception) {
            Log.w(TAG, "Could not acquire Wi-Fi low-latency lock: ${e.message}")
        }
    }

    private fun releaseWifiLowLatencyLock() {
        try {
            if (wifiLowLatencyLock?.isHeld == true) {
                wifiLowLatencyLock?.release()
            }
        } catch (_: Exception) {}
        wifiLowLatencyLock = null
    }

    private fun sendHello() {
        val metrics = resources.displayMetrics
        val hello = JSONObject().apply {
            put("protocolVersion", 1)
            put("deviceName", "${Build.MANUFACTURER} ${Build.MODEL}".trim())
            put("osVersion", "Android ${Build.VERSION.RELEASE}")
            put("screenWidth", metrics.widthPixels)
            put("screenHeight", metrics.heightPixels)
        }
        MuxServer.sendJson(WireProtocol.Channel.CONTROL, WireProtocol.ControlOpcode.HELLO, hello)
    }

    private fun hasCameraPermission(): Boolean {
        return ContextCompat.checkSelfPermission(this, android.Manifest.permission.CAMERA) ==
            PackageManager.PERMISSION_GRANTED
    }

    private fun promoteForeground(includeMediaProjection: Boolean, includeCamera: Boolean) {
        val notification = buildServiceNotification()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            var type = ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            if (includeMediaProjection) {
                type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            }
            if (includeCamera && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                type = type or ServiceInfo.FOREGROUND_SERVICE_TYPE_CAMERA
            }
            startForeground(NOTIF_ID, notification, type)
        } else {
            startForeground(NOTIF_ID, notification)
        }
    }

    private fun createNotificationChannel() {
        val manager = getSystemService(NotificationManager::class.java)
        val channel = NotificationChannel(
            CHANNEL_ID,
            "Jync Continuity Service",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "Maintains local ADB tunnel for desktop screen streaming, notifications, camera, and trackpad."
        }
        manager.createNotificationChannel(channel)
    }

    private fun buildServiceNotification(): Notification {
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentTitle("Jync Continuity Active")
            .setContentText("Listening on ADB tunnel localabstract:${WireProtocol.ABSTRACT_SOCKET_NAME}")
            .setOngoing(true)
            .build()
    }
}
