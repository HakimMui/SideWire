import AppKit
import CoreGraphics
import SwiftUI

/// Floating macOS-style translucent pill HUD shown at the top-right of the SideWire display
/// whenever the tablet's real hardware LCD brightness is adjusted via F1/F2 or the Menu Bar slider.
@MainActor
final class BrightnessOSDController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<BrightnessOSDView>?
    private var hideTimer: Timer?

    func show(percent: Int, isAuto: Bool, onDisplayID displayID: CGDirectDisplayID?) {
        let model = BrightnessOSDView(percent: percent, isAuto: isAuto)

        if panel == nil {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 292, height: 74),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .statusBar
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle, .fullScreenAuxiliary]

            let host = NSHostingView(rootView: model)
            host.frame = NSRect(x: 0, y: 0, width: 292, height: 74)
            p.contentView = host

            self.panel = p
            self.hostingView = host
        } else {
            hostingView?.rootView = model
        }

        guard let panel else { return }
        positionPanel(panel, onDisplayID: displayID)

        hideTimer?.invalidate()
        panel.alphaValue = 1.0
        panel.orderFrontRegardless()

        hideTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.fadeOut()
            }
        }
    }

    func hideImmediately() {
        hideTimer?.invalidate()
        hideTimer = nil
        panel?.orderOut(nil)
    }

    private func fadeOut() {
        guard let panel else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            panel.animator().alphaValue = 0.0
        } completionHandler: {
            Task { @MainActor in
                if panel.alphaValue <= 0.01 {
                    panel.orderOut(nil)
                }
            }
        }
    }

    private func positionPanel(_ panel: NSPanel, onDisplayID displayID: CGDirectDisplayID?) {
        let targetScreen: NSScreen? = {
            if let displayID {
                return NSScreen.screens.first { screen in
                    let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
                    return num == displayID
                }
            }
            return NSScreen.main
        }() ?? NSScreen.main

        guard let screen = targetScreen else { return }
        let vf = screen.visibleFrame
        let marginRight: CGFloat = 18
        let marginTop: CGFloat = 14
        let x = vf.maxX - panel.frame.width - marginRight
        let y = vf.maxY - panel.frame.height - marginTop
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

private struct BrightnessOSDView: View {
    let percent: Int
    let isAuto: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("SideWire Tablet")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)

                Text(isAuto ? "Auto" : "\(percent)%")
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(.white.opacity(0.22)))

                Spacer()
            }

            HStack(spacing: 10) {
                Image(systemName: "sun.min.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.85))

                VStack(spacing: 4) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(.white.opacity(0.22))
                                .frame(height: 5)
                            Capsule()
                                .fill(.white.opacity(0.92))
                                .frame(
                                    width: max(5, geo.size.width * CGFloat(isAuto ? 0.5 : Double(percent) / 100.0)),
                                    height: 5
                                )
                        }
                    }
                    .frame(height: 5)

                    HStack(spacing: 0) {
                        ForEach(0..<16, id: \.self) { _ in
                            Circle()
                                .fill(.white.opacity(0.32))
                                .frame(width: 2, height: 2)
                            Spacer(minLength: 0)
                        }
                    }
                }

                Image(systemName: "sun.max.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.9))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .frame(width: 292, height: 74)
        .background(
            VisualEffectPillBackground()
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(.white.opacity(0.22), lineWidth: 1)
        )
    }
}

private struct VisualEffectPillBackground: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}
