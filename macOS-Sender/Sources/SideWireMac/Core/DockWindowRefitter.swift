import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Automatically refits maximized/filled windows on all displays whenever the macOS Dock moves
/// between monitors (NSApplication.didChangeScreenParametersNotification), so:
/// - The monitor the Dock moved TO pushes maximized windows cleanly above the Dock
/// - The monitor the Dock left expands maximized windows down to fill the empty bottom gap
@MainActor
final class DockWindowRefitter {
    private var observer: NSObjectProtocol?
    private var lastVisibleFrames: [CGDirectDisplayID: CGRect] = [:]

    func start() {
        stop()
        lastVisibleFrames = snapshotVisibleFrames()

        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenParametersChanged()
            }
        }
    }

    func stop() {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        lastVisibleFrames.removeAll()
    }

    private func handleScreenParametersChanged() {
        guard AXIsProcessTrusted() else { return }

        let currentFrames = snapshotVisibleFrames()
        var changedScreens: [(id: CGDirectDisplayID, screen: NSScreen, oldVisible: CGRect, newVisible: CGRect)] = []

        for screen in NSScreen.screens {
            guard let id = screenID(for: screen),
                  let newVis = currentFrames[id],
                  let oldVis = lastVisibleFrames[id] else { continue }

            // Only react when visibleFrame actually changed (e.g. Dock moved in/out)
            if abs(newVis.minY - oldVis.minY) > 10 || abs(newVis.height - oldVis.height) > 10 {
                changedScreens.append((id, screen, oldVis, newVis))
            }
        }

        lastVisibleFrames = currentFrames
        guard !changedScreens.isEmpty else { return }

        // Slight delay so Dock animation finishes reporting updated visibleFrame
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.refitMaximizedWindows(for: changedScreens)
        }
    }

    private func refitMaximizedWindows(
        for changedScreens: [(id: CGDirectDisplayID, screen: NSScreen, oldVisible: CGRect, newVisible: CGRect)]
    ) {
        guard let primaryHeight = NSScreen.screens.first?.frame.height else { return }

        let runningApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isHidden
        }

        for app in runningApps {
            let axApp = AXUIElementCreateApplication(app.processIdentifier)
            var windowsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
                  let windows = windowsRef as? [AXUIElement] else {
                continue
            }

            for win in windows {
                guard let pos = getPoint(win, kAXPositionAttribute),
                      let size = getSize(win, kAXSizeAttribute),
                      size.width > 300, size.height > 200 else {
                    continue
                }

                // Skip macOS native fullscreen windows
                var fullRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, "AXFullScreen" as CFString, &fullRef) == .success,
                   let isFull = fullRef as? Bool, isFull {
                    continue
                }

                let winRect = CGRect(origin: pos, size: size)
                let winCenter = CGPoint(x: winRect.midX, y: winRect.midY)

                for item in changedScreens {
                    let screenAXFrame = cocoaToAXRect(item.screen.frame, primaryHeight: primaryHeight)
                    guard screenAXFrame.contains(winCenter) else { continue }

                    let oldAXVisible = cocoaToAXRect(item.oldVisible, primaryHeight: primaryHeight)
                    let newAXVisible = cocoaToAXRect(item.newVisible, primaryHeight: primaryHeight)

                    // Check if this window was maximized / filled (covering >= 92% width and >= 85% height)
                    let widthMatches = size.width >= oldAXVisible.width * 0.92
                    let heightMatchesOld = size.height >= oldAXVisible.height * 0.85
                    let heightMatchesFull = size.height >= screenAXFrame.height * 0.85

                    if widthMatches && (heightMatchesOld || heightMatchesFull) {
                        var newOrigin = newAXVisible.origin
                        var newSize = newAXVisible.size
                        if let posVal = AXValueCreate(.cgPoint, &newOrigin),
                           let sizeVal = AXValueCreate(.cgSize, &newSize) {
                            AXUIElementSetAttributeValue(win, kAXPositionAttribute as CFString, posVal)
                            AXUIElementSetAttributeValue(win, kAXSizeAttribute as CFString, sizeVal)
                        }
                    }
                    break
                }
            }
        }
    }

    private func snapshotVisibleFrames() -> [CGDirectDisplayID: CGRect] {
        var map: [CGDirectDisplayID: CGRect] = [:]
        for screen in NSScreen.screens {
            if let id = screenID(for: screen) {
                map[id] = screen.visibleFrame
            }
        }
        return map
    }

    private func screenID(for screen: NSScreen) -> CGDirectDisplayID? {
        screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
    }

    private func cocoaToAXRect(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        // Cocoa uses bottom-left origin; Accessibility / Quartz uses top-left of primary screen
        let axY = primaryHeight - (rect.origin.y + rect.size.height)
        return CGRect(x: rect.origin.x, y: axY, width: rect.size.width, height: rect.size.height)
    }

    private func getPoint(_ element: AXUIElement, _ attr: String) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let val = ref, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        return AXValueGetValue(val as! AXValue, .cgPoint, &pt) ? pt : nil
    }

    private func getSize(_ element: AXUIElement, _ attr: String) -> CGSize? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attr as CFString, &ref) == .success,
              let val = ref, CFGetTypeID(val) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        return AXValueGetValue(val as! AXValue, .cgSize, &sz) ? sz : nil
    }
}
