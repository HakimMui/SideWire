import CoreVideo
import Foundation
import Metal

/// Zero-copy Apple Silicon GPU (Metal) white-point color temperature processor on NV12 frames.
/// Applies multiplicative RGB white-point scaling (preserving deep blacks) matching macOS True Tone.
final class ColorWarmthProcessor {
    private struct WarmthParams {
        var rGain: Float
        var gGain: Float
        var bGain: Float
        var pad: Float = 0
    }

    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private var textureCache: CVMetalTextureCache?
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct WarmthParams {
        float rGain;
        float gGain;
        float bGain;
        float pad;
    };

    // BT.709 video-range (16..235 Y, 16..240 CbCr) <-> RGB
    inline float3 ycbcrToRGB(float y, float cb, float cr) {
        float yf = (y - (16.0 / 255.0)) * (255.0 / 219.0);
        float cbf = (cb - (128.0 / 255.0)) * (255.0 / 224.0);
        float crf = (cr - (128.0 / 255.0)) * (255.0 / 224.0);

        float r = yf + 1.5748 * crf;
        float g = yf - 0.187324 * cbf - 0.468124 * crf;
        float b = yf + 1.8556 * cbf;
        return clamp(float3(r, g, b), 0.0, 1.0);
    }

    inline float3 rgbToYCbCr(float3 rgb) {
        float y  =  0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b;
        float cb = -0.114572 * rgb.r - 0.385428 * rgb.g + 0.5 * rgb.b;
        float cr =  0.5 * rgb.r - 0.454153 * rgb.g - 0.045847 * rgb.b;

        float yOut  = clamp(y * (219.0 / 255.0) + (16.0 / 255.0), 16.0 / 255.0, 235.0 / 255.0);
        float cbOut = clamp(cb * (224.0 / 255.0) + (128.0 / 255.0), 16.0 / 255.0, 240.0 / 255.0);
        float crOut = clamp(cr * (224.0 / 255.0) + (128.0 / 255.0), 16.0 / 255.0, 240.0 / 255.0);
        return float3(yOut, cbOut, crOut);
    }

