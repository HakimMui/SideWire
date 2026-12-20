import AppKit
import SwiftUI

@main
struct SideWireMacApp: App {
    @StateObject private var coordinator = SideWireCoordinator()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(coordinator: coordinator)
        } label: {
            Image(systemName: coordinator.state.isStreaming ? "display.2" : "display")
                .symbolRenderingMode(.hierarchical)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarContentView: View {
    @ObservedObject var coordinator: SideWireCoordinator

    private let bitrateOptions = [15, 25, 35]
    private let scaleOptions = [100, 125, 150, 175, 200]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                Image(systemName: coordinator.state.isStreaming ? "display.2" : "display")
                    .font(.title2)
                    .foregroundStyle(statusColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("SideWire")
                        .font(.headline)
                    Text(coordinator.state.statusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
            }

            if let error = coordinator.lastError {
                Text(error)
                    .font(.caption2)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            // Connection Mode (USB vs Direct Wi-Fi)
            Picker("Connection", selection: $coordinator.transport) {
                ForEach(ConnectionTransport.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .disabled(coordinator.state.isStreaming || coordinator.state.isBusy)

            if coordinator.transport == .wifi {
                VStack(alignment: .leading, spacing: 4) {
                    if let wf = coordinator.wifiDevice {
                        Text("Auto-detected: \(wf.model) (\(wf.ip))")
                            .font(.caption2)
                            .foregroundStyle(.green)
                    } else {
                        Text("Buka SideWire di tablet (Wi-Fi yang sama)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    TextField("IP Tablet manual (opsional, mis. 192.168.1.15)", text: $coordinator.manualWiFiIP)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                        .disabled(coordinator.state.isStreaming)
                }
            }

            // Primary Start / Stop button
            Button {
                Task {
                    if coordinator.state.isStreaming {
                        await coordinator.stopExtend()
                    } else {
                        await coordinator.startExtend()
                    }
                }
            } label: {
                HStack {
                    Spacer()
                    if coordinator.state.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .padding(.trailing, 4)
                    }
                    Text(coordinator.state.isStreaming ? "Stop Extend" : "Start Extend")
                        .fontWeight(.semibold)
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .tint(coordinator.state.isStreaming ? .red : .accentColor)
            .disabled(!coordinator.canStartExtend || coordinator.state.isBusy)

            Divider()

            // Display Settings
            VStack(alignment: .leading, spacing: 8) {
                Text("Display Settings")
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)

                Toggle("Auto-match tablet resolution (HiDPI)", isOn: $coordinator.useAutoTabletResolution)
                    .font(.caption)
                    .disabled(coordinator.state.isStreaming)

                if !coordinator.useAutoTabletResolution {
                    Picker("Resolution", selection: $coordinator.selectedPreset) {
                        ForEach(DisplayPreset.presets) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .font(.caption)
                    .disabled(coordinator.state.isStreaming)
                } else if coordinator.activeDetectedLandscapeSize != nil {
                    let t = coordinator.resolvedTargetDisplay()
                    Text("UI \(t.logicalWidth)×\(t.logicalHeight) \(t.hiDPI ? "HiDPI" : "1x") → Native \(t.streamWidth)×\(t.streamHeight)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("UI Scale (Native Resolution)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Picker("UI Scale", selection: $coordinator.uiScalePercent) {
                        ForEach(scaleOptions, id: \.self) { scale in
                            Text("\(scale)%").tag(scale)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(coordinator.state.isStreaming)
                }

                Picker("Orientation", selection: $coordinator.isPortrait) {
                    Text("Landscape").tag(false)
                    Text("Portrait").tag(true)
                }
                .pickerStyle(.segmented)
                .disabled(coordinator.state.isStreaming)

                Picker("Codec", selection: $coordinator.selectedCodec) {
                    ForEach(VideoCodecOption.allCases) { codec in
                        Text(codec.label).tag(codec)
                    }
                }
                .font(.caption)
                .disabled(coordinator.state.isStreaming)

                Picker("Bitrate", selection: $coordinator.selectedBitrateMbps) {
                    ForEach(bitrateOptions, id: \.self) { mbps in
                        Text("\(mbps) Mbps").tag(mbps)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(coordinator.state.isStreaming)

                Toggle("Auto-start when USB plugged in", isOn: $coordinator.autoStartOnUSB)
                    .font(.caption)

                Toggle("Tablet Only (Matikan layar MacBook)", isOn: $coordinator.tabletOnlyMode)
                    .font(.caption)

                Toggle("Touch input (Tap, Drag, 2-Finger Scroll)", isOn: $coordinator.touchEnabled)
                    .font(.caption)
                    .onChange(of: coordinator.touchEnabled) { enabled in
                        coordinator.refreshAccessibilityStatus()
                        if enabled && !coordinator.hasAccessibilityPermission {
                            coordinator.requestAccessibilityPermission()
                        }
                    }

                if coordinator.touchEnabled && !coordinator.hasAccessibilityPermission {
                    Button("Grant Accessibility Permission for Touch") {
                        coordinator.requestAccessibilityPermission()
                    }
                    .font(.caption2)
                    .buttonStyle(.link)
                }

                Divider()

                // Live Color Warmth / True Tone Match (works real-time while streaming)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Color Warmth (True Tone)")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((coordinator.colorWarmth * 100).rounded()))%")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Slider(value: $coordinator.colorWarmth, in: -0.2...1.0, step: 0.05)
                        .controlSize(.small)

                    HStack(spacing: 6) {
                        Button("Native") { coordinator.colorWarmth = 0.0 }
                        Button("Warm") { coordinator.colorWarmth = 0.35 }
                        Button("True Tone") { coordinator.colorWarmth = 0.65 }
                    }
                    .font(.caption2)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }

                // Live Tablet Hardware LCD Backlight Brightness
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Tablet Brightness (LCD)")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                        Spacer()
                        let pct = Int(coordinator.tabletBrightnessPercent.rounded())
                        Text(coordinator.tabletBrightnessAuto ? "Auto" : "\(pct)%")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }

                    Slider(value: $coordinator.tabletBrightnessPercent, in: 1...100, step: 1)
                        .controlSize(.small)

                    HStack(spacing: 6) {
                        Button("Auto") { coordinator.setTabletBrightnessAuto() }
                        Button("Min") { coordinator.tabletBrightnessPercent = 1 }
                        Button("50%") { coordinator.tabletBrightnessPercent = 50 }
                        Button("100%") { coordinator.tabletBrightnessPercent = 100 }
                    }
                    .font(.caption2)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
            }

            Divider()

            HStack {
                if !coordinator.adbAvailable {
                    Text("ADB not found")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                }
                Spacer()
                Button("Quit SideWire") {
                    Task {
                        await coordinator.stopExtend()
                        NSApplication.shared.terminate(nil)
                    }
                }
                .buttonStyle(.plain)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 310)
    }

    private var statusColor: Color {
        switch coordinator.state {
        case .streaming: return .green
        case .deviceReady: return .blue
        case .connecting: return .orange
        case .error: return .red
        case .waitingForDevice: return .secondary
        }
    }
}
