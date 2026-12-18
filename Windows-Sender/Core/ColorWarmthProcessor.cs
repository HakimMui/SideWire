namespace SideWireWindows.Core;

/// <summary>
/// Ultra-fast 256-entry RGB white-point LUT processor on BGRA32 frames.
/// Matches the exact True Tone warmth curve used in macOS ColorWarmthProcessor.swift
/// while preserving deep blacks (0 -> 0) with < 1 ms overhead.
/// </summary>
public sealed class ColorWarmthProcessor
{
    private double _cachedWarmth = double.NaN;
    private readonly byte[] _rLut = new byte[256];
    private readonly byte[] _gLut = new byte[256];
    private readonly byte[] _bLut = new byte[256];
    private readonly object _lutLock = new();

    public unsafe void ApplyInPlace(byte[] bgraBuffer, int width, int height, double warmth)
    {
        if (Math.Abs(warmth) < 0.005)
            return;

        EnsureLut(warmth);

        int totalPixels = width * height;
        if (totalPixels * 4 > bgraBuffer.Length)
            return;

        byte[] rLut;
        byte[] gLut;
        byte[] bLut;
        lock (_lutLock)
        {
            rLut = _rLut;
            gLut = _gLut;
            bLut = _bLut;
        }

        int stride = width * 4;
        Parallel.For(0, height, y =>
        {
            fixed (byte* basePtr = bgraBuffer)
            fixed (byte* rPtr = rLut)
            fixed (byte* gPtr = gLut)
            fixed (byte* bPtr = bLut)
            {
                byte* row = basePtr + (y * stride);
                for (int x = 0; x < stride; x += 4)
                {
                    row[x] = bPtr[row[x]];         // B
                    row[x + 1] = gPtr[row[x + 1]]; // G
                    row[x + 2] = rPtr[row[x + 2]]; // R
                }
            }
        });
    }

    private void EnsureLut(double warmth)
    {
        double clamped = Math.Clamp(warmth, -0.3, 1.0);
        lock (_lutLock)
        {
            if (Math.Abs(_cachedWarmth - clamped) < 0.0001)
                return;

            double rGain, gGain, bGain;
            if (clamped >= 0.0)
            {
                rGain = 1.0;
                gGain = 1.0 - 0.09 * clamped;
                bGain = 1.0 - 0.30 * clamped;
            }
            else
            {
                double cool = -clamped;
                rGain = 1.0 - 0.20 * cool;
                gGain = 1.0 - 0.06 * cool;
                bGain = 1.0;
            }

            for (int i = 0; i < 256; i++)
            {
                _rLut[i] = (byte)Math.Clamp((int)Math.Round(i * rGain), 0, 255);
                _gLut[i] = (byte)Math.Clamp((int)Math.Round(i * gGain), 0, 255);
                _bLut[i] = (byte)Math.Clamp((int)Math.Round(i * bGain), 0, 255);
            }
            _cachedWarmth = clamped;
        }
    }
}