    kernel void applyWarmthNV12(
        texture2d<float, access::read>  inY      [[texture(0)]],
        texture2d<float, access::read>  inCbCr   [[texture(1)]],
        texture2d<float, access::write> outY     [[texture(2)]],
        texture2d<float, access::write> outCbCr  [[texture(3)]],
        constant WarmthParams&          params   [[buffer(0)]],
        uint2                           gid      [[thread_position_in_grid]]
    ) {
        uint uvW = inCbCr.get_width();
        uint uvH = inCbCr.get_height();
        if (gid.x >= uvW || gid.y >= uvH) return;

        float2 cbcr = inCbCr.read(gid).rg;
        float3 gain = float3(params.rGain, params.gGain, params.bGain);

        uint baseX = gid.x * 2;
        uint baseY = gid.y * 2;
        uint yW = inY.get_width();
        uint yH = inY.get_height();

        float2 cbcrSum = float2(0.0);
        float count = 0.0;

        for (uint dy = 0; dy < 2; dy++) {
            uint py = baseY + dy;
            if (py >= yH) continue;
            for (uint dx = 0; dx < 2; dx++) {
                uint px = baseX + dx;
                if (px >= yW) continue;

                float yVal = inY.read(uint2(px, py)).r;
                float3 rgb = ycbcrToRGB(yVal, cbcr.r, cbcr.g) * gain;
                float3 yuv = rgbToYCbCr(rgb);

                outY.write(float4(yuv.x, 0.0, 0.0, 1.0), uint2(px, py));
                cbcrSum += yuv.yz;
                count += 1.0;
            }
        }

        if (count > 0.0) {
            float2 avg = cbcrSum / count;
            outCbCr.write(float4(avg.x, avg.y, 0.0, 1.0), gid);
        }
    }
    """

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            return nil
        }

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            guard let fn = library.makeFunction(name: "applyWarmthNV12") else { return nil }
            self.pipeline = try device.makeComputePipelineState(function: fn)
        } catch {
            NSLog("[SideWire] Failed to compile ColorWarmth Metal shader: %@", error.localizedDescription)
            return nil
        }

        self.device = device
        self.commandQueue = queue

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache
    }

    /// Processes an NV12 CVPixelBuffer with white-point warmth in [-0.3, 1.0].
    /// Returns the original buffer untouched when warmth is ~0.
    func process(_ inputBuffer: CVPixelBuffer, warmth: Double) -> CVPixelBuffer {
        if abs(warmth) < 0.005 {
            return inputBuffer
        }

        let width = CVPixelBufferGetWidth(inputBuffer)
        let height = CVPixelBufferGetHeight(inputBuffer)
        guard width > 0, height > 0,
              CVPixelBufferGetPixelFormatType(inputBuffer) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
              let cache = textureCache else {
            return inputBuffer
        }

        ensurePool(width: width, height: height)
        guard let pool = pixelBufferPool else { return inputBuffer }

        var outBufferOpt: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBufferOpt) == kCVReturnSuccess,
              let outBuffer = outBufferOpt else {
            return inputBuffer
        }

        guard let inYTex = makeTexture(cache: cache, buffer: inputBuffer, plane: 0, format: .r8Unorm),
              let inUVTex = makeTexture(cache: cache, buffer: inputBuffer, plane: 1, format: .rg8Unorm),
              let outYTex = makeTexture(cache: cache, buffer: outBuffer, plane: 0, format: .r8Unorm),
              let outUVTex = makeTexture(cache: cache, buffer: outBuffer, plane: 1, format: .rg8Unorm),
              let cmdBuffer = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuffer.makeComputeCommandEncoder() else {
            return inputBuffer
        }

        let w = Float(min(max(warmth, -0.3), 1.0))
        var params: WarmthParams
        if w >= 0 {
            // Smooth True Tone warm white-point curve: reduces excess blue + slight green trim
            params = WarmthParams(
                rGain: 1.0,
                gGain: 1.0 - 0.09 * w,
                bGain: 1.0 - 0.30 * w
            )
        } else {
            let cool = -w
            params = WarmthParams(
                rGain: 1.0 - 0.20 * cool,
                gGain: 1.0 - 0.06 * cool,
                bGain: 1.0
            )
        }

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(inYTex, index: 0)
        encoder.setTexture(inUVTex, index: 1)
        encoder.setTexture(outYTex, index: 2)
        encoder.setTexture(outUVTex, index: 3)
        encoder.setBytes(&params, length: MemoryLayout<WarmthParams>.size, index: 0)

        let uvW = inUVTex.width
        let uvH = inUVTex.height
        let tgW = min(pipeline.threadExecutionWidth, 16)
        let tgH = max(1, min(pipeline.maxTotalThreadsPerThreadgroup / tgW, 16))
        let threadsPerGroup = MTLSize(width: tgW, height: tgH, depth: 1)
        let gridSize = MTLSize(width: uvW, height: uvH, depth: 1)

        encoder.dispatchThreads(gridSize, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()

        cmdBuffer.commit()
        cmdBuffer.waitUntilCompleted()

        return outBuffer
    }

    private func ensurePool(width: Int, height: Int) {
        if pixelBufferPool != nil && poolWidth == width && poolHeight == height {
            return
        }
        poolWidth = width
        poolHeight = height
        pixelBufferPool = nil

        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        pixelBufferPool = pool
    }

    private func makeTexture(
        cache: CVMetalTextureCache,
        buffer: CVPixelBuffer,
        plane: Int,
        format: MTLPixelFormat
    ) -> MTLTexture? {
        let w = CVPixelBufferGetWidthOfPlane(buffer, plane)
        let h = CVPixelBufferGetHeightOfPlane(buffer, plane)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            buffer,
            nil,
            format,
            w,
            h,
            plane,
            &cvTex
        )
        guard status == kCVReturnSuccess, let cvTex else { return nil }
        return CVMetalTextureGetTexture(cvTex)
    }
}
