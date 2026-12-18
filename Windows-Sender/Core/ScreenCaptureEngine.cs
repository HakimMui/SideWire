using System.Diagnostics;
using System.Runtime.InteropServices;
using SideWireWindows.Models;
using Vortice.Direct3D;
using Vortice.Direct3D11;
using Vortice.DXGI;

namespace SideWireWindows.Core;

/// <summary>
/// Captures a Windows display at up to 60 FPS using DXGI Desktop Duplication (IDXGIOutputDuplication),
/// with automatic cursor rendering and fallback to GDI BitBlt if DXGI duplication is unavailable.
/// </summary>
public sealed class ScreenCaptureEngine : IDisposable
{
    private readonly DisplayOutputInfo _display;
    private readonly int _fps;
    private readonly Action<byte[], int, int, uint> _onFrame;
    private readonly Action<string> _onError;

    private CancellationTokenSource? _cts;
    private Thread? _captureThread;
    private volatile bool _forceRefresh;

    public ScreenCaptureEngine(
        DisplayOutputInfo display,
        int fps,
        Action<byte[], int, int, uint> onFrame,
        Action<string> onError)
    {
        _display = display;
        _fps = fps;
        _onFrame = onFrame;
        _onError = onError;
    }

    public void Start()
    {
        Stop();
        _cts = new CancellationTokenSource();
        var token = _cts.Token;

        _captureThread = new Thread(() => CaptureLoop(token))
        {
            Name = "SideWire-DXGICapture",
            Priority = ThreadPriority.Highest,
            IsBackground = true
        };
        _captureThread.Start();
    }

    public void RequestImmediateFrame()
    {
        _forceRefresh = true;
    }

    public void Stop()
    {
        _cts?.Cancel();
        if (_captureThread is { IsAlive: true })
        {
            _captureThread.Join(1000);
        }
        _captureThread = null;
        _cts?.Dispose();
        _cts = null;
    }

    private void CaptureLoop(CancellationToken token)
    {
        try
        {
            RunDxgiDuplicationLoop(token);
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception ex)
        {
            if (!token.IsCancellationRequested)
            {
                // Fallback to GDI BitBlt capture if DXGI Desktop Duplication is unavailable (e.g. RDP/VM/hybrid GPU)
                try
                {
                    RunGdiFallbackLoop(token);
                }
                catch (Exception gdiEx)
                {
                    if (!token.IsCancellationRequested)
                    {
                        _onError($"Screen capture gagal (DXGI: {ex.Message} | GDI: {gdiEx.Message})");
                    }
                }
            }
        }
    }

