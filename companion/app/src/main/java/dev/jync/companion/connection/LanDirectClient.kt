package dev.jync.companion.connection

import android.util.Base64
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONObject
import java.io.BufferedInputStream
import java.io.BufferedOutputStream
import java.io.ByteArrayInputStream
import java.io.DataInputStream
import java.io.IOException
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import java.util.concurrent.atomic.AtomicInteger

/**
 * Direct LAN fast-path client talking directly to Go `jyncd` on macOS:
 * - UDP (`:27185`): 2–5 ms Trackpad input + direct RTT probe (zero ADB hop, zero TCP HoL blocking)
 * - WebSocket (`:27186/ws/android`): Control, Deck, Notifications isolated from 8 Mbps H.264 video
 *
 * Bootstrapped automatically via `LAN_CONFIG` (`0x04`) over ADB with zero manual IP entry,
 * and degrades transparently back to ADB whenever direct LAN is unreachable.
 */
object LanDirectClient {
    private const val TAG = "JyncLanDirect"

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val random = SecureRandom()
    private val seq = AtomicInteger(0)

    private val _udpReady = MutableStateFlow(false)
    val udpReady: StateFlow<Boolean> = _udpReady.asStateFlow()

    private val _wsReady = MutableStateFlow(false)
    val wsReady: StateFlow<Boolean> = _wsReady.asStateFlow()

    private val _lanHost = MutableStateFlow<String?>(null)
    val lanHost: StateFlow<String?> = _lanHost.asStateFlow()

    private val _lanRttMs = MutableStateFlow(-1L)
    val lanRttMs: StateFlow<Long> = _lanRttMs.asStateFlow()

    @Volatile
    private var token8: ByteArray = ByteArray(WireProtocol.UDP_TOKEN_LEN)

    @Volatile
    private var udpSocket: DatagramSocket? = null

    @Volatile
    private var udpTargetAddr: InetAddress? = null

    @Volatile
    private var udpTargetPort: Int = 27185

    private var sessionJob: Job? = null

    private val udpSendChannel = Channel<ByteArray>(capacity = 96, onBufferOverflow = BufferOverflow.DROP_OLDEST)
    private val wsSendChannel = Channel<ByteArray>(capacity = 128, onBufferOverflow = BufferOverflow.DROP_OLDEST)

    fun isUdpReady(): Boolean = _udpReady.value && udpSocket != null && udpTargetAddr != null
    fun isWsReady(): Boolean = _wsReady.value

    fun configureFromJson(json: JSONObject) {
        val hostsArr = json.optJSONArray("hosts") ?: return
        val hosts = ArrayList<String>(hostsArr.length())
        for (i in 0 until hostsArr.length()) {
            val h = hostsArr.optString(i)
            if (h.isNotBlank()) hosts.add(h)
        }
        val wsPort = json.optInt("wsPort", 27186)
        val udpPort = json.optInt("udpPort", 27185)
        val tokenHex = json.optString("token", "")
        if (hosts.isEmpty() || tokenHex.length < 16) return

        val parsedToken8 = hexToBytes(tokenHex.take(16)) ?: return
        token8 = parsedToken8

        disconnect()
        sessionJob = scope.launch {
            startDirectSession(hosts, wsPort, udpPort, tokenHex, parsedToken8)
        }
    }

    fun disconnect() {
        sessionJob?.cancel()
        sessionJob = null
        _udpReady.value = false
        _wsReady.value = false
        _lanHost.value = null
        _lanRttMs.value = -1L
        udpTargetAddr = null
        try { udpSocket?.close() } catch (_: Exception) {}
        udpSocket = null
    }

    /** Enqueues a WireFrame onto the non-blocking Direct LAN UDP fast-path. */
    fun sendInputUdp(frame: WireFrame): Boolean {
        if (!isUdpReady()) return false
        val pkt = frame.encodeUdpPacket(token8)
        return udpSendChannel.trySend(pkt).isSuccess
    }

