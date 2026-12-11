import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

enum PacketFrameType: UInt32 {
    case config = 0
    case keyframe = 1
    case pFrame = 2
}

struct EncodedPacket {
    let frameType: PacketFrameType
    let ptsMs: UInt32
    let annexBData: Data
}

enum VideoEncoderError: LocalizedError {
    case sessionCreationFailed(OSStatus)
    case encodingFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case .sessionCreationFailed(let status):
            return "VTCompressionSessionCreate gagal (OSStatus: \(status))"
        case .encodingFailed(let status):
            return "VTCompressionSessionEncodeFrame gagal (OSStatus: \(status))"
        }
    }
}

/// Hardware real-time video encoder using Apple VideoToolbox (HEVC / H.264) with zero B-frames.
/// Converts AVCC/HVCC length-prefixed NAL units into Annex-B byte streams (`00 00 00 01`).
final class VideoEncoder {
    private var session: VTCompressionSession?
    private let codec: VideoCodecOption
    private let onPacket: (EncodedPacket) -> Void
    private let lock = NSLock()
    private var forceNextKeyFrame = true
    private var startTimeSeconds: Double?

    private static let annexBStartCode = Data([0x00, 0x00, 0x00, 0x01])

    init(
        width: Int,
        height: Int,
        codec: VideoCodecOption,
        bitrateMbps: Int = 35,
        fps: Int = 60,
        onPacket: @escaping (EncodedPacket) -> Void
    ) throws {
        self.codec = codec
        self.onPacket = onPacket

        let cmCodec: CMVideoCodecType = (codec == .hevc) ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264

        let encoderSpec: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true
        ]

