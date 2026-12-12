import Darwin
import Foundation

struct DiscoveredWiFiDevice: Equatable {
    let ip: String
    let model: String
    let physicalWidth: Int?
    let physicalHeight: Int?

    var landscapeSize: (width: Int, height: Int)? {
        guard let w = physicalWidth, let h = physicalHeight, w > 0, h > 0 else { return nil }
        return w >= h ? (w, h) : (h, w)
    }
}

/// Discovers SideWire Android Receivers on the local Wi-Fi network via UDP broadcast on port 27184.
final class WiFiDiscoveryManager {
    private let queue = DispatchQueue(label: "com.sidewire.wifi.discovery", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var currentDevice: DiscoveredWiFiDevice?
    private var missedPolls = 0

    var onDeviceChanged: ((DiscoveredWiFiDevice?) -> Void)?

    func startWatching() {
        stopWatching()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now(), repeating: 2.0)
        source.setEventHandler { [weak self] in
            self?.probeOnce()
        }
        source.resume()
        self.timer = source
    }

    func stopWatching() {
        timer?.cancel()
        timer = nil
    }

    private func probeOnce() {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }

        var broadcastEnable: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcastEnable, socklen_t(MemoryLayout<Int32>.size))

        var timeout = timeval(tv_sec: 0, tv_usec: 600_000) // 600 ms receive window
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        var destAddr = sockaddr_in()
        destAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destAddr.sin_family = sa_family_t(AF_INET)
        destAddr.sin_port = UInt16(27184).bigEndian
        destAddr.sin_addr.s_addr = INADDR_BROADCAST

        let payload = Array("SIDEWIRE_DISCOVER".utf8)
        _ = withUnsafePointer(to: &destAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.sendto(fd, payload, payload.count, 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        var recvBuf = [UInt8](repeating: 0, count: 256)
        var senderAddr = sockaddr_in()
        var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)

        let bytesRead = withUnsafeMutablePointer(to: &senderAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.recvfrom(fd, &recvBuf, recvBuf.count, 0, sockPtr, &senderLen)
            }
        }

        if bytesRead > 0, let text = String(bytes: recvBuf[0..<bytesRead], encoding: .utf8) {
            let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: "|")
            if parts.count >= 2 && parts[0] == "SIDEWIRE_HERE" {
                var ipChars = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var addrCopy = senderAddr.sin_addr
                inet_ntop(AF_INET, &addrCopy, &ipChars, socklen_t(INET_ADDRSTRLEN))
                let ip = String(cString: ipChars)

                let model = parts[1].isEmpty ? "Android Tablet" : parts[1]
                let w = parts.count >= 3 ? Int(parts[2]) : nil
                let h = parts.count >= 4 ? Int(parts[3]) : nil

                let found = DiscoveredWiFiDevice(ip: ip, model: model, physicalWidth: w, physicalHeight: h)
                missedPolls = 0
                if found != currentDevice {
                    currentDevice = found
                    onDeviceChanged?(found)
                }
                return
            }
        }

        missedPolls += 1
        if missedPolls >= 3 && currentDevice != nil {
            currentDevice = nil
            onDeviceChanged?(nil)
        }
    }

    deinit {
        stopWatching()
    }
}
