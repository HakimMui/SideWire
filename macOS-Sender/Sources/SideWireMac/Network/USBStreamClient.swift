import Darwin
import Foundation

enum USBStreamClientError: LocalizedError {
    case socketCreationFailed
    case invalidHost(String)
    case connectionTimedOut(String)
    case connectionFailed(Int32)
    case handshakeFailed

    var errorDescription: String? {
        switch self {
        case .socketCreationFailed:
            return "Gagal membuat TCP socket."
        case .invalidHost(let host):
            return "Alamat IP tidak valid: \(host)"
        case .connectionTimedOut(let host):
            return "Timeout menghubungkan ke \(host):27183. Pastikan SideWire terbuka di tablet dan berada di Wi-Fi/Hotspot yang sama."
        case .connectionFailed(let code):
            return "Gagal terhubung ke Android Receiver (errno: \(code))."
        case .handshakeFailed:
            return "Gagal mengirim 16-byte handshake ke Android Receiver."
        }
    }
}

/// Full-duplex low-latency POSIX TCP socket client:
/// - Non-blocking connect with explicit timeout (never freezes UI on unreachable Wi-Fi IPs)
/// - Sends binary SideWire video frames over USB (`127.0.0.1:27183`) or Direct Wi-Fi (`<tabletIP>:27183`)
/// - Receives 16-byte touch ("TOUC") and keyboard ("KEYB") packets back from Android
final class USBStreamClient {
    private let sendQueue = DispatchQueue(label: "com.sidewire.tcp.send", qos: .userInteractive)
    private let recvQueue = DispatchQueue(label: "com.sidewire.tcp.recv", qos: .userInteractive)
    private let fdLock = NSLock()
    private var socketFD: Int32 = -1
    private var isConnected = false

    var onDisconnect: ((String) -> Void)?
    var onBytesSent: ((Int, PacketFrameType) -> Void)?
    var onTouchEvent: ((TouchEventPacket) -> Void)?
    var onKeyEvent: ((KeyEventPacket) -> Void)?

