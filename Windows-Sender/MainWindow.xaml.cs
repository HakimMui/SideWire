using System.ComponentModel;
using System.Windows;
using System.Windows.Media;
using System.Windows.Threading;
using SideWireWindows.Core;
using SideWireWindows.Models;
using SideWireWindows.Network;

namespace SideWireWindows;

public partial class MainWindow : Window
{
    private readonly ADBBridgeManager _adbBridge = new();
    private readonly WiFiDiscoveryManager _wifiDiscovery = new();
    private readonly BuiltInDisplayController _builtInDisplay = new();
    private readonly ColorWarmthProcessor _warmthProcessor = new();
    private readonly TouchInputInjector _touchInjector = new();

    private ScreenCaptureEngine? _captureEngine;
    private VideoEncoder? _encoder;
    private USBStreamClient? _streamClient;

    private List<DisplayOutputInfo> _displays = [];
    private ConnectedAndroidDevice? _usbDevice;
    private DiscoveredWiFiDevice? _wifiDevice;
    private DisplayOutputInfo? _activeDisplay;

    private bool _isStreaming;
    private bool _isBusy;
    private bool _isShuttingDown;
    private double _colorWarmth;
    private string _activeResolutionLabel = "";

    private readonly object _statsLock = new();
    private int _framesInWindow;
    private long _bytesInWindow;
    private readonly DispatcherTimer _statsTimer;

    public MainWindow()
    {
        InitializeComponent();

        PresetCombo.ItemsSource = DisplayPreset.Presets;
        PresetCombo.SelectedIndex = 0;

        CodecCombo.ItemsSource = new[] { VideoCodecOption.HEVC, VideoCodecOption.H264 };
        CodecCombo.SelectedIndex = 0;

        BitrateCombo.ItemsSource = new[] { "15 Mbps", "25 Mbps", "35 Mbps" };
        BitrateCombo.SelectedIndex = 2;

        RefreshDisplays();
        UpdateToolsStatus();

        _statsTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
        _statsTimer.Tick += StatsTimer_Tick;

        _adbBridge.OnDeviceConnected += device =>
        {
            Dispatcher.InvokeAsync(async () =>
            {
                _usbDevice = device;
                SetError(null);
                UpdateIdleUi();
                if (!_isStreaming && !_isBusy && UsbRadio.IsChecked == true && AutoStartUsbCheck.IsChecked == true)
                {
                    await StartExtendAsync();
                }
            });
        };
        _adbBridge.OnDeviceDisconnected += () =>
        {
            Dispatcher.InvokeAsync(async () =>
            {
                _usbDevice = null;
                if (UsbRadio.IsChecked == true && _isStreaming)
                {
                    await StopExtendAsync();
                }
                UpdateIdleUi();
            });
        };
        _adbBridge.StartWatching();

        _wifiDiscovery.OnDeviceChanged += found =>
        {
            Dispatcher.InvokeAsync(() =>
            {
                _wifiDevice = found;
                WifiDetectedText.Text = found != null
                    ? $"Auto-detected: {found.Model} ({found.Ip})"
                    : "Buka SideWire di tablet (Wi-Fi yang sama)";
                WifiDetectedText.Foreground = found != null
                    ? new SolidColorBrush(System.Windows.Media.Color.FromRgb(48, 209, 88))
                    : new SolidColorBrush(System.Windows.Media.Color.FromRgb(160, 160, 168));
                UpdateIdleUi();
            });
        };
        _wifiDiscovery.StartWatching();

        UpdateIdleUi();
    }

    private void UpdateToolsStatus()
    {
        bool hasAdb = _adbBridge.AdbPath != null;
        bool hasFfmpeg = VideoEncoder.LocateFFmpeg() != null;
        ToolsStatusText.Text = (hasAdb, hasFfmpeg) switch
        {
            (true, true) => "ADB & FFmpeg siap",
            (false, true) => "adb.exe tidak ditemukan",
            (true, false) => "ffmpeg.exe tidak ditemukan",
            _ => "adb.exe & ffmpeg.exe tidak ditemukan"
        };
    }

    private void RefreshDisplays()
    {
        _displays = DisplayManager.EnumerateDisplays();
        DisplayCombo.ItemsSource = _displays;
        if (_displays.Count > 0)
        {
            DisplayCombo.SelectedIndex = 0;
        }
    }

    private ConnectionTransport CurrentTransport =>
        WifiRadio.IsChecked == true ? ConnectionTransport.WiFi : ConnectionTransport.USB;

