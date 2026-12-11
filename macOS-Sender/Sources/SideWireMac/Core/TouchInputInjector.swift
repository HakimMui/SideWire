import ApplicationServices
import CoreGraphics
import Foundation

enum TouchEventKind: UInt8 {
    case down = 1
    case drag = 2
    case up = 3
    case rightClick = 4
    case scroll = 5
    case move = 6
    case zoom = 7
}

struct TouchEventPacket {
    let kind: TouchEventKind
    let x: Float
    let y: Float
}

enum KeyEventPacket {
    case unicode(UInt32)
    case special(UInt32)
}

/// Translates normalized touch & 2-finger scroll events from Android into macOS CGEvents
/// mapped onto the virtual display's global bounds.
final class TouchInputInjector {
    private let queue = DispatchQueue(label: "com.sidewire.touch.inject", qos: .userInteractive)
    private var lastClickTime: CFAbsoluteTime = 0
    private var lastClickPoint: CGPoint = .zero
    private var clickCount: Int64 = 1

    static var hasAccessibilityPermission: Bool {
        AXIsProcessTrusted()
    }

    static func requestAccessibilityPermission() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    func handle(_ packet: TouchEventPacket, displayID: CGDirectDisplayID) {
        queue.async { [weak self] in
            guard let self else { return }
            guard AXIsProcessTrusted() else { return }

            let bounds = CGDisplayBounds(displayID)
            guard bounds.width > 0, bounds.height > 0 else { return }

            switch packet.kind {
            case .down:
                let pt = self.mapPoint(nx: packet.x, ny: packet.y, bounds: bounds)
                let now = CFAbsoluteTimeGetCurrent()
                let dist = hypot(pt.x - self.lastClickPoint.x, pt.y - self.lastClickPoint.y)
                if (now - self.lastClickTime) < 0.32 && dist < 28.0 {
                    self.clickCount = min(self.clickCount + 1, 3)
                } else {
                    self.clickCount = 1
                }
                self.lastClickTime = now
                self.lastClickPoint = pt

                self.postMouse(.leftMouseDown, at: pt, button: .left, clickState: self.clickCount)

            case .drag:
                let pt = self.mapPoint(nx: packet.x, ny: packet.y, bounds: bounds)
                self.postMouse(.leftMouseDragged, at: pt, button: .left, clickState: self.clickCount)

            case .up:
                let pt = self.mapPoint(nx: packet.x, ny: packet.y, bounds: bounds)
                self.postMouse(.leftMouseUp, at: pt, button: .left, clickState: self.clickCount)

            case .rightClick:
                let pt = self.mapPoint(nx: packet.x, ny: packet.y, bounds: bounds)
                self.postMouse(.rightMouseDown, at: pt, button: .right, clickState: 1)
                self.postMouse(.rightMouseUp, at: pt, button: .right, clickState: 1)

            case .move:
                let pt = self.mapPoint(nx: packet.x, ny: packet.y, bounds: bounds)
                self.postMouse(.mouseMoved, at: pt, button: .left, clickState: 0)

            case .scroll:
                // Natural scrolling scaled smoothly in pixels
                let dy = Int32((packet.y * 1.35).rounded())
                let dx = Int32((packet.x * 1.35).rounded())
                guard dx != 0 || dy != 0 else { return }
                if let event = CGEvent(
                    scrollWheelEvent2Source: nil,
                    units: .pixel,
                    wheelCount: 2,
                    wheel1: dy,
                    wheel2: dx,
                    wheel3: 0
                ) {
                    event.post(tap: .cghidEventTap)
                }

            case .zoom:
                // Pinch-to-zoom mapped to Cmd + (keyCode 24) / Cmd - (keyCode 27)
                let keyCode: CGKeyCode = packet.x >= 0 ? 24 : 27
                self.postCommandKey(keyCode)
            }
        }
    }

    private func mapPoint(nx: Float, ny: Float, bounds: CGRect) -> CGPoint {
        let clampedX = CGFloat(min(max(nx, 0), 1))
        let clampedY = CGFloat(min(max(ny, 0), 1))
        return CGPoint(
            x: bounds.origin.x + clampedX * bounds.width,
            y: bounds.origin.y + clampedY * bounds.height
        )
    }

    private func postMouse(
        _ type: CGEventType,
        at point: CGPoint,
        button: CGMouseButton,
        clickState: Int64
    ) {
        guard let event = CGEvent(
            mouseEventSource: nil,
            mouseType: type,
            mouseCursorPosition: point,
            mouseButton: button
        ) else {
            return
        }
        event.setIntegerValueField(.mouseEventClickState, value: clickState)
        event.post(tap: .cghidEventTap)
    }

    private func postCommandKey(_ keyCode: CGKeyCode) {
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true) {
            down.flags = .maskCommand
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            up.flags = .maskCommand
            up.post(tap: .cghidEventTap)
        }
    }

    func handleKey(_ packet: KeyEventPacket) {
        queue.async { [weak self] in
            guard let self else { return }
            guard AXIsProcessTrusted() else { return }

            switch packet {
            case .unicode(let scalarValue):
                guard let scalar = UnicodeScalar(scalarValue) else { return }
                var utf16 = Array(String(scalar).utf16)
                guard !utf16.isEmpty else { return }

                if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
                    down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                    down.post(tap: .cghidEventTap)
                }
                if let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                    up.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                    up.post(tap: .cghidEventTap)
                }

            case .special(let code):
                switch code {
                case 1: self.postKey(51)               // Backspace / Delete
                case 2: self.postKey(36)               // Return / Enter
                case 3: self.postKey(48)               // Tab
                case 4: self.postKey(53)               // Escape
                case 5: self.postKey(123)              // Left Arrow
                case 6: self.postKey(124)              // Right Arrow
                case 7: self.postKey(126)              // Up Arrow
                case 8: self.postKey(125)              // Down Arrow
                case 9: self.postCommandKey(8)         // Cmd+C
                case 10: self.postCommandKey(9)        // Cmd+V
                case 11: self.postCommandKey(6)        // Cmd+Z
                case 12: self.postCommandKey(0)        // Cmd+A
                default: break
                }
            }
        }
    }

    private func postKey(_ keyCode: CGKeyCode) {
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true) {
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false) {
            up.post(tap: .cghidEventTap)
        }
    }
}
