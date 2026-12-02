package dev.jync.companion.connection

import android.net.LocalServerSocket
import android.net.LocalSocket
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.DataInputStream
import java.io.IOException
import java.io.OutputStream
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * Abstract Unix domain socket server (`localabstract:jync_mux`) paired with
 * `adb forward tcp:27183 localabstract:jync_mux` on macOS.
 *
 * Keeps transport simple, loopback-only, and immune to LAN firewall policies.
 */
object MuxServer {
    private const val TAG = "JyncMuxServer"

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val handlers = ConcurrentHashMap<Byte, (WireFrame) -> Unit>()
    private val sequences = ConcurrentHashMap<Byte, AtomicInteger>()
    private val writeLock = Any()

    private var serverSocket: LocalServerSocket? = null
    private var acceptJob: Job? = null

    @Volatile
    private var activeClient: LocalSocket? = null

    @Volatile
    private var activeOutput: OutputStream? = null

    private val _isConnected = MutableStateFlow(false)
    val isConnected: StateFlow<Boolean> = _isConnected.asStateFlow()

    private val _peerName = MutableStateFlow("Waiting for Mac (adb forward)…")
    val peerName: StateFlow<String> = _peerName.asStateFlow()

    var onClientConnected: (() -> Unit)? = null
    var onClientDisconnected: (() -> Unit)? = null

    fun registerHandler(channel: Byte, handler: (WireFrame) -> Unit) {
        handlers[channel] = handler
    }

    fun updatePeerName(name: String) {
        _peerName.value = name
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
        stopInternal()
    }

    fun send(channel: Byte, type: Byte, payload: ByteArray = ByteArray(0)): Boolean {
        val out = activeOutput ?: return false
        val seq = sequences.computeIfAbsent(channel) { AtomicInteger(0) }.incrementAndGet()
        val frame = WireFrame(channel = channel, type = type, sequence = seq, payload = payload)

        return synchronized(writeLock) {
            try {
                out.writeWireFrame(frame)
                true
            } catch (e: IOException) {
                Log.w(TAG, "Write failed on channel $channel: ${e.message}")
                closeClient()
                false
            }
        }
    }

    fun sendJson(channel: Byte, type: Byte, json: JSONObject): Boolean {
        return send(channel, type, json.toString().toByteArray(Charsets.UTF_8))
    }

    private fun handleClientSession(client: LocalSocket) {
        closeClient()
        activeClient = client
        activeOutput = BufferedOutputStream(client.outputStream, 65_536)
        _isConnected.value = true
        _peerName.value = "Connected via ADB Tunnel"
        onClientConnected?.invoke()

        try {
            val input = DataInputStream(BufferedInputStream(client.inputStream, 65_536))
            while (true) {
                val frame = WireFrame.readFrom(input)
                handlers[frame.channel]?.invoke(frame)
            }
        } catch (e: Exception) {
            Log.i(TAG, "Client disconnected: ${e.message}")
        } finally {
            closeClient()
            onClientDisconnected?.invoke()
        }
    }

    private fun closeClient() {
        synchronized(writeLock) {
            try { activeOutput?.close() } catch (_: IOException) {}
            try { activeClient?.close() } catch (_: IOException) {}
            activeOutput = null
            activeClient = null
        }
        _isConnected.value = false
        _peerName.value = "Waiting for Mac (adb forward)…"
    }

    private fun stopInternal() {
        closeClient()
        try { serverSocket?.close() } catch (_: IOException) {}
        serverSocket = null
    }
}
