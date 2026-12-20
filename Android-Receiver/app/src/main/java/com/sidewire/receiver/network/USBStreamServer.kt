package com.sidewire.receiver.network

import android.os.Build
import android.os.Process
import android.util.Log
import android.view.Surface
import com.sidewire.receiver.video.HardwareDecoder
import java.io.BufferedInputStream
import java.io.DataInputStream
import java.io.EOFException
import java.io.OutputStream
import java.net.DatagramPacket
import java.net.DatagramSocket
import java.net.Inet4Address
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Full-duplex low-latency TCP server bound to 127.0.0.1:27183 (forwarded over USB via `adb forward`).
 *
 * Mac -> Android (Video):
 * - Handshake (16 bytes): "SIDE" + Width + Height + Codec
 * - Packet Framing (12 bytes + payload): FrameType + PTS_ms + PayloadSize + Annex-B bytes
 *
 * Android -> Mac (Touch Input):
 * - Touch Packet (16 bytes, Big-Endian):
 *   [0..3]   Magic "TOUC" (0x54 0x4F 0x55 0x43)
 *   [4]      Event Type (1=Down, 2=Drag, 3=Up, 4=RightClick, 5=Scroll)
 *   [5..7]   Reserved (0)
 *   [8..11]  Float32 X (normalized 0..1 or scroll deltaX)
 *   [12..15] Float32 Y (normalized 0..1 or scroll deltaY)
 */