    private string? ResolvedWiFiHost
    {
        get
        {
            string manual = ManualIpBox.Text.Trim();
            if (!string.IsNullOrEmpty(manual)) return manual;
            return _wifiDevice?.Ip;
        }
    }

    private bool CanStart =>
        CurrentTransport == ConnectionTransport.USB ? _usbDevice != null : ResolvedWiFiHost != null;

    private void UpdateIdleUi()
    {
        if (_isStreaming || _isBusy) return;

        if (CurrentTransport == ConnectionTransport.USB)
        {
            StatusText.Text = _usbDevice != null
                ? $"Ready — {_usbDevice.Model} (USB)"
                : "Waiting for Huawei / Android Tablet (USB)";
        }
        else
        {
            StatusText.Text = _wifiDevice != null
                ? $"Ready — {_wifiDevice.Model} ({_wifiDevice.Ip})"
                : (ResolvedWiFiHost != null ? $"Ready — Wi-Fi {ResolvedWiFiHost}" : "Waiting for tablet on Wi-Fi");
        }

        StartStopButton.Content = "Start Extend";
        StartStopButton.Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(10, 132, 255));
        StartStopButton.IsEnabled = CanStart;
        SetControlsEditable(true);
    }

    private void SetControlsEditable(bool editable)
    {
        UsbRadio.IsEnabled = editable;
        WifiRadio.IsEnabled = editable;
        ManualIpBox.IsEnabled = editable;
        DisplayCombo.IsEnabled = editable;
        AutoResolutionCheck.IsEnabled = editable;
        PresetCombo.IsEnabled = editable;
        LandscapeRadio.IsEnabled = editable;
        PortraitRadio.IsEnabled = editable;
        CodecCombo.IsEnabled = editable;
        BitrateCombo.IsEnabled = editable;
    }

    private void SetError(string? message)
    {
        if (string.IsNullOrWhiteSpace(message))
        {
            ErrorText.Text = "";
            ErrorText.Visibility = Visibility.Collapsed;
        }
        else
        {
            ErrorText.Text = message;
            ErrorText.Visibility = Visibility.Visible;
        }
    }

    private (int Width, int Height) ResolveTargetResolution(DisplayOutputInfo display)
    {
        bool portrait = PortraitRadio.IsChecked == true;
        int baseW, baseH;

        if (AutoResolutionCheck.IsChecked == true)
        {
            var detected = CurrentTransport == ConnectionTransport.USB
                ? _usbDevice?.LandscapeSize
                : (_wifiDevice?.LandscapeSize ?? _usbDevice?.LandscapeSize);

            if (detected is { } size)
            {
                baseW = size.Width;
                baseH = size.Height;
            }
            else
            {
                baseW = display.Width;
                baseH = display.Height;
            }
        }
        else if (PresetCombo.SelectedItem is DisplayPreset preset)
        {
            baseW = preset.Width;
            baseH = preset.Height;
        }
        else
        {
            baseW = display.Width;
            baseH = display.Height;
        }

        int finalW = portrait ? Math.Min(baseW, baseH) : Math.Max(baseW, baseH);
        int finalH = portrait ? Math.Max(baseW, baseH) : Math.Min(baseW, baseH);
        return (finalW & ~1, finalH & ~1);
    }

    private int SelectedBitrateMbps => BitrateCombo.SelectedIndex switch
    {
        0 => 15,
        1 => 25,
        _ => 35
    };

    private async Task StartExtendAsync()
    {
        if (_isStreaming || _isBusy) return;
        if (DisplayCombo.SelectedItem is not DisplayOutputInfo selectedDisplay)
        {
            SetError("Pilih target display terlebih dahulu.");
            return;
        }

        string targetHost;
        if (CurrentTransport == ConnectionTransport.USB)
        {
            if (_usbDevice == null)
            {
                SetError("Tidak ada tablet USB yang terdeteksi.");
                return;
            }
            targetHost = "127.0.0.1";
        }
        else
        {
            var host = ResolvedWiFiHost;
            if (host == null)
            {
                SetError("Tablet Wi-Fi belum ditemukan. Buka SideWire di tablet atau isi IP-nya.");
                return;
            }
            targetHost = host;
        }

        _isBusy = true;
        SetError(null);
        SetControlsEditable(false);
        StartStopButton.IsEnabled = false;
        StartStopButton.Content = "Connecting…";

        var codec = CodecCombo.SelectedItem is VideoCodecOption c ? c : VideoCodecOption.HEVC;
        int bitrateMbps = SelectedBitrateMbps;
        var (outW, outH) = ResolveTargetResolution(selectedDisplay);
        bool portrait = PortraitRadio.IsChecked == true;

        try
        {
            // Optionally adjust virtual display resolution/orientation on Windows
            if (selectedDisplay.IsLikelyVirtual)
            {
                DisplayManager.TryApplyResolutionAndOrientation(selectedDisplay.DeviceName, outW, outH, portrait);
                RefreshDisplays();
                selectedDisplay = _displays.FirstOrDefault(d => d.DeviceName == selectedDisplay.DeviceName) ?? selectedDisplay;
            }

            if (CurrentTransport == ConnectionTransport.USB && _usbDevice != null)
            {
                StatusText.Text = "Menyiapkan ADB & meluncurkan Receiver…";
                string serial = _usbDevice.Serial;
                await Task.Run(() => _adbBridge.SetupForwardAndLaunch(serial, 27183));
            }

            StatusText.Text = $"Menghubungkan ke {targetHost}:27183…";
            var client = new USBStreamClient();
            int maxAttempts = CurrentTransport == ConnectionTransport.USB ? 12 : 2;
            int timeoutMs = CurrentTransport == ConnectionTransport.USB ? 800 : 2000;

            Exception? lastEx = null;
            bool connected = false;
            for (int attempt = 0; attempt < maxAttempts; attempt++)
            {
                try
                {
                    await client.ConnectAsync(targetHost, 27183, outW, outH, codec, timeoutMs);
                    connected = true;
                    break;
                }
                catch (Exception ex)
                {
                    lastEx = ex;
                    await Task.Delay(250);
                }
            }

            if (!connected)
            {
                client.Dispose();
                throw lastEx ?? new InvalidOperationException("Gagal terhubung ke Android Receiver.");
            }

            _activeDisplay = selectedDisplay;

            client.OnBytesSent = (bytes, frameType) =>
            {
                lock (_statsLock)
                {
                    _bytesInWindow += bytes;
                    if (frameType is PacketFrameType.Keyframe or PacketFrameType.PFrame)
                        _framesInWindow++;
                }
            };
            client.OnDisconnect = reason =>
            {
                Dispatcher.InvokeAsync(async () =>
                {
                    SetError(reason);
                    await StopExtendAsync();
                });
            };
            client.OnTouchEvent = packet =>
            {
                bool enabled = true;
                Dispatcher.Invoke(() => enabled = TouchEnabledCheck.IsChecked == true);
                if (enabled && _activeDisplay != null)
                {
                    _touchInjector.HandleTouch(packet, _activeDisplay);
                }
            };
            client.OnKeyEvent = packet =>
            {
                bool enabled = true;
                Dispatcher.Invoke(() => enabled = TouchEnabledCheck.IsChecked == true);
                if (enabled)
                {
                    _touchInjector.HandleKey(packet);
                }
            };
            _streamClient = client;

            StatusText.Text = "Memulai Hardware Video Encoder…";
            var encoder = await Task.Run(() => new VideoEncoder(
                selectedDisplay.Width,
                selectedDisplay.Height,
                outW,
                outH,
                codec,
                bitrateMbps,
                60,
                packet => client.Send(packet)));
            _encoder = encoder;

            var capture = new ScreenCaptureEngine(
                selectedDisplay,
                60,
                (bgra, w, h, _) =>
                {
                    double warmth = Volatile.Read(ref _colorWarmth);
                    if (Math.Abs(warmth) >= 0.005)
                    {
                        _warmthProcessor.ApplyInPlace(bgra, w, h, warmth);
                    }
                    encoder.EncodeFrame(bgra, w * h * 4);
                },
                err =>
                {
                    Dispatcher.InvokeAsync(async () =>
                    {
                        SetError(err);
                        await StopExtendAsync();
                    });
                });
            capture.Start();
            _captureEngine = capture;

            if (TabletOnlyCheck.IsChecked == true)
            {
                _builtInDisplay.EnableTabletOnly(selectedDisplay, _displays);
            }

            _activeResolutionLabel = $"{outW}×{outH} • {encoder.ActiveEncoderName}";
            _isBusy = false;
            _isStreaming = true;

            StartStopButton.Content = "Stop Extend";
            StartStopButton.Background = new SolidColorBrush(System.Windows.Media.Color.FromRgb(255, 69, 58));
            StartStopButton.IsEnabled = true;
            StatusText.Text = $"Connected • {_activeResolutionLabel}";

            lock (_statsLock)
            {
                _framesInWindow = 0;
                _bytesInWindow = 0;
            }
            _statsTimer.Start();
        }
        catch (Exception ex)
        {
            _isBusy = false;
            SetError(ex.Message);
            await StopExtendAsync();
        }
    }

    private async Task StopExtendAsync()
    {
        _statsTimer.Stop();
        _builtInDisplay.RestoreDisplays();

        var cap = _captureEngine;
        _captureEngine = null;
        if (cap != null)
        {
            await Task.Run(() => cap.Dispose());
        }

        var enc = _encoder;
        _encoder = null;
        if (enc != null)
        {
            await Task.Run(() => enc.Dispose());
        }

        if (_streamClient != null)
        {
            _streamClient.OnDisconnect = null;
            _streamClient.OnBytesSent = null;
            _streamClient.OnTouchEvent = null;
            _streamClient.OnKeyEvent = null;
            _streamClient.Dispose();
            _streamClient = null;
        }

        _activeDisplay = null;
        _isStreaming = false;
        _isBusy = false;
        UpdateIdleUi();
    }

    private void StatsTimer_Tick(object? sender, EventArgs e)
    {
        if (!_isStreaming) return;
        int fps;
        long bytes;
        lock (_statsLock)
        {
            fps = _framesInWindow;
            bytes = _bytesInWindow;
            _framesInWindow = 0;
            _bytesInWindow = 0;
        }
        double mbps = (bytes * 8.0) / 1_000_000.0;
        StatusText.Text = $"Connected • {_activeResolutionLabel} • {fps} FPS • {mbps:F1} Mbps";
    }

    // --- UI Event Handlers ---

    private async void StartStopButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isStreaming)
            await StopExtendAsync();
        else
            await StartExtendAsync();
    }

    private void Transport_Changed(object sender, RoutedEventArgs e)
    {
        if (WifiPanel == null) return;
        WifiPanel.Visibility = WifiRadio.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
        UpdateIdleUi();
    }

    private void ManualIpBox_TextChanged(object sender, System.Windows.Controls.TextChangedEventArgs e)
    {
        UpdateIdleUi();
    }

    private void RefreshDisplays_Click(object sender, RoutedEventArgs e)
    {
        RefreshDisplays();
    }

    private void AutoResolution_Changed(object sender, RoutedEventArgs e)
    {
        if (PresetCombo == null) return;
        PresetCombo.Visibility = AutoResolutionCheck.IsChecked == true ? Visibility.Collapsed : Visibility.Visible;
    }

    private void TabletOnly_Changed(object sender, RoutedEventArgs e)
    {
        if (!_isStreaming || _activeDisplay == null) return;
        if (TabletOnlyCheck.IsChecked == true)
            _builtInDisplay.EnableTabletOnly(_activeDisplay, _displays);
        else
            _builtInDisplay.RestoreDisplays();
    }

    private void WarmthSlider_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        Volatile.Write(ref _colorWarmth, e.NewValue);
        if (WarmthValueText != null)
        {
            WarmthValueText.Text = $"{(int)Math.Round(e.NewValue * 100)}%";
        }
        _captureEngine?.RequestImmediateFrame();
    }

    private void WarmthNative_Click(object sender, RoutedEventArgs e) => WarmthSlider.Value = 0.0;
    private void WarmthWarm_Click(object sender, RoutedEventArgs e) => WarmthSlider.Value = 0.35;
    private void WarmthTrueTone_Click(object sender, RoutedEventArgs e) => WarmthSlider.Value = 0.65;

    private void QuitButton_Click(object sender, RoutedEventArgs e)
    {
        ((App)System.Windows.Application.Current).ExitApplication();
    }

    private void Window_Closing(object? sender, CancelEventArgs e)
    {
        if (!_isShuttingDown)
        {
            // Hide to System Tray on close button, matching macOS MenuBarExtra behavior
            e.Cancel = true;
            Hide();
        }
    }

    public void ForceShutdownCleanup()
    {
        _isShuttingDown = true;
        _adbBridge.Dispose();
        _wifiDiscovery.Dispose();
        _builtInDisplay.Dispose();
        _captureEngine?.Dispose();
        _encoder?.Dispose();
        _streamClient?.Dispose();
    }
}
