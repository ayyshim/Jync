package dev.jync.companion.connection

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * Abstract Unix domain socket server (`localabstract:jync_mux`) paired with
 * `adb forward tcp:27183 localabstract:jync_mux` on macOS/jyncd.
 *
 * All writes are strictly off-UI-thread and prioritized:
 * - Trackpad input routes over Direct LAN UDP when available (~2ms)
 * - Control/Deck/Notifications route over Direct LAN WebSocket when available
 * - H.264 video frames stay isolated in a droppable channel so they never block input or pings
 */
object MuxServer {
    private const val TAG = "JyncMuxServer"

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val handlers = ConcurrentHashMap<Byte, (WireFrame) -> Unit>()
    private val sequences = ConcurrentHashMap<Byte, AtomicInteger>()

    private var serverSocket: LocalServerSocket? = null
    private var acceptJob: Job? = null
    private var writerJob: Job? = null

    @Volatile
    private var activeClient: LocalSocket? = null

    private val highPriorityCh = Channel<ByteArray>(capacity = 256, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    private val videoCh = Channel<ByteArray>(capacity = 4, onBufferOverflow = BufferOverflow.DROP_OLDEST)

    private val _isConnected = MutableStateFlow(false)
    val isConnected: StateFlow<Boolean> = _isConnected.asStateFlow()

    private val _peerName = MutableStateFlow("Waiting for Host (adb forward)…")
    val peerName: StateFlow<String> = _peerName.asStateFlow()

    private val _peerOs = MutableStateFlow(HostOS.UNKNOWN)
    val peerOs: StateFlow<HostOS> = _peerOs.asStateFlow()

    var onClientConnected: (() -> Unit)? = null
    var onClientDisconnected: (() -> Unit)? = null

    fun registerHandler(channel: Byte, handler: (WireFrame) -> Unit) {
        handlers[channel] = handler
    }

    fun dispatchInboundFrame(frame: WireFrame) {
        handlers[frame.channel]?.invoke(frame)
    }

    fun updatePeerName(name: String) {
        _peerName.value = name
    }

    fun updatePeerInfo(name: String, os: HostOS) {
        _peerName.value = name
        _peerOs.value = os
    }

    fun start() {
        if (acceptJob?.isActive == true) return

        acceptJob = scope.launch {
            try {
                val server = LocalServerSocket(WireProtocol.ABSTRACT_SOCKET_NAME)
                serverSocket = server
                Log.i(TAG, "Listening on localabstract:${WireProtocol.ABSTRACT_SOCKET_NAME}")

                while (isActive) {
                    val client = server.accept()
                    handleClientSession(client)
                }
            } catch (e: IOException) {
                Log.w(TAG, "Mux server loop ended: ${e.message}")
            } finally {
                stopInternal()
            }
        }
    }

    fun stop() {
        acceptJob?.cancel()
        acceptJob = null
        LanDirectClient.disconnect()
        stopInternal()
    }

    /** Non-blocking prioritized send (safe to call from any thread, including Compose UI). */
    fun send(channel: Byte, type: Byte, payload: ByteArray = ByteArray(0)): Boolean {
        val seq = sequences.computeIfAbsent(channel) { AtomicInteger(0) }.incrementAndGet()
        val frame = WireFrame(channel = channel, type = type, sequence = seq, payload = payload)

        // 1. Direct LAN UDP fast-path for Trackpad input (bypasses ADB & TCP completely!)
        if (channel == WireProtocol.Channel.INPUT && LanDirectClient.sendInputUdp(frame)) {
            return true
        }

        // 2. Direct LAN WebSocket for Control, Deck & Notifications (isolated from video!)
        if ((channel == WireProtocol.Channel.CONTROL || channel == WireProtocol.Channel.NOTIFICATIONS) &&
            LanDirectClient.sendControlWs(frame)
        ) {
            return true
        }

        // 3. Dedicated async ADB tunnel fallback (and primary pipe for H.264 screen/camera video)
        if (activeClient == null) return false
        val encoded = frame.encode()
        return if (channel == WireProtocol.Channel.SCREEN_VIDEO || channel == WireProtocol.Channel.CAMERA_VIDEO) {
            videoCh.trySend(encoded).isSuccess
        } else {
            highPriorityCh.trySend(encoded).isSuccess
        }
    }

    fun sendJson(channel: Byte, type: Byte, json: JSONObject): Boolean {
        return send(channel, type, json.toString().toByteArray(Charsets.UTF_8))
    }

    private fun handleClientSession(client: LocalSocket) {
        closeClient()
        drainQueuedFrames()
        activeClient = client
        val output = BufferedOutputStream(client.outputStream, 65_536)

        // Prioritized single writer goroutine: ALWAYS drains high-priority input/control before video!
        writerJob = scope.launch {
            try {
                while (isActive) {
                    val nextHigh = highPriorityCh.tryReceive().getOrNull()
                    val bytes = nextHigh ?: select<ByteArray> {
                        highPriorityCh.onReceive { it }
                        videoCh.onReceive { it }
                    }
                    output.write(bytes)
                    // Flush immediately when queue is empty for minimal latency
                    if (highPriorityCh.isEmpty && videoCh.isEmpty) {
                        output.flush()
                    }
                }
            } catch (e: IOException) {
                Log.w(TAG, "ADB socket write closed: ${e.message}")
                try { client.close() } catch (_: IOException) {}
            }
        }

        _isConnected.value = true
        _peerName.value = "Connected via ADB Tunnel"
        onClientConnected?.invoke()

        try {
            val input = DataInputStream(BufferedInputStream(client.inputStream, 65_536))
            while (true) {
                val frame = WireFrame.readFrom(input)
                dispatchInboundFrame(frame)
            }
        } catch (e: Exception) {
            Log.i(TAG, "Client disconnected: ${e.message}")
        } finally {
            closeClient()
            LanDirectClient.disconnect()
            onClientDisconnected?.invoke()
        }
    }

    private fun drainQueuedFrames() {
        while (highPriorityCh.tryReceive().isSuccess) { /* discard stale */ }
        while (videoCh.tryReceive().isSuccess) { /* discard stale */ }
    }

    private fun closeClient() {
        writerJob?.cancel()
        writerJob = null
        try { activeClient?.close() } catch (_: IOException) {}
        activeClient = null
        _isConnected.value = false
        _peerName.value = "Waiting for Host (adb forward)…"
        _peerOs.value = HostOS.UNKNOWN
    }

    private fun stopInternal() {
        closeClient()
        try { serverSocket?.close() } catch (_: IOException) {}
        serverSocket = null
    }
}
