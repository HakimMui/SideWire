import CoreGraphics
import Foundation
import CGVirtualDisplayShim

struct DisplayPreset: Identifiable, Hashable {
    let id: String
    let label: String
    let width: Int
    let height: Int
    let hiDPI: Bool

    static let presets: [DisplayPreset] = [
        DisplayPreset(id: "2000x1200_hidpi", label: "2000×1200 HiDPI (MatePad 10.4\")", width: 2000, height: 1200, hiDPI: true),
        DisplayPreset(id: "2560x1600_hidpi", label: "2560×1600 HiDPI (MatePad 11\")", width: 2560, height: 1600, hiDPI: true),
        DisplayPreset(id: "2800x1840_hidpi", label: "2800×1840 HiDPI (MatePad 11.5\" S / Pro)", width: 2800, height: 1840, hiDPI: true),
        DisplayPreset(id: "1920x1200_1x", label: "1920×1200 Standard (1x)", width: 1920, height: 1200, hiDPI: false),
        DisplayPreset(id: "2560x1440_hidpi", label: "2560×1440 HiDPI (16:9)", width: 2560, height: 1440, hiDPI: true)
    ]
}

enum VideoCodecOption: UInt32, CaseIterable, Identifiable {
    case hevc = 2
    case h264 = 1

    var id: UInt32 { rawValue }
    var label: String {
        switch self {
        case .hevc: return "HEVC (H.265)"
        case .h264: return "H.264 (AVC)"
        }
    }
}

enum VirtualDisplayError: LocalizedError {
    case creationFailed

    var errorDescription: String? {
        switch self {
        case .creationFailed:
            return "Gagal membuat CGVirtualDisplay. Pastikan macOS 13+ dan izin display tersedia."
        }
    }
}

/// Manages lifecycle of a Retina/HiDPI virtual display via CGVirtualDisplay.
final class VirtualDisplayManager {
    private var handle: SWVirtualDisplayHandle?

    var displayID: CGDirectDisplayID? {
        guard let id = handle?.displayID, id != kCGNullDirectDisplay else { return nil }
        return id
    }

    var isActive: Bool { displayID != nil }

    func createDisplay(width: Int, height: Int, hiDPI: Bool, refreshRate: Double = 60.0) throws -> CGDirectDisplayID {
        destroyDisplay()

        // Ensure even dimensions required by H.264/HEVC 4:2:0 encoders
        let alignedW = max(640, width & ~1)
        let alignedH = max(360, height & ~1)

        guard let newHandle = SWVirtualDisplayHandle(
            name: "SideWire Display",
            physicalWidth: UInt(alignedW),
            physicalHeight: UInt(alignedH),
            refreshRate: refreshRate,
            hiDPI: hiDPI,
            ppi: 240.0
        ), newHandle.displayID != kCGNullDirectDisplay else {
            throw VirtualDisplayError.creationFailed
        }

        self.handle = newHandle
        let targetLogicalW = hiDPI ? alignedW / 2 : alignedW
        let targetLogicalH = hiDPI ? alignedH / 2 : alignedH
        let displayID = newHandle.displayID

        applyPreferredDisplayMode(
            displayID: displayID,
            logicalWidth: targetLogicalW,
            logicalHeight: targetLogicalH,
            hiDPI: hiDPI
        )

        // Re-apply after WindowServer finishes restoring cached per-display prefs (~350 ms)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            guard let self, self.displayID == displayID else { return }
            self.applyPreferredDisplayMode(
                displayID: displayID,
                logicalWidth: targetLogicalW,
                logicalHeight: targetLogicalH,
                hiDPI: hiDPI
            )
        }

        return displayID
    }

    private func applyPreferredDisplayMode(displayID: CGDirectDisplayID, logicalWidth: Int, logicalHeight: Int, hiDPI: Bool) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(displayID, options) as? [CGDisplayMode] else { return }

        // Pick the exact HiDPI (2x pixelWidth) or 1x mode matching the requested logical size
        let targetMode = modes.first { mode in
            let isModeHiDPI = mode.pixelWidth >= mode.width * 2
            return mode.width == logicalWidth && mode.height == logicalHeight && isModeHiDPI == hiDPI
        } ?? modes.first { mode in
            mode.width == logicalWidth && mode.height == logicalHeight
        }

        if let targetMode {
            CGDisplaySetDisplayMode(displayID, targetMode, nil)
        }
    }

    func destroyDisplay() {
        handle?.invalidate()
        handle = nil
    }

    deinit {
        destroyDisplay()
    }
}
