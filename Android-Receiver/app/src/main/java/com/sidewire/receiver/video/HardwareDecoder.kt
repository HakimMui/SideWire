package com.sidewire.receiver.video

import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Process
import android.util.Log
import android.view.Surface
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Zero-copy hardware video decoder using Android MediaCodec rendering directly to a SurfaceView.
 * Supports HEVC (H.265) and H.264 Annex-B streams with minimal buffering latency.
 */
class HardwareDecoder(
    private val surface: Surface,
    private val width: Int,
    private val height: Int,
    private val codecType: Int,
    private val onFirstFrameRendered: () -> Unit
) {
    companion object {
        private const val TAG = "SideWireDecoder"
        const val CODEC_H264 = 1
        const val CODEC_HEVC = 2

        const val FRAME_TYPE_CONFIG = 0
        const val FRAME_TYPE_KEYFRAME = 1
        const val FRAME_TYPE_PFRAME = 2

        private const val INPUT_TIMEOUT_US = 5_000L
        private const val OUTPUT_TIMEOUT_US = 2_000L
    }

    private var codec: MediaCodec? = null
    private var outputThread: Thread? = null
    private val running = AtomicBoolean(false)
    private val firstFrameNotified = AtomicBoolean(false)
    private val codecLock = Any()

    fun start() {
        val mimeType = when (codecType) {
            CODEC_HEVC -> MediaFormat.MIMETYPE_VIDEO_HEVC
            CODEC_H264 -> MediaFormat.MIMETYPE_VIDEO_AVC
            else -> throw IllegalArgumentException("Unsupported codec type: $codecType")
        }

        val mediaCodec = configureCodecWithFallback(mimeType)
        mediaCodec.start()

        synchronized(codecLock) {
            codec = mediaCodec
        }
        running.set(true)
        firstFrameNotified.set(false)

        outputThread = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY)
            drainOutputLoop()
        }, "SideWire-DecoderOut").apply {
            start()
        }

        Log.i(TAG, "HardwareDecoder started: $mimeType ${width}x${height}")
    }

    private fun configureCodecWithFallback(mimeType: String): MediaCodec {
        // Attempt 1: Full low-latency hints
        try {
            val c = MediaCodec.createDecoderByType(mimeType)
            val format = buildFormat(mimeType, includeAggressiveLowLatency = true)
            c.configure(format, surface, null, 0)
            return c
        } catch (e: Exception) {
            Log.w(TAG, "Aggressive low-latency config failed, retrying standard config: ${e.message}")
        }

        // Attempt 2: Standard low-latency config (more compatible with older Kirin/EMUI HALs)
        val c = MediaCodec.createDecoderByType(mimeType)
        val format = buildFormat(mimeType, includeAggressiveLowLatency = false)
        c.configure(format, surface, null, 0)
        return c
    }

    private fun buildFormat(mimeType: String, includeAggressiveLowLatency: Boolean): MediaFormat {
        val format = MediaFormat.createVideoFormat(mimeType, width, height)
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(width * height, 2 * 1024 * 1024))
        format.setInteger(MediaFormat.KEY_PRIORITY, 0) // Real-time priority

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            format.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }

        if (includeAggressiveLowLatency) {
            format.setInteger(MediaFormat.KEY_OPERATING_RATE, Short.MAX_VALUE.toInt())
        }

        return format
    }

    /**
     * Feeds a single Annex-B NAL unit / Access Unit into MediaCodec.
     */
    fun decodeFrame(data: ByteArray, length: Int, frameType: Int, presentationTimeMs: Long) {
        if (!running.get()) return
        val mediaCodec = synchronized(codecLock) { codec } ?: return

        try {
            // Never drop P-frames on stateful inter-frame codecs; wait briefly for an input buffer instead
            val inputIndex = mediaCodec.dequeueInputBuffer(50_000L)
            if (inputIndex < 0) {
                return
            }

            queueBuffer(mediaCodec, inputIndex, data, length, frameType, presentationTimeMs)
        } catch (e: IllegalStateException) {
            if (running.get()) {
                Log.w(TAG, "Decoder input error: ${e.message}")
            }
        }
    }

    private fun queueBuffer(
        mediaCodec: MediaCodec,
        inputIndex: Int,
        data: ByteArray,
        length: Int,
        frameType: Int,
        presentationTimeMs: Long
    ) {
        val inputBuffer = mediaCodec.getInputBuffer(inputIndex) ?: return
        inputBuffer.clear()
        if (length > inputBuffer.capacity()) {
            Log.w(TAG, "Payload ($length bytes) exceeds MediaCodec input buffer (${inputBuffer.capacity()} bytes)")
            mediaCodec.queueInputBuffer(inputIndex, 0, 0, 0L, 0)
            return
        }
        inputBuffer.put(data, 0, length)

        val flags = when (frameType) {
            FRAME_TYPE_CONFIG -> MediaCodec.BUFFER_FLAG_CODEC_CONFIG
            FRAME_TYPE_KEYFRAME -> MediaCodec.BUFFER_FLAG_KEY_FRAME
            else -> 0
        }

        // Always pass 0L PTS so MediaCodec renders immediately without presentation clock delay
        mediaCodec.queueInputBuffer(inputIndex, 0, length, 0L, flags)
    }

    private fun drainOutputLoop() {
        val bufferInfo = MediaCodec.BufferInfo()

        while (running.get()) {
            val mediaCodec = synchronized(codecLock) { codec } ?: break
            try {
                val outputIndex = mediaCodec.dequeueOutputBuffer(bufferInfo, OUTPUT_TIMEOUT_US)
                if (outputIndex >= 0) {
                    // Render immediately to SurfaceView (zero-copy hardware rendering)
                    val shouldRender = bufferInfo.size > 0
                    mediaCodec.releaseOutputBuffer(outputIndex, shouldRender)

                    if (shouldRender && firstFrameNotified.compareAndSet(false, true)) {
                        onFirstFrameRendered()
                    }
                } else if (outputIndex == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) {
                    Log.i(TAG, "Decoder output format changed: ${mediaCodec.outputFormat}")
                }
            } catch (e: IllegalStateException) {
                if (running.get()) {
                    Log.w(TAG, "Decoder output loop stopped: ${e.message}")
                }
                break
            }
        }
    }

    fun release() {
        if (!running.compareAndSet(true, false)) return

        outputThread?.interrupt()
        try {
            outputThread?.join(300)
        } catch (_: InterruptedException) {
        }
        outputThread = null

        synchronized(codecLock) {
            try {
                codec?.stop()
            } catch (_: Exception) {
            }
            try {
                codec?.release()
            } catch (_: Exception) {
            }
            codec = null
        }

        Log.i(TAG, "HardwareDecoder released")
    }
}