    /** Enqueues a WireFrame onto the Direct LAN WebSocket (Control / Deck / Notifications). */
    fun sendControlWs(frame: WireFrame): Boolean {
        if (!_wsReady.value) return false
        return wsSendChannel.trySend(frame.encode()).isSuccess
    }

    private suspend fun startDirectSession(
        hosts: List<String>,
        wsPort: Int,
        udpPort: Int,
        tokenHex: String,
        tok8: ByteArray
    ) {
        // 1. Probe candidate Mac LAN hosts via UDP Ping to find the fastest reachable LAN IP
        val sock = try {
            DatagramSocket().apply {
                soTimeout = 600
                trafficClass = 0x10 // IPTOS_LOWDELAY
            }
        } catch (e: Exception) {
            Log.w(TAG, "Could not create UDP socket: ${e.message}")
            return
        }
        udpSocket = sock

        var resolvedHost: String? = null
        var resolvedAddr: InetAddress? = null

        for (host in hosts) {
            if (!scope.isActive) return
            try {
                val addr = InetAddress.getByName(host)
                val nowMs = System.currentTimeMillis()
                val pingPayload = JSONObject().put("timestampMs", nowMs).toString().toByteArray(Charsets.UTF_8)
                val pingFrame = WireFrame(
                    channel = WireProtocol.Channel.CONTROL,
                    type = WireProtocol.ControlOpcode.PING,
                    sequence = seq.incrementAndGet(),
                    payload = pingPayload
                )
                val data = pingFrame.encodeUdpPacket(tok8)
                sock.send(DatagramPacket(data, data.size, addr, udpPort))

                val recvBuf = ByteArray(1024)
                val respPkt = DatagramPacket(recvBuf, recvBuf.size)
                sock.receive(respPkt)
                if (isValidUdpPong(recvBuf, respPkt.length, tok8)) {
                    resolvedHost = host
                    resolvedAddr = addr
                    _lanRttMs.value = (System.currentTimeMillis() - nowMs).coerceAtLeast(0L)
                    break
                }
            } catch (_: Exception) {
                // Host unreachable or timed out — try next interface
            }
        }

        if (resolvedHost == null || resolvedAddr == null) {
            Log.i(TAG, "Direct LAN UDP unreachable (restricted Wi-Fi) — staying on ADB tunnel")
            try { sock.close() } catch (_: Exception) {}
            udpSocket = null
            return
        }

        udpTargetAddr = resolvedAddr
        udpTargetPort = udpPort
        _lanHost.value = resolvedHost
        _udpReady.value = true
        Log.i(TAG, "Direct LAN UDP active -> $resolvedHost:$udpPort (RTT ${_lanRttMs.value}ms)")

        // Launch UDP writer + UDP pong reader + periodic RTT probe
        val udpWriterJob = scope.launch {
            for (pktBytes in udpSendChannel) {
                val s = udpSocket ?: break
                val target = udpTargetAddr ?: break
                try {
                    s.send(DatagramPacket(pktBytes, pktBytes.size, target, udpTargetPort))
                } catch (_: Exception) {
                    _udpReady.value = false
                    break
                }
            }
        }

        val udpReaderJob = scope.launch {
            try { sock.soTimeout = 0 } catch (_: Exception) {}
            val buf = ByteArray(2048)
            while (isActive && _udpReady.value) {
                try {
                    val pkt = DatagramPacket(buf, buf.size)
                    sock.receive(pkt)
                    handleUdpInbound(buf, pkt.length, tok8)
                } catch (_: Exception) {
                    break
                }
            }
        }

        val udpPingJob = scope.launch {
            while (isActive && _udpReady.value) {
                delay(2500L)
                val pingPayload = JSONObject().put("timestampMs", System.currentTimeMillis())
                    .toString().toByteArray(Charsets.UTF_8)
                val frame = WireFrame(
                    channel = WireProtocol.Channel.CONTROL,
                    type = WireProtocol.ControlOpcode.PING,
                    sequence = seq.incrementAndGet(),
                    payload = pingPayload
                )
                udpSendChannel.trySend(frame.encodeUdpPacket(tok8))
            }
        }

        // 2. Connect Direct LAN WebSocket (/ws/android?token=...) for Control, Deck & Notifications
        try {
            runDirectWebSocketLoop(resolvedHost, wsPort, tokenHex)
        } finally {
            udpWriterJob.cancel()
            udpReaderJob.cancel()
            udpPingJob.cancel()
        }
    }

