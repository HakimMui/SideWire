import AppKit
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import SwiftUI

enum ConnectionTransport: String, CaseIterable, Identifiable {
    case usb = "USB"
    case wifi = "Wi-Fi"

    var id: String { rawValue }
}

enum SideWireState: Equatable {
    case waitingForDevice
    case deviceReady(String)
    case connecting(String)
    case streaming(fps: Int, mbps: Double, resolution: String)
    case error(String)

    var statusText: String {
        switch self {
        case .waitingForDevice:
            return "Waiting for Huawei / Android Tablet"
        case .deviceReady(let label):
            return "Ready — \(label)"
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
    @Published var transport: ConnectionTransport = .usb {
        didSet {
            updateIdleState()
        }
    }
    @Published var connectedDevice: ConnectedAndroidDevice?
    @Published var wifiDevice: DiscoveredWiFiDevice?
    @Published var manualWiFiIP: String = UserDefaults.standard.string(forKey: "SideWire.ManualWiFiIP") ?? "" {
        didSet {
            UserDefaults.standard.set(manualWiFiIP, forKey: "SideWire.ManualWiFiIP")
            updateIdleState()
        }
    }
    @Published var useAutoTabletResolution: Bool = true
    @Published var isPortrait: Bool = false
    /// UI Scale percentage (100 = 1x native; 125/150/175/200 = crisp HiDPI 2x supersampled into native tablet resolution).
    @Published var uiScalePercent: Int = {
        let saved = UserDefaults.standard.integer(forKey: "SideWire.UIScalePercent")
        return [100, 125, 150, 175, 200].contains(saved) ? saved : 150
    }() {
        didSet {
            UserDefaults.standard.set(uiScalePercent, forKey: "SideWire.UIScalePercent")
        }
    }
    @Published var selectedPreset: DisplayPreset = DisplayPreset.presets[0]
    @Published var selectedCodec: VideoCodecOption = {
        let raw = UInt32(UserDefaults.standard.integer(forKey: "SideWire.Codec"))
        return VideoCodecOption(rawValue: raw) ?? .h264
    }() {
        didSet {
            UserDefaults.standard.set(Int(selectedCodec.rawValue), forKey: "SideWire.Codec")
        }
    }
    @Published var selectedBitrateMbps: Int = {
        let saved = UserDefaults.standard.integer(forKey: "SideWire.BitrateMbps")
        return [15, 25, 35].contains(saved) ? saved : 25
    }() {
        didSet {
            UserDefaults.standard.set(selectedBitrateMbps, forKey: "SideWire.BitrateMbps")
        }
    }
    @Published var autoStartOnUSB: Bool = UserDefaults.standard.bool(forKey: "SideWire.AutoStartUSB") {
        didSet {
            UserDefaults.standard.set(autoStartOnUSB, forKey: "SideWire.AutoStartUSB")
        }
    }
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
    /// Real hardware LCD backlight brightness on Android tablet (1..100 manual).
    @Published var tabletBrightnessPercent: Double = {
        let saved = UserDefaults.standard.double(forKey: "SideWire.TabletBrightness")
        return saved >= 1 ? saved : 60
    }() {
        didSet {
            tabletBrightnessAuto = false
            UserDefaults.standard.set(tabletBrightnessPercent, forKey: "SideWire.TabletBrightness")
            pushTabletBrightnessIfStreaming()
        }
    }
    @Published var tabletBrightnessAuto: Bool = false
    @Published var lastError: String?

    private let adbBridge = ADBBridgeManager()
    private let wifiDiscovery = WiFiDiscoveryManager()
    private let virtualDisplay = VirtualDisplayManager()
    private let builtInDisplay = BuiltInDisplayController()
    private let touchInjector = TouchInputInjector()
    private let brightnessKeys = BrightnessKeyInterceptor()
    private let brightnessOSD = BrightnessOSDController()
    private let dockWindowRefitter = DockWindowRefitter()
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

    var resolvedWiFiHost: String? {
        let trimmed = manualWiFiIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return wifiDevice?.ip
    }

    var canStartExtend: Bool {
        switch transport {
        case .usb:
            return connectedDevice != nil
        case .wifi:
            return resolvedWiFiHost != nil
        }
    }

    var activeDetectedLandscapeSize: (width: Int, height: Int)? {
        switch transport {
        case .usb:
            return connectedDevice?.landscapeSize
        case .wifi:
            return wifiDevice?.landscapeSize ?? connectedDevice?.landscapeSize
        }
    }

    init() {
        setupADBCallbacks()
        adbBridge.startWatching()
        setupWiFiDiscovery()
        wifiDiscovery.startWatching()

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

    private func setupWiFiDiscovery() {
        wifiDiscovery.onDeviceChanged = { [weak self] found in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.wifiDevice = found
                self.updateIdleState()
            }
        }
    }

    private func updateIdleState() {
        guard !state.isStreaming && !state.isBusy else { return }
        switch transport {
        case .usb:
            if let device = connectedDevice {
                state = .deviceReady("\(device.model) (USB)")
            } else {
                state = .waitingForDevice
            }
        case .wifi:
            if let wf = wifiDevice {
                state = .deviceReady("\(wf.model) (\(wf.ip))")
            } else if let host = resolvedWiFiHost {
                state = .deviceReady("Wi-Fi \(host)")
            } else {
                state = .waitingForDevice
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
                    self.updateIdleState()
                    if self.transport == .usb && self.autoStartOnUSB {
                        await self.startExtend()
                    }
                }
            }
        }

        adbBridge.onDeviceDisconnected = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.connectedDevice = nil
                if self.transport == .usb {
                    await self.stopExtend()
                }
                self.updateIdleState()
            }
        }

