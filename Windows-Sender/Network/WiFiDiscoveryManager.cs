using System.Net;
using System.Net.Sockets;
using System.Text;
using SideWireWindows.Models;

namespace SideWireWindows.Network;

/// <summary>
/// Discovers SideWire Android Receivers on local Wi-Fi via UDP broadcast on port 27184.
/// </summary>
public sealed class WiFiDiscoveryManager : IDisposable
{
    private const int DiscoveryPort = 27184;
    private static readonly byte[] RequestBytes = Encoding.UTF8.GetBytes("SIDEWIRE_DISCOVER");

    private CancellationTokenSource? _cts;
    private DiscoveredWiFiDevice? _currentDevice;
    private int _missedPolls;

    public event Action<DiscoveredWiFiDevice?>? OnDeviceChanged;

    public void StartWatching()
    {
        StopWatching();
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

    private async Task PollLoopAsync(CancellationToken token)
    {
        while (!token.IsCancellationRequested)
        {
            ProbeOnce();
            try
            {
                await Task.Delay(2000, token);
            }
            catch (OperationCanceledException)
            {
                break;
            }
        }
    }

    private void ProbeOnce()
    {
        try
        {
            using var udp = new UdpClient();
            udp.EnableBroadcast = true;
            udp.Client.ReceiveTimeout = 600;

            udp.Send(RequestBytes, RequestBytes.Length, new IPEndPoint(IPAddress.Broadcast, DiscoveryPort));

            var remoteEp = new IPEndPoint(IPAddress.Any, 0);
            byte[] resp = udp.Receive(ref remoteEp);
            string text = Encoding.UTF8.GetString(resp).Trim();
            string[] parts = text.Split('|');

            if (parts.Length >= 2 && parts[0] == "SIDEWIRE_HERE")
            {
                string ip = remoteEp.Address.ToString();
                string model = string.IsNullOrWhiteSpace(parts[1]) ? "Android Tablet" : parts[1];
                int? w = parts.Length >= 3 && int.TryParse(parts[2], out var pw) ? pw : null;
                int? h = parts.Length >= 4 && int.TryParse(parts[3], out var ph) ? ph : null;

                var found = new DiscoveredWiFiDevice(ip, model, w, h);
                _missedPolls = 0;
                if (found != _currentDevice)
                {
                    _currentDevice = found;
                    OnDeviceChanged?.Invoke(found);
                }
                return;
            }
        }
        catch
        {
            // Timeout or no device on LAN
        }

        _missedPolls++;
        if (_missedPolls >= 3 && _currentDevice != null)
        {
            _currentDevice = null;
            OnDeviceChanged?.Invoke(null);
        }
    }

    public void Dispose()
    {
        StopWatching();
    }
}
