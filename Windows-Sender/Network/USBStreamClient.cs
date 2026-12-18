using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.IO;
using System.Net;
using System.Net.Sockets;
using SideWireWindows.Models;

namespace SideWireWindows.Network;

/// <summary>
/// Full-duplex low-latency TCP client for SideWire Windows Sender.
/// Uses exact same binary framing protocol as macOS-Sender ("SIDE", 12-byte video packets, "TOUC", "KEYB").
/// </summary>
public sealed class USBStreamClient : IDisposable
{
    private Socket? _socket;
    private readonly object _fdLock = new();
    private volatile bool _isConnected;

    private BlockingCollection<EncodedPacket>? _sendQueue;
    private Thread? _sendThread;
    private Thread? _recvThread;

    public Action<string>? OnDisconnect;
    public Action<int, PacketFrameType>? OnBytesSent;
    public Action<TouchEventPacket>? OnTouchEvent;
    public Action<KeyEventPacket>? OnKeyEvent;

    public async Task ConnectAsync(
        string host,
        int port,
        int width,
        int height,
        VideoCodecOption codec,
        int timeoutMs = 2000)
    {
        Disconnect();

        if (!IPAddress.TryParse(host, out var ip))
            throw new ArgumentException($"Alamat IP tidak valid: {host}");

        var sock = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp)
        {
            NoDelay = true,
            SendBufferSize = 1024 * 1024,
            SendTimeout = 3000
        };

        using var cts = new CancellationTokenSource(timeoutMs);
        try
        {
            await sock.ConnectAsync(new IPEndPoint(ip, port), cts.Token);
        }
        catch (OperationCanceledException)
        {
            sock.Dispose();
            throw new TimeoutException($"Timeout menghubungkan ke {host}:{port}. Pastikan SideWire terbuka di tablet.");
        }
        catch
        {
            sock.Dispose();
            throw;
        }

        // Send 16-byte Handshake Header: "SIDE" + Width + Height + Codec (Big-Endian)
        byte[] handshake = new byte[16];
        handshake[0] = 0x53; // 'S'
        handshake[1] = 0x49; // 'I'
        handshake[2] = 0x44; // 'D'
        handshake[3] = 0x45; // 'E'
        BinaryPrimitives.WriteUInt32BigEndian(handshake.AsSpan(4, 4), (uint)width);
        BinaryPrimitives.WriteUInt32BigEndian(handshake.AsSpan(8, 4), (uint)height);
        BinaryPrimitives.WriteUInt32BigEndian(handshake.AsSpan(12, 4), (uint)codec);

        if (!WriteAll(sock, handshake))
        {
            sock.Dispose();
            throw new IOException("Gagal mengirim 16-byte handshake ke Android Receiver.");
        }

        lock (_fdLock)
        {
            _socket = sock;
            _isConnected = true;
        }

        _sendQueue = new BlockingCollection<EncodedPacket>(new ConcurrentQueue<EncodedPacket>());
        _sendThread = new Thread(SendLoop)
        {
            Name = "SideWire-TCPSend",
            Priority = ThreadPriority.Highest,
            IsBackground = true
        };
        _sendThread.Start();

        _recvThread = new Thread(() => RecvLoop(sock))
        {
            Name = "SideWire-TCPRecv",
            Priority = ThreadPriority.AboveNormal,
            IsBackground = true
        };
        _recvThread.Start();
    }

    public void Send(EncodedPacket packet)
    {
        if (!_isConnected) return;
        try
        {
            _sendQueue?.Add(packet);
        }
        catch
        {
        }
    }

    private void SendLoop()
    {
        var queue = _sendQueue;
        if (queue == null) return;

        byte[] header = new byte[12];
        try
        {
            foreach (var packet in queue.GetConsumingEnumerable())
            {
                Socket? sock;
                lock (_fdLock) { sock = _isConnected ? _socket : null; }
                if (sock == null) break;

                BinaryPrimitives.WriteUInt32BigEndian(header.AsSpan(0, 4), (uint)packet.FrameType);
                BinaryPrimitives.WriteUInt32BigEndian(header.AsSpan(4, 4), packet.PtsMs);
                BinaryPrimitives.WriteUInt32BigEndian(header.AsSpan(8, 4), (uint)packet.AnnexBData.Length);

                if (WriteAll(sock, header) && WriteAll(sock, packet.AnnexBData))
                {
                    OnBytesSent?.Invoke(12 + packet.AnnexBData.Length, packet.FrameType);
                }
                else
                {
                    Disconnect();
                    OnDisconnect?.Invoke("Koneksi TCP terputus.");
                    break;
                }
            }
        }
        catch
        {
        }
    }

    private void RecvLoop(Socket sock)
    {
        byte[] buffer = new byte[16];
        try
        {
            while (_isConnected)
            {
                int offset = 0;
                while (offset < 16)
                {
                    int n = sock.Receive(buffer, offset, 16 - offset, SocketFlags.None);
                    if (n <= 0) return;
                    offset += n;
                }

                // "TOUC" (0x54 0x4F 0x55 0x43) or "KEYB" (0x4B 0x45 0x59 0x42)
                if (buffer[0] == 0x54 && buffer[1] == 0x4F && buffer[2] == 0x55 && buffer[3] == 0x43)
                {
                    var kind = (TouchEventKind)buffer[4];
                    float x = BinaryPrimitives.ReadSingleBigEndian(buffer.AsSpan(8, 4));
                    float y = BinaryPrimitives.ReadSingleBigEndian(buffer.AsSpan(12, 4));
                    OnTouchEvent?.Invoke(new TouchEventPacket(kind, x, y));
                }
                else if (buffer[0] == 0x4B && buffer[1] == 0x45 && buffer[2] == 0x59 && buffer[3] == 0x42)
                {
                    byte keyType = buffer[4];
                    uint code = BinaryPrimitives.ReadUInt32BigEndian(buffer.AsSpan(8, 4));
                    if (keyType == 1)
                        OnKeyEvent?.Invoke(new KeyEventPacket(true, code));
                    else if (keyType == 2)
                        OnKeyEvent?.Invoke(new KeyEventPacket(false, code));
                }
            }
        }
        catch
        {
        }
    }

    private static bool WriteAll(Socket sock, byte[] data)
    {
        int total = 0;
        while (total < data.Length)
        {
            try
            {
                int sent = sock.Send(data, total, data.Length - total, SocketFlags.None);
                if (sent <= 0) return false;
                total += sent;
            }
            catch
            {
                return false;
            }
        }
        return true;
    }

    public void Disconnect()
    {
        Socket? sockToClose;
        lock (_fdLock)
        {
            _isConnected = false;
            sockToClose = _socket;
            _socket = null;
        }

        try { _sendQueue?.CompleteAdding(); } catch { }
        if (sockToClose != null)
        {
            try { sockToClose.Shutdown(SocketShutdown.Both); } catch { }
            try { sockToClose.Close(); } catch { }
            sockToClose.Dispose();
        }
        _sendQueue?.Dispose();
        _sendQueue = null;
    }

    public void Dispose()
    {
        Disconnect();
    }
}