class USBStreamServer(
    private val surfaceProvider: () -> Surface?,
    private val displaySizeProvider: () -> Pair<Int, Int>,
    private val listener: StreamListener
) {
    interface StreamListener {
        fun onWaitingForConnection()
        fun onStreamConnected(width: Int, height: Int, codecType: Int)
        fun onFirstFrameRendered()
        fun onBrightnessChanged(brightnessPercent: Int)
        fun onStreamDisconnected(reason: String?)
    }

    companion object {
        private const val TAG = "SideWireServer"
        const val PORT = 27183
        const val DISCOVERY_PORT = 27184
        private const val DISCOVERY_REQUEST = "SIDEWIRE_DISCOVER"
        private const val MAGIC_SIDE = 0x53494445 // "SIDE"
        private const val FRAME_TYPE_BRIGHTNESS = 16

        fun getLocalWiFiIPv4(): String? {
            return try {
                val interfaces = NetworkInterface.getNetworkInterfaces() ?: return null
                var fallback: String? = null
                for (ni in interfaces) {
                    if (!ni.isUp || ni.isLoopback) continue
                    for (addr in ni.inetAddresses) {
                        if (addr is Inet4Address && !addr.isLoopbackAddress) {
                            val ip = addr.hostAddress ?: continue
                            if (ni.name.startsWith("wlan") || ni.name.startsWith("eth")) {
                                return ip
                            }
                            if (fallback == null) fallback = ip
                        }
                    }
                }
                fallback
            } catch (_: Exception) {
                null
            }
        }
        private const val MAGIC_TOUC = 0x544F5543 // "TOUC"
        private const val MAGIC_KEYB = 0x4B455942 // "KEYB"
        private const val MAX_PAYLOAD_BYTES = 16 * 1024 * 1024
        private const val INITIAL_BUFFER_BYTES = 512 * 1024

        const val TOUCH_DOWN: Byte = 1
        const val TOUCH_DRAG: Byte = 2
        const val TOUCH_UP: Byte = 3
        const val TOUCH_RIGHT_CLICK: Byte = 4
        const val TOUCH_SCROLL: Byte = 5
        const val TOUCH_MOVE: Byte = 6
        const val TOUCH_ZOOM: Byte = 7

        const val KEY_TYPE_UNICODE: Byte = 1
        const val KEY_TYPE_SPECIAL: Byte = 2

        const val SPECIAL_BACKSPACE = 1
        const val SPECIAL_ENTER = 2
        const val SPECIAL_TAB = 3
        const val SPECIAL_ESCAPE = 4
        const val SPECIAL_LEFT = 5
        const val SPECIAL_RIGHT = 6
        const val SPECIAL_UP = 7
        const val SPECIAL_DOWN = 8
        const val SPECIAL_COPY = 9
        const val SPECIAL_PASTE = 10
        const val SPECIAL_UNDO = 11
        const val SPECIAL_SELECT_ALL = 12
    }

    private val running = AtomicBoolean(false)
    private var serverThread: Thread? = null
    private var discoveryThread: Thread? = null
    private val touchExecutor = Executors.newSingleThreadExecutor { r ->
        Thread(r, "SideWire-TouchOut").apply { isDaemon = true }
    }

    @Volatile
    private var serverSocket: ServerSocket? = null
    @Volatile
    private var discoverySocket: DatagramSocket? = null
    @Volatile
    private var activeClientSocket: Socket? = null
    @Volatile
    private var activeOutputStream: OutputStream? = null
    @Volatile
    private var activeDecoder: HardwareDecoder? = null

    fun start() {
        if (!running.compareAndSet(false, true)) return

        serverThread = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
            runServerLoop()
        }, "SideWire-TCPServer").apply {
            start()
        }

        discoveryThread = Thread({
            runDiscoveryLoop()
        }, "SideWire-UDPDiscovery").apply {
            isDaemon = true
            start()
        }
    }

    fun stop() {
        if (!running.compareAndSet(true, false)) return

        activeOutputStream = null
        closeQuietly(activeClientSocket)
        closeQuietly(serverSocket)
        try {
            discoverySocket?.close()
        } catch (_: Exception) {
        }
        discoverySocket = null
        activeDecoder?.release()
        activeDecoder = null

        serverThread?.interrupt()
        discoveryThread?.interrupt()
        try {
            serverThread?.join(500)
        } catch (_: InterruptedException) {
        }
        serverThread = null
        discoveryThread = null
        touchExecutor.shutdownNow()
    }

    fun onSurfaceDestroyed() {
        activeOutputStream = null
        closeQuietly(activeClientSocket)
        activeDecoder?.release()
        activeDecoder = null
    }

    /**
     * Sends a 16-byte touch/scroll event back to macOS on the active TCP socket.
     */
    fun sendTouchEvent(eventType: Byte, x: Float, y: Float) {
        val out = activeOutputStream ?: return
        val packet = ByteBuffer.allocate(16).order(ByteOrder.BIG_ENDIAN).apply {
            putInt(MAGIC_TOUC)
            put(eventType)
            put(0)
            put(0)
            put(0)
            putFloat(x)
            putFloat(y)
        }.array()

        touchExecutor.execute {
            try {
                out.write(packet)
                out.flush()
            } catch (_: Exception) {
                // Socket closed; read loop handles cleanup
            }
        }
    }

    /**
     * Sends a 16-byte keyboard packet ("KEYB") back to macOS on the active TCP socket.
     */
    fun sendUnicodeChar(codePoint: Int) {
        sendKeyPacket(KEY_TYPE_UNICODE, codePoint)
    }

    fun sendSpecialKey(specialKeyCode: Int) {
        sendKeyPacket(KEY_TYPE_SPECIAL, specialKeyCode)
    }

    private fun sendKeyPacket(keyType: Byte, code: Int) {
        val out = activeOutputStream ?: return
        val packet = ByteBuffer.allocate(16).order(ByteOrder.BIG_ENDIAN).apply {
            putInt(MAGIC_KEYB)
            put(keyType)
            put(0)
            put(0)
            put(0)
            putInt(code)
            putInt(0)
        }.array()

        touchExecutor.execute {
            try {
                out.write(packet)
                out.flush()
            } catch (_: Exception) {
            }
        }
    }

    private fun runDiscoveryLoop() {
        try {
            val socket = DatagramSocket(null).apply {
                reuseAddress = true
                bind(InetSocketAddress(DISCOVERY_PORT))
            }
            discoverySocket = socket
            val buf = ByteArray(256)
            Log.i(TAG, "UDP discovery listening on 0.0.0.0:$DISCOVERY_PORT")

            while (running.get()) {
                val packet = DatagramPacket(buf, buf.size)
                socket.receive(packet)
                val msg = String(packet.data, 0, packet.length, Charsets.UTF_8).trim()
                if (msg == DISCOVERY_REQUEST) {
                    val (w, h) = displaySizeProvider()
                    val model = Build.MODEL?.replace("|", "_") ?: "Android Tablet"
                    val reply = "SIDEWIRE_HERE|$model|$w|$h".toByteArray(Charsets.UTF_8)
                    val resp = DatagramPacket(reply, reply.size, packet.address, packet.port)
                    socket.send(resp)
                }
            }
        } catch (e: Exception) {
            if (running.get()) {
                Log.w(TAG, "UDP discovery stopped: ${e.message}")
            }
        } finally {
            try {
                discoverySocket?.close()
            } catch (_: Exception) {
            }
            discoverySocket = null
        }
    }

    private fun runServerLoop() {
        try {
            val server = ServerSocket()
            server.reuseAddress = true
            // Bind to 0.0.0.0 so both USB (adb forward -> 127.0.0.1) and Direct Wi-Fi connections work
            server.bind(InetSocketAddress(PORT))
            serverSocket = server
            Log.i(TAG, "Listening on 0.0.0.0:$PORT (USB + Wi-Fi)")

            while (running.get()) {
                listener.onWaitingForConnection()
                val client = try {
                    server.accept()
                } catch (e: Exception) {
                    if (!running.get()) break
                    Log.w(TAG, "Accept error: ${e.message}")
                    Thread.sleep(200)
                    continue
                }

                handleClient(client)
            }
        } catch (e: Exception) {
            if (running.get()) {
                Log.e(TAG, "Server fatal error", e)
                listener.onStreamDisconnected("Server error: ${e.message}")
            }
        } finally {
            closeQuietly(serverSocket)
            serverSocket = null
        }
    }

    private fun handleClient(client: Socket) {
        activeClientSocket = client
        var disconnectReason: String? = null

        try {
            client.tcpNoDelay = true
            client.receiveBufferSize = 1024 * 1024
            client.soTimeout = 0

            val input = DataInputStream(BufferedInputStream(client.getInputStream(), 256 * 1024))
            activeOutputStream = client.getOutputStream()

            // 1. Read 16-byte Handshake Header
            val magic = input.readInt()
            if (magic != MAGIC_SIDE) {
                throw IllegalStateException("Invalid handshake magic: 0x${magic.toString(16)}")
            }
            val width = input.readInt()
            val height = input.readInt()
            val codecType = input.readInt()

            if (width !in 320..8192 || height !in 240..8192) {
                throw IllegalStateException("Invalid resolution in handshake: ${width}x${height}")
            }
            if (codecType != HardwareDecoder.CODEC_H264 && codecType != HardwareDecoder.CODEC_HEVC) {
                throw IllegalStateException("Unsupported codec type: $codecType")
            }

            Log.i(TAG, "Handshake OK: ${width}x${height}, codec=$codecType")
            listener.onStreamConnected(width, height, codecType)

            val surface = waitForSurface(3000L)
                ?: throw IllegalStateException("SurfaceView not ready")

            val decoder = HardwareDecoder(
                surface = surface,
                width = width,
                height = height,
                codecType = codecType,
                onFirstFrameRendered = { listener.onFirstFrameRendered() }
            )
            decoder.start()
            activeDecoder = decoder

            // 2. Continuous Packet Framing Loop
            var payloadBuffer = ByteArray(INITIAL_BUFFER_BYTES)

            while (running.get() && !client.isClosed) {
                val frameType = input.readInt()
                val metaOrPts = input.readInt()
                val payloadSize = input.readInt()

                // Control packet: Hardware LCD brightness override (-1 = system default, 1..100 = percent)
                if (frameType == FRAME_TYPE_BRIGHTNESS) {
                    if (payloadSize > 0 && payloadSize <= MAX_PAYLOAD_BYTES) {
                        if (payloadSize > payloadBuffer.size) payloadBuffer = ByteArray(payloadSize)
                        input.readFully(payloadBuffer, 0, payloadSize)
                    }
                    listener.onBrightnessChanged(metaOrPts)
                    continue
                }

                val ptsMs = metaOrPts.toLong() and 0xFFFFFFFFL
                if (payloadSize <= 0 || payloadSize > MAX_PAYLOAD_BYTES) {
                    throw IllegalStateException("Invalid payload size: $payloadSize")
                }

                if (payloadSize > payloadBuffer.size) {
                    payloadBuffer = ByteArray(payloadSize)
                }

                input.readFully(payloadBuffer, 0, payloadSize)
                decoder.decodeFrame(payloadBuffer, payloadSize, frameType, ptsMs)
            }
        } catch (_: EOFException) {
            Log.i(TAG, "Mac sender disconnected (EOF)")
            disconnectReason = "Disconnected"
        } catch (e: Exception) {
            if (running.get()) {
                Log.w(TAG, "Stream session ended: ${e.message}")
                disconnectReason = e.message
            }
        } finally {
            activeOutputStream = null
            activeDecoder?.release()
            activeDecoder = null
            closeQuietly(client)
            activeClientSocket = null
            if (running.get()) {
                listener.onStreamDisconnected(disconnectReason)
            }
        }
    }

    private fun waitForSurface(timeoutMs: Long): Surface? {
        val deadline = System.currentTimeMillis() + timeoutMs
        while (running.get() && System.currentTimeMillis() < deadline) {
            val s = surfaceProvider()
            if (s != null && s.isValid) return s
            Thread.sleep(30)
        }
        return null
    }

    private fun closeQuietly(socket: Socket?) {
        try {
            socket?.close()
        } catch (_: Exception) {
        }
    }

    private fun closeQuietly(socket: ServerSocket?) {
        try {
            socket?.close()
        } catch (_: Exception) {
        }
    }
}