    private suspend fun runDirectWebSocketLoop(host: String, port: Int, tokenHex: String) {
        while (scope.isActive && _udpReady.value) {
            var socket: Socket? = null
            var writerJob: Job? = null
            try {
                val s = Socket()
                s.tcpNoDelay = true
                runCatching { s.trafficClass = 0x10 } // IPTOS_LOWDELAY for low-latency display & control frames
                s.connect(InetSocketAddress(host, port), 2500)
                socket = s

                val rawIn = BufferedInputStream(s.getInputStream(), 65_536)
                val rawOut = BufferedOutputStream(s.getOutputStream(), 65_536)

                if (!performWsHandshake(rawIn, rawOut, host, port, tokenHex)) {
                    s.close()
                    delay(3000L)
                    continue
                }

                _wsReady.value = true
                Log.i(TAG, "Direct LAN WebSocket connected -> ws://$host:$port/ws/android")

                val writeLock = Any()
                writerJob = scope.launch {
                    for (payload in wsSendChannel) {
                        try {
                            synchronized(writeLock) {
                                writeMaskedClientFrame(rawOut, 0x2, payload)
                            }
                        } catch (_: IOException) {
                            try { s.close() } catch (_: Exception) {}
                            break
                        }
                    }
                }

                val din = DataInputStream(rawIn)
                while (scope.isActive) {
                    val (opcode, data) = readServerWsFrame(din) ?: break
                    when (opcode) {
                        0x2 -> { // Binary WireFrame from Mac/jyncd
                            val frame = runCatching {
                                WireFrame.readFrom(DataInputStream(ByteArrayInputStream(data)))
                            }.getOrNull()
                            if (frame != null) {
                                MuxServer.dispatchInboundFrame(frame)
                            }
                        }
                        0x9 -> { // Ping -> proper RFC 6455 Pong (0xA)
                            synchronized(writeLock) {
                                writeMaskedClientFrame(rawOut, 0xA, data)
                            }
                        }
                        0x8 -> break // Close
                    }
                }
            } catch (e: Exception) {
                Log.d(TAG, "Direct LAN WS closed: ${e.message}")
            } finally {
                _wsReady.value = false
                writerJob?.cancel()
                try { socket?.close() } catch (_: Exception) {}
            }
            delay(2500L)
        }
    }

    private fun performWsHandshake(
        input: BufferedInputStream,
        output: BufferedOutputStream,
        host: String,
        port: Int,
        tokenHex: String
    ): Boolean {
        val keyBytes = ByteArray(16)
        random.nextBytes(keyBytes)
        val key = Base64.encodeToString(keyBytes, Base64.NO_WRAP)

        val req = "GET /ws/android?token=$tokenHex HTTP/1.1\r\n" +
            "Host: $host:$port\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Key: $key\r\n" +
            "Sec-WebSocket-Version: 13\r\n\r\n"
        output.write(req.toByteArray(Charsets.US_ASCII))
        output.flush()

        val statusLine = readAsciiLine(input) ?: return false
        if (!statusLine.contains("101")) return false
        while (true) {
            val line = readAsciiLine(input) ?: return false
            if (line.isEmpty()) break
        }
        return true
    }

    private fun readAsciiLine(input: BufferedInputStream): String? {
        val sb = StringBuilder()
        var prev = -1
        while (true) {
            val b = input.read()
            if (b == -1) return null
            if (b == '\n'.code && prev == '\r'.code) {
                sb.setLength(sb.length - 1)
                return sb.toString()
            }
            sb.append(b.toChar())
            prev = b
        }
    }

