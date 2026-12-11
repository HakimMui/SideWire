import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SwiftUI

enum SideWireState: Equatable {
    case waitingForDevice
    case deviceReady(ConnectedAndroidDevice)
    case connecting(String)
    case streaming(fps: Int, mbps: Double, resolution: String)
    case error(String)

    var statusText: String {
        switch self {
        case .waitingForDevice:
            return "Waiting for Huawei / Android Tablet"
        case .deviceReady(let device):
            return "Ready — \(device.model)"
        case .connecting(let msg):
            return msg
        case .streaming(let fps, let mbps, let res):
            return String(format: "Connected • %@ • %d FPS • %.1f Mbps", res, fps, mbps)
        case .error(let msg):
            return "Error: \(msg)"
        }
    }

    var isStreaming: Bool {
        if case .streaming = self { return true }
        return false
    }

    var isBusy: Bool {
        if case .connecting = self { return true }
        return false
    }
}

@MainActor
final class SideWireCoordinator: ObservableObject {
    @Published var state: SideWireState = .waitingForDevice
    @Published var connectedDevice: ConnectedAndroidDevice?
    @Published var useAutoTabletResolution: Bool = true
    @Published var isPortrait: Bool = false
    @Published var selectedPreset: DisplayPreset = DisplayPreset.presets[0]
    @Published var selectedCodec: VideoCodecOption = .hevc
    @Published var selectedBitrateMbps: Int = 35
    @Published var autoStartOnUSB: Bool = false
    @Published var tabletOnlyMode: Bool = false {
        didSet {
            applyTabletOnlyStateIfStreaming()
        }
    }
    @Published var touchEnabled: Bool = true
    @Published var hasAccessibilityPermission: Bool = TouchInputInjector.hasAccessibilityPermission
    @Published var colorWarmth: Double = UserDefaults.standard.double(forKey: "SideWire.ColorWarmth") {
        didSet {
            UserDefaults.standard.set(colorWarmth, forKey: "SideWire.ColorWarmth")
            warmthLock.withLock { currentWarmthValue = colorWarmth }
            refreshLiveWarmthFrame()
        }
    }
    @Published var lastError: String?

    private let adbBridge = ADBBridgeManager()
    private let virtualDisplay = VirtualDisplayManager()
    private let builtInDisplay = BuiltInDisplayController()
    private let touchInjector = TouchInputInjector()
    private let warmthProcessor = ColorWarmthProcessor()
    private let warmthLock = NSLock()
    private var currentWarmthValue: Double = UserDefaults.standard.double(forKey: "SideWire.ColorWarmth")
    private var lastRawPixelBuffer: CVPixelBuffer?
    private var lastRawPTS: CMTime = .zero
    private let previewRefreshQueue = DispatchQueue(label: "com.sidewire.warmth.refresh", qos: .userInteractive)
    private var captureEngine: ScreenCaptureEngine?
    private var encoder: VideoEncoder?
    private var streamClient: USBStreamClient?

    // Telemetry counters (updated on TCP queue, sampled every 1s on main thread)
    private let statsLock = NSLock()
    private var framesInWindow = 0
    private var bytesInWindow = 0
    private var statsTimer: Timer?
    private var activeResolutionLabel = ""

    var adbAvailable: Bool { adbBridge.adbPath != nil }