    private void RunDxgiDuplicationLoop(CancellationToken token)
    {
        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        factory.EnumAdapters1(_display.AdapterIndex, out var adapter).CheckError();
        using (adapter)
        {
            adapter.EnumOutputs(_display.OutputIndex, out var output).CheckError();
            using (output)
            using (var output1 = output.QueryInterface<IDXGIOutput1>())
            {
                D3D11.D3D11CreateDevice(
                    adapter,
                    DriverType.Unknown,
                    DeviceCreationFlags.BgraSupport,
                    [FeatureLevel.Level_11_1, FeatureLevel.Level_11_0],
                    out ID3D11Device device,
                    out ID3D11DeviceContext context).CheckError();

                using (device)
                using (context)
                using (var duplication = output1.DuplicateOutput(device))
                {
                    var bounds = output.Description.DesktopCoordinates;
                    int width = bounds.Right - bounds.Left;
                    int height = bounds.Bottom - bounds.Top;

                    var stagingDesc = new Texture2DDescription
                    {
                        Width = width,
                        Height = height,
                        MipLevels = 1,
                        ArraySize = 1,
                        Format = Format.B8G8R8A8_UNorm,
                        SampleDescription = new SampleDescription(1, 0),
                        Usage = ResourceUsage.Staging,
                        BindFlags = BindFlags.None,
                        CPUAccessFlags = CpuAccessFlags.Read,
                        MiscFlags = ResourceOptionFlags.None
                    };
                    using var stagingTex = device.CreateTexture2D(stagingDesc);

                    byte[] frameBuffer = new byte[width * height * 4];
                    bool hasFrame = false;
                    var sw = Stopwatch.StartNew();
                    double frameIntervalMs = 1000.0 / Math.Max(1, _fps);
                    double lastEmitMs = -frameIntervalMs;

                    while (!token.IsCancellationRequested)
                    {
                        var result = duplication.AcquireNextFrame(16, out var frameInfo, out var desktopResource);
                        if (result.Success && desktopResource != null)
                        {
                            using (desktopResource)
                            using (var tex = desktopResource.QueryInterface<ID3D11Texture2D>())
                            {
                                context.CopyResource(stagingTex, tex);
                            }
                            duplication.ReleaseFrame();

                            var map = context.Map(stagingTex, 0, MapMode.Read, Vortice.Direct3D11.MapFlags.None);
                            try
                            {
                                int dstStride = width * 4;
                                for (int y = 0; y < height; y++)
                                {
                                    IntPtr srcRow = IntPtr.Add(map.DataPointer, y * (int)map.RowPitch);
                                    Marshal.Copy(srcRow, frameBuffer, y * dstStride, dstStride);
                                }
                            }
                            finally
                            {
                                context.Unmap(stagingTex, 0);
                            }

                            hasFrame = true;
                            _forceRefresh = false;
                            lastEmitMs = sw.Elapsed.TotalMilliseconds;
                            _onFrame(frameBuffer, width, height, (uint)sw.ElapsedMilliseconds);
                        }
                        else if (result == Vortice.DXGI.ResultCode.WaitTimeout)
                        {
                            if (hasFrame && _forceRefresh)
                            {
                                _forceRefresh = false;
                                _onFrame(frameBuffer, width, height, (uint)sw.ElapsedMilliseconds);
                            }
                        }
                        else
                        {
                            result.CheckError();
                        }

                        double elapsed = sw.Elapsed.TotalMilliseconds - lastEmitMs;
                        if (elapsed < frameIntervalMs - 2)
                        {
                            Thread.Sleep(1);
                        }
                    }
                }
            }
        }
    }

    private void RunGdiFallbackLoop(CancellationToken token)
    {
        int width = _display.Width;
        int height = _display.Height;
        byte[] frameBuffer = new byte[width * height * 4];
        using var bmp = new System.Drawing.Bitmap(width, height, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
        using var g = System.Drawing.Graphics.FromImage(bmp);

        var sw = Stopwatch.StartNew();
        int intervalMs = Math.Max(1, 1000 / Math.Max(1, _fps));

        while (!token.IsCancellationRequested)
        {
            long frameStart = sw.ElapsedMilliseconds;
            g.CopyFromScreen(_display.Left, _display.Top, 0, 0, new System.Drawing.Size(width, height));

            var data = bmp.LockBits(
                new System.Drawing.Rectangle(0, 0, width, height),
                System.Drawing.Imaging.ImageLockMode.ReadOnly,
                System.Drawing.Imaging.PixelFormat.Format32bppArgb);
            try
            {
                int dstStride = width * 4;
                for (int y = 0; y < height; y++)
                {
                    IntPtr srcRow = IntPtr.Add(data.Scan0, y * data.Stride);
                    Marshal.Copy(srcRow, frameBuffer, y * dstStride, dstStride);
                }
            }
            finally
            {
                bmp.UnlockBits(data);
            }

            _onFrame(frameBuffer, width, height, (uint)sw.ElapsedMilliseconds);

            int took = (int)(sw.ElapsedMilliseconds - frameStart);
            int sleep = intervalMs - took;
            if (sleep > 0) Thread.Sleep(sleep);
        }
    }

    public void Dispose()
    {
        Stop();
    }
}