    private fun writeMaskedClientFrame(out: BufferedOutputStream, opcode: Int, payload: ByteArray) {
        out.write(0x80 or (opcode and 0x0F))
        val len = payload.size
        when {
            len < 126 -> out.write(0x80 or len)
            len <= 65535 -> {
                out.write(0x80 or 126)
                out.write((len ushr 8) and 0xFF)
                out.write(len and 0xFF)
            }
            else -> {
                out.write(0x80 or 127)
                val bb = ByteBuffer.allocate(8).order(ByteOrder.BIG_ENDIAN).putLong(len.toLong()).array()
                out.write(bb)
            }
        }
        val mask = ByteArray(4)
        random.nextBytes(mask)
        out.write(mask)
        val masked = ByteArray(len)
        for (i in 0 until len) {
            masked[i] = (payload[i].toInt() xor mask[i % 4].toInt()).toByte()
        }
        out.write(masked)
        out.flush()
    }

    private fun readServerWsFrame(din: DataInputStream): Pair<Int, ByteArray>? {
        val b0 = din.readUnsignedByte()
        val b1 = din.readUnsignedByte()
        val opcode = b0 and 0x0F
        val masked = (b1 and 0x80) != 0
        var length = (b1 and 0x7F).toLong()
        if (length == 126L) {
            length = din.readUnsignedShort().toLong()
        } else if (length == 127L) {
            length = din.readLong()
        }
        if (length < 0 || length > 20 * 1024 * 1024) return null

        val mask = if (masked) ByteArray(4).also { din.readFully(it) } else null
        val payload = ByteArray(length.toInt())
        if (payload.isNotEmpty()) {
            din.readFully(payload)
            if (mask != null) {
                for (i in payload.indices) {
                    payload[i] = (payload[i].toInt() xor mask[i % 4].toInt()).toByte()
                }
            }
        }
        return opcode to payload
    }

    private fun isValidUdpPong(buf: ByteArray, len: Int, expectedTok: ByteArray): Boolean {
        val prefixLen = 2 + WireProtocol.UDP_TOKEN_LEN
        if (len < prefixLen + WireProtocol.HEADER_SIZE) return false
        if (buf[0] != WireProtocol.UDP_MAGIC_0 || buf[1] != WireProtocol.UDP_MAGIC_1) return false
        for (i in 0 until WireProtocol.UDP_TOKEN_LEN) {
            if (buf[2 + i] != expectedTok[i]) return false
        }
        return buf[prefixLen] == WireProtocol.MAGIC_0 &&
            buf[prefixLen + 1] == WireProtocol.MAGIC_1 &&
            buf[prefixLen + 2] == WireProtocol.Channel.CONTROL &&
            buf[prefixLen + 3] == WireProtocol.ControlOpcode.PONG
    }

    private fun handleUdpInbound(buf: ByteArray, len: Int, expectedTok: ByteArray) {
        if (!isValidUdpPong(buf, len, expectedTok)) return
        val offset = 2 + WireProtocol.UDP_TOKEN_LEN
        val frame = runCatching {
            WireFrame.readFrom(DataInputStream(ByteArrayInputStream(buf, offset, len - offset)))
        }.getOrNull() ?: return
        val json = runCatching { JSONObject(frame.payload.toString(Charsets.UTF_8)) }.getOrNull() ?: return
        val ts = json.optLong("timestampMs", 0L)
        if (ts > 0L) {
            _lanRttMs.value = (System.currentTimeMillis() - ts).coerceAtLeast(0L)
        }
    }

    private fun hexToBytes(hex: String): ByteArray? {
        if (hex.length % 2 != 0) return null
        val out = ByteArray(hex.length / 2)
        for (i in out.indices) {
            val hi = Character.digit(hex[i * 2], 16)
            val lo = Character.digit(hex[i * 2 + 1], 16)
            if (hi < 0 || lo < 0) return null
            out[i] = ((hi shl 4) or lo).toByte()
        }
        return out
    }
}