    init() {
        setupADBCallbacks()
        adbBridge.startWatching()

        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                await self?.stopExtend()
            }
        }
    }

    private func setupADBCallbacks() {
        adbBridge.onDeviceConnected = { [weak self] device in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectedDevice = device
                self.lastError = nil
                if !self.state.isStreaming && !self.state.isBusy {
                    self.state = .deviceReady(device)
                    if self.autoStartOnUSB {
                        await self.startExtend()
                    }
                }
            }
        }

        adbBridge.onDeviceDisconnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectedDevice = nil
                await self.stopExtend()
                self.state = .waitingForDevice
            }
        }

        adbBridge.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.lastError = msg
            }
        }
    }

    func resolvedTargetDisplay() -> (width: Int, height: Int, hiDPI: Bool) {
        let baseWidth: Int
        let baseHeight: Int
        let hiDPI: Bool

        if useAutoTabletResolution, let size = connectedDevice?.landscapeSize {
            baseWidth = size.width
            baseHeight = size.height
            hiDPI = true
        } else {
            baseWidth = selectedPreset.width
            baseHeight = selectedPreset.height
            hiDPI = selectedPreset.hiDPI
        }

        let finalW = isPortrait ? min(baseWidth, baseHeight) : max(baseWidth, baseHeight)
        let finalH = isPortrait ? max(baseWidth, baseHeight) : min(baseWidth, baseHeight)
        // Even alignment for VideoToolbox 4:2:0
        return (finalW & ~1, finalH & ~1, hiDPI)
    }

    func startExtend() async {
        guard !state.isStreaming && !state.isBusy else { return }
        guard let device = connectedDevice else {
            lastError = "Tidak ada tablet USB yang terdeteksi."
            return
        }

        lastError = nil
        state = .connecting("Menyiapkan ADB & meluncurkan Receiver…")

        let target = resolvedTargetDisplay()
        let width = target.width
        let height = target.height
        let hiDPI = target.hiDPI
        let codec = selectedCodec
        let bitrate = selectedBitrateMbps

        do {
            // 1. Setup ADB port forwarding and wake Android Receiver
            try await Task.detached(priority: .userInitiated) { [adbBridge] in
                try adbBridge.setupForwardAndLaunch(serial: device.serial, port: 27183)
            }.value

            // 2. Connect TCP client with short retry window while Android app boots ServerSocket
            state = .connecting("Menghubungkan ke SideWire Receiver…")
            let client = USBStreamClient()
            var connected = false
            var lastConnectError: Error?

            for _ in 0..<15 {
                do {
                    try client.connect(
                        host: "127.0.0.1",
                        port: 27183,
                        width: width,
                        height: height,
                        codec: codec
                    )
                    connected = true
                    break
                } catch {
                    lastConnectError = error
                    try await Task.sleep(nanoseconds: 250_000_000) // 250 ms
                }
            }

            guard connected else {
                throw lastConnectError ?? USBStreamClientError.connectionFailed(-1)
            }

            client.onBytesSent = { [weak self] byteCount, frameType in
                guard let self else { return }
                self.statsLock.lock()
                self.bytesInWindow += byteCount
                if frameType == .keyframe || frameType == .pFrame {
                    self.framesInWindow += 1
                }
                self.statsLock.unlock()
            }

            client.onDisconnect = { [weak self] reason in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.lastError = reason
                    await self.stopExtend()
                }
            }
            self.streamClient = client

            // 3. Create HiDPI Virtual Display
            state = .connecting("Membuat layar virtual \(width)×\(height)…")
            let displayID = try virtualDisplay.createDisplay(
                width: width,
                height: height,
                hiDPI: hiDPI,
                refreshRate: 60.0
            )

            // Wire full-duplex touch input from Android to virtual display CGEvents
            refreshAccessibilityStatus()
            if touchEnabled && !hasAccessibilityPermission {
                TouchInputInjector.requestAccessibilityPermission()
            }
            client.onTouchEvent = { [weak self, touchInjector] packet in
                guard let self, self.touchEnabled else { return }
                touchInjector.handle(packet, displayID: displayID)
            }
            client.onKeyEvent = { [weak self, touchInjector] packet in
                guard let self, self.touchEnabled else { return }
                touchInjector.handleKey(packet)
            }

            // 4. Initialize Hardware VideoToolbox Encoder
            let videoEncoder = try VideoEncoder(
                width: width,
                height: height,
                codec: codec,
                bitrateMbps: bitrate,
                fps: 60
            ) { [weak client] packet in
                client?.send(packet: packet)
            }
            self.encoder = videoEncoder

            // 5. Start ScreenCaptureKit stream on the virtual display
            let engine = ScreenCaptureEngine(
                onFrame: { [weak self, weak videoEncoder] pixelBuffer, pts in
                    guard let self, let videoEncoder else { return }
                    let warmth = self.warmthLock.withLock { () -> Double in
                        self.lastRawPixelBuffer = pixelBuffer
                        self.lastRawPTS = pts
                        return self.currentWarmthValue
                    }
                    let processed = self.warmthProcessor?.process(pixelBuffer, warmth: warmth) ?? pixelBuffer
                    videoEncoder.encode(pixelBuffer: processed, presentationTimeStamp: pts)
                },
                onError: { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.lastError = error.localizedDescription
                        await self.stopExtend()
                    }
                }
            )
            try await engine.start(displayID: displayID, width: width, height: height, fps: 60)
            self.captureEngine = engine

            // Force an initial keyframe so the tablet renders immediately
            videoEncoder.requestKeyFrame()

            if tabletOnlyMode {
                builtInDisplay.enableTabletOnly(virtualDisplayID: displayID)
            }

            activeResolutionLabel = "\(width)×\(height)\(hiDPI ? " HiDPI" : "")"
            state = .streaming(fps: 0, mbps: 0.0, resolution: activeResolutionLabel)
            startTelemetryTimer()
        } catch {
            lastError = error.localizedDescription
            await stopExtend()
            if let device = connectedDevice {
                state = .deviceReady(device)
            } else {
                state = .waitingForDevice
            }
        }
    }

    func stopExtend() async {
        stopTelemetryTimer()
        builtInDisplay.restoreBuiltInDisplay()

        if let engine = captureEngine {
            captureEngine = nil
            await engine.stop()
        }

        encoder?.invalidate()
        encoder = nil

        warmthLock.withLock {
            lastRawPixelBuffer = nil
            lastRawPTS = .zero
        }

        streamClient?.onDisconnect = nil
        streamClient?.onBytesSent = nil
        streamClient?.onTouchEvent = nil
        streamClient?.onKeyEvent = nil
        streamClient?.disconnect()
        streamClient = nil

        virtualDisplay.destroyDisplay()

        if let device = connectedDevice {
            state = .deviceReady(device)
        } else {
            state = .waitingForDevice
        }
    }

    func refreshAccessibilityStatus() {
        hasAccessibilityPermission = TouchInputInjector.hasAccessibilityPermission
    }

    func requestAccessibilityPermission() {
        TouchInputInjector.requestAccessibilityPermission()
        refreshAccessibilityStatus()
    }

    private func applyTabletOnlyStateIfStreaming() {
        guard state.isStreaming else { return }
        if tabletOnlyMode, let displayID = virtualDisplay.displayID {
            builtInDisplay.enableTabletOnly(virtualDisplayID: displayID)
        } else {
            builtInDisplay.restoreBuiltInDisplay()
        }
    }

    private func refreshLiveWarmthFrame() {
        guard state.isStreaming, let activeEncoder = encoder else { return }
        previewRefreshQueue.async { [weak self, weak activeEncoder] in
            guard let self, let activeEncoder else { return }
            let snapshot = self.warmthLock.withLock { () -> (CVPixelBuffer?, CMTime, Double) in
                (self.lastRawPixelBuffer, self.lastRawPTS, self.currentWarmthValue)
            }
            guard let rawBuffer = snapshot.0 else { return }
            let processed = self.warmthProcessor?.process(rawBuffer, warmth: snapshot.2) ?? rawBuffer
            let nextPTS = CMTimeAdd(snapshot.1, CMTime(value: 1, timescale: 1000))
            self.warmthLock.withLock { self.lastRawPTS = nextPTS }
            activeEncoder.encode(pixelBuffer: processed, presentationTimeStamp: nextPTS)
        }
    }

    private func startTelemetryTimer() {
        stopTelemetryTimer()
        statsLock.lock()
        framesInWindow = 0
        bytesInWindow = 0
        statsLock.unlock()

        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.isStreaming else { return }
                let (fps, bytes) = self.statsLock.withLock { () -> (Int, Int) in
                    let f = self.framesInWindow
                    let b = self.bytesInWindow
                    self.framesInWindow = 0
                    self.bytesInWindow = 0
                    return (f, b)
                }

                let mbps = (Double(bytes) * 8.0) / 1_000_000.0
                self.state = .streaming(fps: fps, mbps: mbps, resolution: self.activeResolutionLabel)
            }
        }
    }

    private func stopTelemetryTimer() {
        statsTimer?.invalidate()
        statsTimer = nil
    }
}
