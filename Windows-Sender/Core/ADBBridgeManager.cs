using System.Diagnostics;
using System.IO;
using SideWireWindows.Models;

namespace SideWireWindows.Core;

/// <summary>
/// Watches USB-connected Android/Huawei tablets via `adb.exe`, queries resolution (`wm size`),
/// configures `adb forward tcp:27183 tcp:27183`, and launches SideWire Receiver automatically.
/// </summary>
public sealed class ADBBridgeManager : IDisposable
{
    public string? AdbPath { get; }

    private CancellationTokenSource? _cts;
    private ConnectedAndroidDevice? _currentDevice;

    public event Action<ConnectedAndroidDevice>? OnDeviceConnected;
    public event Action? OnDeviceDisconnected;

    public ADBBridgeManager()
    {
        AdbPath = LocateAdb();
    }

    public void StartWatching()
    {
        StopWatching();
        if (AdbPath == null) return;

        _cts = new CancellationTokenSource();
        var token = _cts.Token;
        _ = Task.Run(() => PollLoopAsync(token), token);
    }

    public void StopWatching()
    {
        _cts?.Cancel();
        _cts?.Dispose();
        _cts = null;
    }

    public void SetupForwardAndLaunch(string serial, int port = 27183)
    {
        var (code, _, stderr) = RunAdb($"-s {serial} forward tcp:{port} tcp:{port}");
        if (code != 0)
        {
            throw new InvalidOperationException($"adb forward gagal: {stderr}");
        }
        _ = RunAdb($"-s {serial} shell am start -n com.sidewire.receiver/.MainActivity");
    }

    private async Task PollLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            PollDevices();
            try
            {
                await Task.Delay(1500, token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    private void PollDevices()
    {
        var (exitCode, stdout, _) = RunAdb("devices");
        if (exitCode != 0) return;

        string? readySerial = stdout
            .Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries)
            .Skip(1)
            .Select(line => line.Trim().Split(['\t', ' '], StringSplitOptions.RemoveEmptyEntries))
            .Where(parts => parts.Length >= 2 && parts[1] == "device")
            .Select(parts => parts[0])
            .FirstOrDefault();

        if (readySerial != null)
        {
            if (_currentDevice?.Serial != readySerial)
            {
                string model = QueryModel(readySerial);
                var (w, h) = QueryPhysicalSize(readySerial);
                var device = new ConnectedAndroidDevice(readySerial, model, w, h);
                _currentDevice = device;
                OnDeviceConnected?.Invoke(device);
            }
        }
        else if (_currentDevice != null)
        {
            _currentDevice = null;
            OnDeviceDisconnected?.Invoke();
        }
    }

    private string QueryModel(string serial)
    {
        var (_, stdout, _) = RunAdb($"-s {serial} shell getprop ro.product.model");
        string cleaned = stdout.Trim();
        return string.IsNullOrEmpty(cleaned) ? "Android Tablet" : cleaned;
    }

    private (int? Width, int? Height) QueryPhysicalSize(string serial)
    {
        var (_, stdout, _) = RunAdb($"-s {serial} shell wm size");
        foreach (var line in stdout.Split(['\r', '\n'], StringSplitOptions.RemoveEmptyEntries))
        {
            if (!line.Contains("Physical size:")) continue;
            var rhs = line.Split(':').LastOrDefault()?.Trim();
            var dims = rhs?.Split('x');
            if (dims is { Length: 2 } && int.TryParse(dims[0], out var w) && int.TryParse(dims[1], out var h))
            {
                return (w, h);
            }
        }
        return (null, null);
    }

    private (int ExitCode, string Stdout, string Stderr) RunAdb(string arguments)
    {
        if (AdbPath == null) return (-1, "", "adb.exe not found");

        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = AdbPath,
                Arguments = arguments,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            using var proc = Process.Start(psi);
            if (proc == null) return (-1, "", "Failed to start adb");

            string stdout = proc.StandardOutput.ReadToEnd();
            string stderr = proc.StandardError.ReadToEnd();
            proc.WaitForExit(4000);
            return (proc.HasExited ? proc.ExitCode : -1, stdout, stderr);
        }
        catch (Exception ex)
        {
            return (-1, "", ex.Message);
        }
    }

    public static string? LocateAdb()
    {
        string baseDir = AppContext.BaseDirectory;
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        string[] candidates =
        [
            Path.Combine(baseDir, "adb.exe"),
            Path.Combine(baseDir, "tools", "adb.exe"),
            Path.Combine(localAppData, "Android", "Sdk", "platform-tools", "adb.exe")
        ];

        foreach (var path in candidates)
        {
            if (File.Exists(path)) return path;
        }

        string? pathEnv = Environment.GetEnvironmentVariable("PATH");
        if (!string.IsNullOrEmpty(pathEnv))
        {
            foreach (var dir in pathEnv.Split(Path.PathSeparator))
            {
                var full = Path.Combine(dir.Trim(), "adb.exe");
                if (File.Exists(full)) return full;
            }
        }
        return null;
    }

    public void Dispose()
    {
        StopWatching();
    }
}
