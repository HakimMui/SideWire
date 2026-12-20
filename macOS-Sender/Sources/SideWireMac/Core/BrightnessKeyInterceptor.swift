import AppKit
import CoreGraphics
import Foundation

/// Intercepts macOS keyboard Brightness Down / Up media keys (F1/F2) ONLY when the cursor
/// is currently on the SideWire virtual display, routing them to control the tablet's real hardware LCD backlight.
final class BrightnessKeyInterceptor {
    private static let nxSysDefinedType: CGEventType = CGEventType(rawValue: 14)! // NX_SYSDEFINED
    private static let nxKeyTypeBrightnessUp: Int = 2
    private static let nxKeyTypeBrightnessDown: Int = 3

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    private var targetDisplayID: CGDirectDisplayID = kCGNullDirectDisplay
    private var onBrightnessStep: ((Int) -> Void)?

    func start(displayID: CGDirectDisplayID, onStep: @escaping (Int) -> Void) {
        stop()
        guard AXIsProcessTrusted() else { return }

        targetDisplayID = displayID
        onBrightnessStep = onStep

        let mask = CGEventMask(1 << Self.nxSysDefinedType.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: Self.tapCallback,
            userInfo: refcon
        ) else {
            NSLog("[SideWire] BrightnessKeyInterceptor: failed to create event tap")
            return
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)

        self.eventTap = tap
        self.runLoopSource = source
    }

    func stop() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
        }
        eventTap = nil
        runLoopSource = nil
        targetDisplayID = kCGNullDirectDisplay
        onBrightnessStep = nil
    }

    private static let tapCallback: CGEventTapCallBack = { _, type, event, userInfo in
        guard let userInfo else { return Unmanaged.passUnretained(event) }
        let interceptor = Unmanaged<BrightnessKeyInterceptor>.fromOpaque(userInfo).takeUnretainedValue()

        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = interceptor.eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == BrightnessKeyInterceptor.nxSysDefinedType else {
            return Unmanaged.passUnretained(event)
        }

        guard let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 else {
            return Unmanaged.passUnretained(event)
        }

        let data1 = nsEvent.data1
        let keyCode = (data1 & 0xFFFF0000) >> 16
        let keyFlags = data1 & 0x0000FFFF
        let keyState = (keyFlags & 0xFF00) >> 8
        let isKeyDown = (keyState == 0x0A)

        guard keyCode == BrightnessKeyInterceptor.nxKeyTypeBrightnessUp ||
              keyCode == BrightnessKeyInterceptor.nxKeyTypeBrightnessDown else {
            return Unmanaged.passUnretained(event)
        }

        // Only intercept when cursor is inside the SideWire virtual display bounds
        let displayID = interceptor.targetDisplayID
        guard displayID != kCGNullDirectDisplay else {
            return Unmanaged.passUnretained(event)
        }
        let bounds = CGDisplayBounds(displayID)
        guard let cursorLoc = CGEvent(source: nil)?.location, bounds.contains(cursorLoc) else {
            return Unmanaged.passUnretained(event)
        }

        if isKeyDown {
            let delta = (keyCode == BrightnessKeyInterceptor.nxKeyTypeBrightnessUp) ? 6 : -6
            DispatchQueue.main.async {
                interceptor.onBrightnessStep?(delta)
            }
        }

        // Swallow both key-down and key-up so macOS/BetterDisplay doesn't apply virtual dimming
        return nil
    }

    deinit {
        stop()
    }
}