        adbBridge.onLog = { [weak self] msg in
            Task { @MainActor [weak self] in
                self?.lastError = msg
            }
        }
    }

    func resolvedTargetDisplay() -> (streamWidth: Int, streamHeight: Int, backingWidth: Int, backingHeight: Int, logicalWidth: Int, logicalHeight: Int, hiDPI: Bool) {
        let baseWidth: Int
        let baseHeight: Int

        if useAutoTabletResolution, let size = activeDetectedLandscapeSize {
            baseWidth = size.width
            baseHeight = size.height
        } else {
            baseWidth = selectedPreset.width
            baseHeight = selectedPreset.height
        }

        let streamW = (isPortrait ? min(baseWidth, baseHeight) : max(baseWidth, baseHeight)) & ~1
        let streamH = (isPortrait ? max(baseWidth, baseHeight) : min(baseWidth, baseHeight)) & ~1

        if uiScalePercent <= 100 {
            return (streamW, streamH, streamW, streamH, streamW, streamH, false)
        }

        let scale = Double(uiScalePercent) / 100.0
        let logicalW = max(640, Int((Double(streamW) / scale).rounded()) & ~1)
        let logicalH = max(360, Int((Double(streamH) / scale).rounded()) & ~1)
        // 2x Retina backing store supersampled cleanly by ScreenCaptureKit down to native streamW x streamH
        return (streamW, streamH, logicalW * 2, logicalH * 2, logicalW, logicalH, true)
    }

    func startExtend() async {
        guard !state.isStreaming && !state.isBusy else { return }

        let targetHost: String
        switch transport {
        case .usb:
            guard connectedDevice != nil else {
                lastError = "Tidak ada tablet USB yang terdeteksi."
                return
            }
            targetHost = "127.0.0.1"
        case .wifi:
            guard let host = resolvedWiFiHost else {
                lastError = "Tablet Wi-Fi belum ditemukan. Buka aplikasi SideWire di tablet atau masukkan IP-nya."
                return
            }
            targetHost = host
        }

        lastError = nil
        let target = resolvedTargetDisplay()
        let width = target.streamWidth
        let height = target.streamHeight
        let backingWidth = target.backingWidth
        let backingHeight = target.backingHeight
        let hiDPI = target.hiDPI
        let codec = selectedCodec
        let bitrate = selectedBitrateMbps

        do {
            // 1. If USB mode, setup ADB port forwarding and wake Android Receiver
            if transport == .usb, let device = connectedDevice {
                state = .connecting("Menyiapkan ADB & meluncurkan Receiver…")
                try await Task.detached(priority: .userInitiated) { [adbBridge] in
                    try adbBridge.setupForwardAndLaunch(serial: device.serial, port: 27183)
                }.value
            }

            // 2. Connect TCP client off the MainActor so Wi-Fi timeouts never freeze the menu bar UI
            state = .connecting("Menghubungkan ke SideWire Receiver (\(targetHost))…")
            let client = USBStreamClient()
            var connected = false
            var lastConnectError: Error?

            let maxAttempts = (transport == .usb) ? 12 : 2
            let timeoutMs: Int32 = (transport == .usb) ? 800 : 2000

            for _ in 0..<maxAttempts {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try client.connect(
                            host: targetHost,
                            port: 27183,
                            width: width,
                            height: height,
                            codec: codec,
                            timeoutMs: timeoutMs
                        )
                    }.value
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

            // 3. Create Virtual Display (2x Retina backing store for crisp fractional HiDPI scaling)
            state = .connecting("Membuat layar virtual \(target.logicalWidth)×\(target.logicalHeight) (\(uiScalePercent)%)…")
            let displayID = try virtualDisplay.createDisplay(
                width: backingWidth,
                height: backingHeight,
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

            // Sync saved hardware LCD brightness to the tablet immediately (without popping OSD on connect)
            pushTabletBrightnessIfStreaming(forceClient: client, showOSD: false)

            // Intercept Mac keyboard Brightness Down/Up keys when cursor is on the tablet display
            brightnessKeys.start(displayID: displayID) { [weak self] delta in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let next = min(max(self.tabletBrightnessPercent + Double(delta), 1), 100)
                    self.tabletBrightnessPercent = next
                }
            }

            // Auto-refit maximized windows across monitors whenever Dock moves to/from SideWire
            dockWindowRefitter.start()

            activeResolutionLabel = "\(width)×\(height) @\(uiScalePercent)%"
            state = .streaming(fps: 0, mbps: 0.0, resolution: activeResolutionLabel)
            startTelemetryTimer()
        } catch {
            lastError = error.localizedDescription
            await stopExtend()
            updateIdleState()
        }
    }

    func stopExtend() async {
        stopTelemetryTimer()
        brightnessKeys.stop()
        brightnessOSD.hideImmediately()
        dockWindowRefitter.stop()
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

        state = .waitingForDevice
        updateIdleState()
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

    func setTabletBrightnessAuto() {
        tabletBrightnessAuto = true
        let client = state.isStreaming ? streamClient : nil
        client?.sendBrightness(percent: -1)
        if let serial = connectedDevice?.serial {
            adbBridge.setHardwareBrightness(serial: serial, percent: -1)
        }
        if state.isStreaming {
            brightnessOSD.show(percent: 50, isAuto: true, onDisplayID: virtualDisplay.displayID)
        }
    }

    private func pushTabletBrightnessIfStreaming(forceClient: USBStreamClient? = nil, showOSD: Bool = true) {
        let clamped = max(1, min(100, Int(tabletBrightnessPercent.rounded())))
        let targetPercent = tabletBrightnessAuto ? -1 : clamped

        // 1. Over TCP (works on both USB and Wi-Fi via Android WindowManager.screenBrightness)
        let client = forceClient ?? (state.isStreaming ? streamClient : nil)
        client?.sendBrightness(percent: targetPercent)

        // 2. Over ADB when USB is connected (directly drives Huawei system hardware LCD backlight)
        if let serial = connectedDevice?.serial {
            adbBridge.setHardwareBrightness(serial: serial, percent: targetPercent)
        }

        if showOSD && state.isStreaming {
            brightnessOSD.show(percent: clamped, isAuto: tabletBrightnessAuto, onDisplayID: virtualDisplay.displayID)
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