    func connect(
        host: String = "127.0.0.1",
        port: UInt16 = 27183,
        width: Int,
        height: Int,
        codec: VideoCodecOption,
        timeoutMs: Int32 = 2000
    ) throws {
        disconnect()

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else {
            throw USBStreamClientError.socketCreationFailed
        }

        var yes: Int32 = 1
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var sendBufSize: Int32 = 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBufSize, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        let validIP = inet_pton(AF_INET, host, &addr.sin_addr)
        guard validIP == 1 else {
            Darwin.close(fd)
            throw USBStreamClientError.invalidHost(host)
        }

        // Perform non-blocking connect with poll() timeout so unreachable Wi-Fi IPs never hang for 75s
        let origFlags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, origFlags | O_NONBLOCK)

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if connectResult < 0 {
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let pollRes = Darwin.poll(&pfd, 1, timeoutMs)
                if pollRes == 0 {
                    Darwin.close(fd)
                    throw USBStreamClientError.connectionTimedOut(host)
                } else if pollRes < 0 {
                    let err = errno
                    Darwin.close(fd)
                    throw USBStreamClientError.connectionFailed(err)
                }

                var soError: Int32 = 0
                var soLen = socklen_t(MemoryLayout<Int32>.size)
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &soLen)
                if soError != 0 {
                    Darwin.close(fd)
                    throw USBStreamClientError.connectionFailed(soError)
                }
            } else {
                let err = errno
                Darwin.close(fd)
                throw USBStreamClientError.connectionFailed(err)
            }
        }

        // Restore blocking mode + apply send timeout so stalled Wi-Fi links fail fast instead of deadlocking
        _ = fcntl(fd, F_SETFL, origFlags)
        var sendTimeout = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &sendTimeout, socklen_t(MemoryLayout<timeval>.size))

        // Send 16-byte Handshake Header: "SIDE" + Width + Height + Codec (Big-Endian)
        var handshake = Data(capacity: 16)
        handshake.append(contentsOf: [0x53, 0x49, 0x44, 0x45]) // "SIDE"
        handshake.appendBigEndian(UInt32(width))
        handshake.appendBigEndian(UInt32(height))
        handshake.appendBigEndian(codec.rawValue)

        guard writeAll(fd: fd, data: handshake) else {
            Darwin.close(fd)
            throw USBStreamClientError.handshakeFailed
        }

        fdLock.withLock {
            self.socketFD = fd
            self.isConnected = true
        }

        startTouchReadLoop(fd: fd)
    }

    private func startTouchReadLoop(fd: Int32) {
        recvQueue.async { [weak self] in
            var buffer = [UInt8](repeating: 0, count: 16)
            while true {
                var offset = 0
                while offset < 16 {
                    let n = buffer.withUnsafeMutableBytes { ptr in
                        Darwin.recv(fd, ptr.baseAddress!.advanced(by: offset), 16 - offset, 0)
                    }
                    if n > 0 {
                        offset += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        return
                    }
                }

                // Dispatch "TOUC" (0x54 0x4F 0x55 0x43) or "KEYB" (0x4B 0x45 0x59 0x42)
                if buffer[0] == 0x54, buffer[1] == 0x4F, buffer[2] == 0x55, buffer[3] == 0x43,
                   let kind = TouchEventKind(rawValue: buffer[4]) {
                    let xBits = (UInt32(buffer[8]) << 24) | (UInt32(buffer[9]) << 16) | (UInt32(buffer[10]) << 8) | UInt32(buffer[11])
                    let yBits = (UInt32(buffer[12]) << 24) | (UInt32(buffer[13]) << 16) | (UInt32(buffer[14]) << 8) | UInt32(buffer[15])
                    let packet = TouchEventPacket(
                        kind: kind,
                        x: Float(bitPattern: xBits),
                        y: Float(bitPattern: yBits)
                    )
                    self?.onTouchEvent?(packet)
                } else if buffer[0] == 0x4B, buffer[1] == 0x45, buffer[2] == 0x59, buffer[3] == 0x42 {
                    let keyType = buffer[4]
                    let code = (UInt32(buffer[8]) << 24) | (UInt32(buffer[9]) << 16) | (UInt32(buffer[10]) << 8) | UInt32(buffer[11])
                    if keyType == 1 {
                        self?.onKeyEvent?(.unicode(code))
                    } else if keyType == 2 {
                        self?.onKeyEvent?(.special(code))
                    }
                }
            }
        }
    }

    /// Sends a 12-byte control packet (frameType = 16) to adjust the Android tablet's real hardware LCD backlight.
    /// Pass -1 to restore system brightness, or 1..100 for hardware backlight percentage.
    func sendBrightness(percent: Int) {
        sendQueue.async { [weak self] in
            guard let self else { return }
            let fd = self.fdLock.withLock { self.isConnected ? self.socketFD : -1 }
            guard fd >= 0 else { return }

            let clamped = percent < 0 ? Int32(-1) : Int32(min(max(percent, 1), 100))
            var header = Data(capacity: 12)
            header.appendBigEndian(UInt32(16)) // FRAME_TYPE_BRIGHTNESS
            header.appendBigEndian(UInt32(bitPattern: clamped))
            header.appendBigEndian(UInt32(0))  // payloadSize = 0

            _ = self.writeAll(fd: fd, data: header)
        }
    }

    func send(packet: EncodedPacket) {
        // Never drop P-frames on a stateful inter-frame stream
        sendQueue.async { [weak self] in
            guard let self else { return }
            let fd = self.fdLock.withLock { self.isConnected ? self.socketFD : -1 }
            guard fd >= 0 else { return }

            var header = Data(capacity: 12)
            header.appendBigEndian(packet.frameType.rawValue)
            header.appendBigEndian(packet.ptsMs)
            header.appendBigEndian(UInt32(packet.annexBData.count))

            let okHeader = self.writeAll(fd: fd, data: header)
            let okBody = okHeader && self.writeAll(fd: fd, data: packet.annexBData)

            if okBody {
                self.onBytesSent?(12 + packet.annexBData.count, packet.frameType)
            } else {
                let err = errno
                self.disconnect()
                self.onDisconnect?("Koneksi TCP terputus (errno: \(err))")
            }
        }
    }

    func disconnect() {
        // Immediately shutdown + close FD without waiting on sendQueue.sync so UI never deadlocks
        let fdToClose = fdLock.withLock { () -> Int32 in
            isConnected = false
            let fd = socketFD
            socketFD = -1
            return fd
        }
        if fdToClose >= 0 {
            Darwin.shutdown(fdToClose, SHUT_RDWR)
            Darwin.close(fdToClose)
        }
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        return data.withUnsafeBytes { rawBuffer -> Bool in
            guard let basePtr = rawBuffer.baseAddress else { return true }
            var totalSent = 0
            let count = rawBuffer.count

            while totalSent < count {
                let sent = Darwin.send(fd, basePtr.advanced(by: totalSent), count - totalSent, 0)
                if sent > 0 {
                    totalSent += sent
                } else if sent < 0 && errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    deinit {
        disconnect()
    }
}

private extension Data {
    mutating func appendBigEndian(_ value: UInt32) {
        var big = value.bigEndian
        Swift.withUnsafeBytes(of: &big) { bytes in
            append(contentsOf: bytes)
        }
    }
}
