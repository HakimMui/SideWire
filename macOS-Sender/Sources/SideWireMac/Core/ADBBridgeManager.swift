import Foundation

struct ConnectedAndroidDevice: Equatable {
    let serial: String
    let model: String
    let physicalWidth: Int?
    let physicalHeight: Int?

    var landscapeSize: (width: Int, height: Int)? {
        guard let w = physicalWidth, let h = physicalHeight, w > 0, h > 0 else { return nil }
        return w >= h ? (w, h) : (h, w)
    }
}

/// Watches USB-connected Android/Huawei tablets via `adb`, manages port forwarding,
/// and launches `com.sidewire.receiver/.MainActivity` automatically.
final class ADBBridgeManager {
    private let pollQueue = DispatchQueue(label: "com.sidewire.adb", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var currentDevice: ConnectedAndroidDevice?

    let adbPath: String?

    var onDeviceConnected: ((ConnectedAndroidDevice) -> Void)?
    var onDeviceDisconnected: (() -> Void)?
    var onLog: ((String) -> Void)?

    init() {
        self.adbPath = Self.locateADB()
    }

    func startWatching() {
        stopWatching()
        guard adbPath != nil else {
            onLog?("Binary `adb` tidak ditemukan. Install via `brew install android-platform-tools`.")
            return
        }

        let source = DispatchSource.makeTimerSource(queue: pollQueue)
        source.schedule(deadline: .now(), repeating: 1.5)
        source.setEventHandler { [weak self] in
            self?.pollDevices()
        }
        source.resume()
        self.timer = source
    }

    func stopWatching() {
        timer?.cancel()
        timer = nil
    }

    func setupForwardAndLaunch(serial: String, port: Int = 27183) throws {
        let forwardRes = runADB(["-s", serial, "forward", "tcp:\(port)", "tcp:\(port)"])
        guard forwardRes.exitCode == 0 else {
            throw NSError(
                domain: "ADBBridge",
                code: Int(forwardRes.exitCode),
                userInfo: [NSLocalizedDescriptionKey: "adb forward gagal: \(forwardRes.stderr)"]
            )
        }

        // Wake screen and bring SideWire Receiver to foreground
        _ = runADB(["-s", serial, "shell", "am", "start", "-n", "com.sidewire.receiver/.MainActivity"])
    }

    func removeForward(serial: String?, port: Int = 27183) {
        if let serial {
            _ = runADB(["-s", serial, "forward", "--remove", "tcp:\(port)"])
        } else {
            _ = runADB(["forward", "--remove", "tcp:\(port)"])
        }
    }

    /// Sets the tablet's real system hardware LCD backlight directly via ADB (`settings put system screen_brightness`).
    /// Pass percent < 0 to enable auto-brightness mode, or 1..100 for manual hardware backlight level (1..255).
    func setHardwareBrightness(serial: String, percent: Int) {
        pollQueue.async { [weak self] in
            guard let self else { return }
            if percent < 0 {
                _ = self.runADB(["-s", serial, "shell", "settings", "put", "system", "screen_brightness_mode", "1"])
            } else {
                let value = percent <= 1 ? 1 : max(1, min(255, Int(Double(percent) * 2.55)))
                _ = self.runADB(["-s", serial, "shell", "settings", "put", "system", "screen_brightness_mode", "0"])
                _ = self.runADB(["-s", serial, "shell", "settings", "put", "system", "screen_brightness", "\(value)"])
            }
        }
    }

    // MARK: - Internal Polling

    private func pollDevices() {
        let result = runADB(["devices"])
        guard result.exitCode == 0 else { return }

        let lines = result.stdout
            .components(separatedBy: .newlines)
            .dropFirst() // Skip "List of devices attached"
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let readySerial = lines.compactMap { line -> String? in
            let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
            guard parts.count >= 2, parts[1] == "device" else { return nil }
            return String(parts[0])
        }.first

        if let serial = readySerial {
            if currentDevice?.serial != serial {
                let model = queryDeviceModel(serial: serial)
                let size = queryPhysicalSize(serial: serial)
                let device = ConnectedAndroidDevice(
                    serial: serial,
                    model: model,
                    physicalWidth: size?.0,
                    physicalHeight: size?.1
                )
                currentDevice = device
                onDeviceConnected?(device)
            }
        } else if currentDevice != nil {
            currentDevice = nil
            onDeviceDisconnected?()
        }
    }

    private func queryDeviceModel(serial: String) -> String {
        let res = runADB(["-s", serial, "shell", "getprop", "ro.product.model"])
        let cleaned = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "Android Tablet" : cleaned
    }

    private func queryPhysicalSize(serial: String) -> (Int, Int)? {
        // Output example: "Physical size: 2560x1600" or "Physical size: 1600x2560"
        let res = runADB(["-s", serial, "shell", "wm", "size"])
        for line in res.stdout.components(separatedBy: .newlines) {
            guard line.contains("Physical size:") else { continue }
            let comps = line.components(separatedBy: ":").last?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .components(separatedBy: "x")
            if let comps, comps.count == 2, let w = Int(comps[0]), let h = Int(comps[1]) {
                return (w, h)
            }
        }
        return nil
    }

    private func runADB(_ arguments: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        guard let adbPath else { return (-1, "", "adb not found") }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: adbPath)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            process.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
    }

    static func locateADB() -> String? {
        let fm = FileManager.default
        var candidates: [String] = []

        if let bundled = Bundle.main.resourcePath {
            candidates.append((bundled as NSString).appendingPathComponent("adb"))
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            (NSHomeDirectory() as NSString).appendingPathComponent("Library/Android/sdk/platform-tools/adb")
        ])

        return candidates.first { fm.isExecutableFile(atPath: $0) }
    }

    deinit {
        stopWatching()
    }
}
