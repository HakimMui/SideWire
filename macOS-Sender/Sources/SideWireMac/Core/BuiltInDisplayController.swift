import AppKit
import CoreGraphics
import Darwin
import Foundation

/// Controls MacBook's built-in display backlight, Main Display assignment, and cursor confinement
/// for "Tablet Only" mode. Always restores the built-in display brightness on disable/disconnect/exit.
final class BuiltInDisplayController {
    private typealias GetBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias SetBrightnessFn = @convention(c) (CGDirectDisplayID, Float) -> Int32

    private let handle: UnsafeMutableRawPointer?
    private let getBrightnessFn: GetBrightnessFn?
    private let setBrightnessFn: SetBrightnessFn?

    private var savedBuiltInID: CGDirectDisplayID?
    private var savedBrightness: Float?
    private var isActive = false

    // Cursor confinement monitor to prevent cursor from wandering onto the darkened MacBook screen
    private var cursorMonitor: Any?
    private var confinedDisplayID: CGDirectDisplayID?

    init() {
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        let h = dlopen(path, RTLD_LAZY)
        self.handle = h
        if let h {
            if let symGet = dlsym(h, "DisplayServicesGetBrightness") {
                self.getBrightnessFn = unsafeBitCast(symGet, to: GetBrightnessFn.self)
            } else {
                self.getBrightnessFn = nil
            }
            if let symSet = dlsym(h, "DisplayServicesSetBrightness") {
                self.setBrightnessFn = unsafeBitCast(symSet, to: SetBrightnessFn.self)
            } else {
                self.setBrightnessFn = nil
            }
        } else {
            self.getBrightnessFn = nil
            self.setBrightnessFn = nil
        }
    }

    var isSupported: Bool {
        getBrightnessFn != nil && setBrightnessFn != nil && findBuiltInDisplayID() != nil
    }

    func enableTabletOnly(virtualDisplayID: CGDirectDisplayID) {
        guard !isActive else { return }
        guard let builtInID = findBuiltInDisplayID() else { return }

        // 1. Save current built-in brightness (default to 0.5 if already near 0 so restore is always visible)
        var currentBrightness: Float = 0.5
        if let getFn = getBrightnessFn, getFn(builtInID, &currentBrightness) == 0 {
            savedBrightness = currentBrightness > 0.05 ? currentBrightness : 0.5
        } else {
            savedBrightness = 0.5
        }
        savedBuiltInID = builtInID
        isActive = true

        // 2. Make virtual display the Main Display (origin 0,0) so Menu Bar & Dock move to the tablet
        setMainDisplay(virtualDisplayID: virtualDisplayID, builtInID: builtInID)

        // 3. Turn off MacBook built-in backlight (0.0 = completely off on Apple Silicon)
        _ = setBrightnessFn?(builtInID, 0.0)

        // 4. Move cursor to the center of the tablet display and keep it confined there
        let bounds = CGDisplayBounds(virtualDisplayID)
        if bounds.width > 0 && bounds.height > 0 {
            CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
        }
        startCursorConfinement(displayID: virtualDisplayID)
    }

    func restoreBuiltInDisplay() {
        stopCursorConfinement()

        guard isActive else { return }
        isActive = false

        let builtInID = savedBuiltInID ?? findBuiltInDisplayID()
        let targetBrightness = savedBrightness ?? 0.5

        if let builtInID {
            _ = setBrightnessFn?(builtInID, targetBrightness)
        }

        savedBuiltInID = nil
        savedBrightness = nil
    }

    // MARK: - Helpers

    private func findBuiltInDisplayID() -> CGDirectDisplayID? {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        guard displayCount > 0 else { return nil }

        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displays, &displayCount)
        return displays.first { CGDisplayIsBuiltin($0) != 0 }
    }

    private func setMainDisplay(virtualDisplayID: CGDirectDisplayID, builtInID: CGDirectDisplayID) {
        let virtualBounds = CGDisplayBounds(virtualDisplayID)
        let offsetX = Int32(max(virtualBounds.width, 1000))

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else { return }

        // Display at (0, 0) becomes the macOS Main Display (Menu Bar + Dock)
        CGConfigureDisplayOrigin(cfg, virtualDisplayID, 0, 0)
        CGConfigureDisplayOrigin(cfg, builtInID, offsetX, 0)
        CGCompleteDisplayConfiguration(cfg, .forSession)
    }

    private func startCursorConfinement(displayID: CGDirectDisplayID) {
        stopCursorConfinement()
        confinedDisplayID = displayID

        cursorMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        ) { [weak self] _ in
            guard let self, let targetID = self.confinedDisplayID else { return }
            let bounds = CGDisplayBounds(targetID)
            guard bounds.width > 0 && bounds.height > 0 else { return }

            // CGEvent cursor position uses top-left origin matching CGDisplayBounds
            guard let pos = CGEvent(source: nil)?.location else { return }
            if !bounds.contains(pos) {
                let clampedX = min(max(pos.x, bounds.minX + 1), bounds.maxX - 1)
                let clampedY = min(max(pos.y, bounds.minY + 1), bounds.maxY - 1)
                CGWarpMouseCursorPosition(CGPoint(x: clampedX, y: clampedY))
            }
        }
    }

    private func stopCursorConfinement() {
        confinedDisplayID = nil
        if let monitor = cursorMonitor {
            NSEvent.removeMonitor(monitor)
            cursorMonitor = nil
        }
    }

    deinit {
        restoreBuiltInDisplay()
        if let handle {
            dlclose(handle)
        }
    }
}