        var compressionSession: VTCompressionSession?
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()

        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: cmCodec,
            encoderSpecification: encoderSpec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: Self.compressionOutputCallback,
            refcon: selfPointer,
            compressionSessionOut: &compressionSession
        )

        guard status == noErr, let session = compressionSession else {
            throw VideoEncoderError.sessionCreationFailed(status)
        }

        let bitrateBps = bitrateMbps * 1_000_000
        let bytesPerSecond = bitrateBps / 8

        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: NSNumber(value: fps * 2))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: NSNumber(value: 2.0))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: bitrateBps))
        VTSessionSetProperty(
            session,
            key: kVTCompressionPropertyKey_DataRateLimits,
            value: [bytesPerSecond, 1] as CFArray
        )

        if codec == .hevc {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_ProfileLevel,
                value: kVTProfileLevel_HEVC_Main_AutoLevel
            )
        } else {
            VTSessionSetProperty(
                session,
                key: kVTCompressionPropertyKey_ProfileLevel,
                value: kVTProfileLevel_H264_High_AutoLevel
            )
        }

        VTCompressionSessionPrepareToEncodeFrames(session)
        self.session = session
    }

    func requestKeyFrame() {
        lock.lock()
        forceNextKeyFrame = true
        lock.unlock()
    }

    func encode(pixelBuffer: CVPixelBuffer, presentationTimeStamp: CMTime) {
        lock.lock()
        guard let session = session else {
            lock.unlock()
            return
        }
        let shouldForceIDR = forceNextKeyFrame
        if shouldForceIDR {
            forceNextKeyFrame = false
        }
        lock.unlock()

        var frameProperties: CFDictionary?
        if shouldForceIDR {
            frameProperties = [
                kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue
            ] as CFDictionary
        }

        var flags: VTEncodeInfoFlags = []
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTimeStamp,
            duration: .invalid,
            frameProperties: frameProperties,
            sourceFrameRefcon: nil,
            infoFlagsOut: &flags
        )
        if status != noErr {
            NSLog("[SideWire] VideoEncoder encode error: %d", status)
        }
    }

    func invalidate() {
        lock.lock()
        let activeSession = session
        session = nil
        lock.unlock()

        if let activeSession {
            VTCompressionSessionCompleteFrames(activeSession, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(activeSession)
        }
    }

    deinit {
        invalidate()
    }

    // MARK: - VTCompressionOutputCallback

    private static let compressionOutputCallback: VTCompressionOutputCallback = {
        outputCallbackRefCon, _, status, _, sampleBuffer in
        guard status == noErr,
              let refCon = outputCallbackRefCon,
              let sampleBuffer = sampleBuffer else {
            return
        }
        let encoder = Unmanaged<VideoEncoder>.fromOpaque(refCon).takeUnretainedValue()
        encoder.handleEncodedSampleBuffer(sampleBuffer)
    }

    private func handleEncodedSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsSeconds = CMTimeGetSeconds(pts)
        let ptsMs: UInt32
        if ptsSeconds.isFinite {
            if startTimeSeconds == nil {
                startTimeSeconds = ptsSeconds
            }
            let deltaMs = max(0.0, (ptsSeconds - (startTimeSeconds ?? ptsSeconds)) * 1000.0)
            ptsMs = UInt32(deltaMs.truncatingRemainder(dividingBy: Double(UInt32.max)))
        } else {
            ptsMs = 0
        }

        let isKeyframe = isSyncSample(sampleBuffer)

        // Emit VPS/SPS/PPS (HEVC) or SPS/PPS (H.264) before every keyframe
        if isKeyframe, let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer) {
            if let configData = extractParameterSetsAnnexB(from: formatDesc), !configData.isEmpty {
                onPacket(EncodedPacket(frameType: .config, ptsMs: 0, annexBData: configData))
            }
        }

        guard let nalData = extractAnnexBNALUnits(from: sampleBuffer), !nalData.isEmpty else {
            return
        }

        onPacket(
            EncodedPacket(
                frameType: isKeyframe ? .keyframe : .pFrame,
                ptsMs: ptsMs,
                annexBData: nalData
            )
        )
    }

    private func isSyncSample(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
              let first = attachments.first else {
            return true
        }
        let notSync = (first[kCMSampleAttachmentKey_NotSync] as? Bool) ?? false
        return !notSync
    }

    private func extractParameterSetsAnnexB(from formatDesc: CMFormatDescription) -> Data? {
        var result = Data()

        if codec == .hevc {
            var count: Int = 0
            let countStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            guard countStatus == noErr, count > 0 else { return nil }

            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let ptr, size > 0 {
                    result.append(Self.annexBStartCode)
                    result.append(ptr, count: size)
                }
            }
        } else {
            var count: Int = 0
            let countStatus = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                formatDesc,
                parameterSetIndex: 0,
                parameterSetPointerOut: nil,
                parameterSetSizeOut: nil,
                parameterSetCountOut: &count,
                nalUnitHeaderLengthOut: nil
            )
            guard countStatus == noErr, count > 0 else { return nil }

            for idx in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size: Int = 0
                let status = CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    formatDesc,
                    parameterSetIndex: idx,
                    parameterSetPointerOut: &ptr,
                    parameterSetSizeOut: &size,
                    parameterSetCountOut: nil,
                    nalUnitHeaderLengthOut: nil
                )
                if status == noErr, let ptr, size > 0 {
                    result.append(Self.annexBStartCode)
                    result.append(ptr, count: size)
                }
            }
        }

        return result
    }

    private func extractAnnexBNALUnits(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let basePtr = dataPointer, totalLength > 4 else {
            return nil
        }

        var annexB = Data(capacity: totalLength + 32)
        var offset = 0
        let headerLength = 4 // Standard AVCC/HVCC 4-byte length prefix

        while offset + headerLength <= totalLength {
            var bigEndianLen: UInt32 = 0
            memcpy(&bigEndianLen, basePtr.advanced(by: offset), headerLength)
            let nalLength = Int(CFSwapInt32BigToHost(bigEndianLen))
            offset += headerLength

            guard nalLength > 0, offset + nalLength <= totalLength else {
                break
            }

            annexB.append(Self.annexBStartCode)
            let nalBytes = UnsafeRawPointer(basePtr.advanced(by: offset))
                .assumingMemoryBound(to: UInt8.self)
            annexB.append(nalBytes, count: nalLength)
            offset += nalLength
        }

        return annexB
    }
}
