import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ScreenCaptureKit

enum ScreenCaptureError: LocalizedError {
    case displayNotFound(CGDirectDisplayID)
    case permissionDenied

    var errorDescription: String? {
        switch self {
        case .displayNotFound(let id):
            return "Display virtual (ID: \(id)) tidak ditemukan oleh ScreenCaptureKit."
        case .permissionDenied:
            return "Izin Screen Recording belum diberikan. Buka System Settings > Privacy & Security > Screen Recording."
        }
    }
}

/// Captures frames from a specific CGDirectDisplayID at 60 FPS with minimal buffering.
final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let captureQueue = DispatchQueue(label: "com.sidewire.capture", qos: .userInteractive)
    private let onFrame: (CVPixelBuffer, CMTime) -> Void
    private let onError: (Error) -> Void

    init(
        onFrame: @escaping (CVPixelBuffer, CMTime) -> Void,
        onError: @escaping (Error) -> Void
    ) {
        self.onFrame = onFrame
        self.onError = onError
        super.init()
    }

    func start(displayID: CGDirectDisplayID, width: Int, height: Int, fps: Int = 60) async throws {
        // Wait briefly for macOS WindowServer to register the newly created CGVirtualDisplay
        var matchedDisplay: SCDisplay?
        for attempt in 0..<12 {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(
                    false,
                    onScreenWindowsOnly: false
                )
                if let display = content.displays.first(where: { $0.displayID == displayID }) {
                    matchedDisplay = display
                    break
                }
            } catch {
                if attempt == 0 {
                    NSLog("[SideWire] SCShareableContent error: %@", error.localizedDescription)
                }
                throw ScreenCaptureError.permissionDenied
            }
            try await Task.sleep(nanoseconds: 150_000_000) // 150 ms
        }

        guard let targetDisplay = matchedDisplay else {
            throw ScreenCaptureError.displayNotFound(displayID)
        }

        let filter = SCContentFilter(display: targetDisplay, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.scalesToFit = true
        if #available(macOS 14.0, *) {
            config.captureResolution = .best
        }
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.showsCursor = true
        config.queueDepth = 3
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.capturesAudio = false

        let newStream = SCStream(filter: filter, configuration: config, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await newStream.startCapture()
        self.stream = newStream
    }

    func stop() async {
        guard let activeStream = stream else { return }
        stream = nil
        do {
            try await activeStream.stopCapture()
        } catch {
            NSLog("[SideWire] stopCapture warning: %@", error.localizedDescription)
        }
    }

    // MARK: - SCStreamOutput

    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }

        // Only forward complete frames (skip idle/blank status updates)
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        onFrame(pixelBuffer, pts)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError(error)
    }
}
