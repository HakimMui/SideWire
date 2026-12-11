import Darwin
import Foundation

enum USBStreamClientError: LocalizedError {
    case socketCreationFailed
    case connectionFailed(Int32)
    case handshakeFailed

    var errorDescription: String? {
        switch self {
        case .socketCreationFailed:
            return "Gagal membuat TCP socket."
        case .connectionFailed(let code):
            return "Gagal terhubung ke Android Receiver di 127.0.0.1:27183 (errno: \(code))."
        case .handshakeFailed:
            return "Gagal mengirim 16-byte handshake ke Android Receiver."
        }
    }
}

/// Full-duplex low-latency POSIX TCP socket client:
/// - Sends binary SideWire video frames over `adb forward` (127.0.0.1:27183)
/// - Receives 16-byte touch/scroll packets ("TOUC") back from Android
final class USBStreamClient {
    private let sendQueue = DispatchQueue(label: "com.sidewire.tcp.send", qos: .userInteractive)
    private let recvQueue = DispatchQueue(label: "com.sidewire.tcp.recv", qos: .userInteractive)
    private var socketFD: Int32 = -1
    private var isConnected = false
    private let pendingLock = NSLock()
    private var pendingPFrames = 0
    private let maxPendingPFrames = 2

    var onDisconnect: ((String) -> Void)?
    var onBytesSent: ((Int, PacketFrameType) -> Void)?
    var onTouchEvent: ((TouchEventPacket) -> Void)?
    var onKeyEvent: ((KeyEventPacket) -> Void)?

    func connect(
        host: String = "127.0.0.1",
        port: UInt16 = 27183,
        width: Int,
        height: Int,
        codec: VideoCodecOption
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
        inet_pton(AF_INET, host, &addr.sin_addr)

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        guard connectResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw USBStreamClientError.connectionFailed(err)
        }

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

        sendQueue.sync {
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

    func send(packet: EncodedPacket) {
        // Never drop P-frames on a stateful inter-frame stream (dropping one corrupts all subsequent P-frames until the next IDR)
        sendQueue.async { [weak self] in
            guard let self else { return }
            guard self.isConnected, self.socketFD >= 0 else { return }

            var header = Data(capacity: 12)
            header.appendBigEndian(packet.frameType.rawValue)
            header.appendBigEndian(packet.ptsMs)
            header.appendBigEndian(UInt32(packet.annexBData.count))

            let okHeader = self.writeAll(fd: self.socketFD, data: header)
            let okBody = okHeader && self.writeAll(fd: self.socketFD, data: packet.annexBData)

            if okBody {
                self.onBytesSent?(12 + packet.annexBData.count, packet.frameType)
            } else {
                let err = errno
                self.closeOnQueue()
                self.onDisconnect?("Koneksi TCP terputus (errno: \(err))")
            }
        }
    }

    func disconnect() {
        sendQueue.sync {
            self.closeOnQueue()
        }
    }

    private func closeOnQueue() {
        isConnected = false
        if socketFD >= 0 {
            Darwin.shutdown(socketFD, SHUT_RDWR)
            Darwin.close(socketFD)
            socketFD = -1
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
