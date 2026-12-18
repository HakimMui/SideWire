using System.Diagnostics;
using System.IO;
using SideWireWindows.Models;

namespace SideWireWindows.Core;

/// <summary>
/// Hardware-accelerated low-latency HEVC / H.264 encoder for Windows via FFmpeg pipe.
/// Automatically probes NVENC (NVIDIA) -> AMF (AMD) -> QSV (Intel) -> MediaFoundation -> libx264/libx265,
/// outputting raw Annex-B NAL units parsed directly into SideWire Config/Keyframe/P-Frame packets.
/// </summary>
public sealed class VideoEncoder : IDisposable
{
    private readonly VideoCodecOption _codec;
    private readonly Action<EncodedPacket> _onPacket;
    private readonly object _writeLock = new();

    private Process? _ffmpegProcess;
    private Stream? _stdin;
    private Thread? _stdoutThread;
    private volatile bool _running;

    public string ActiveEncoderName { get; }

    public VideoEncoder(
        int inputWidth,
        int inputHeight,
        int outputWidth,
        int outputHeight,
        VideoCodecOption codec,
        int bitrateMbps,
        int fps,
        Action<EncodedPacket> onPacket)
    {
        _codec = codec;
        _onPacket = onPacket;

        string ffmpegPath = LocateFFmpeg()
            ?? throw new FileNotFoundException("ffmpeg.exe tidak ditemukan di folder aplikasi maupun PATH.");

        var (encoderName, encoderArgs) = SelectBestEncoder(ffmpegPath, codec, bitrateMbps, fps);
        ActiveEncoderName = encoderName;

        string scaleFilter = (inputWidth == outputWidth && inputHeight == outputHeight)
            ? "format=nv12"
            : $"scale={outputWidth}:{outputHeight}:flags=bilinear,format=nv12";

        string outputFormat = (codec == VideoCodecOption.HEVC) ? "hevc" : "h264";
        string args =
            $"-hide_banner -loglevel error " +
            $"-f rawvideo -pix_fmt bgra -s {inputWidth}x{inputHeight} -r {fps} -i pipe:0 " +
            $"-vf \"{scaleFilter}\" " +
            $"{encoderArgs} " +
            $"-f {outputFormat} -flush_packets 1 pipe:1";

        var psi = new ProcessStartInfo
        {
            FileName = ffmpegPath,
            Arguments = args,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true
        };

        _ffmpegProcess = Process.Start(psi)
            ?? throw new InvalidOperationException("Gagal menjalankan proses FFmpeg encoder.");

        _stdin = _ffmpegProcess.StandardInput.BaseStream;
        _running = true;

        _stdoutThread = new Thread(ReadAnnexBLoop)
        {
            Name = "SideWire-AnnexBReader",
            Priority = ThreadPriority.Highest,
            IsBackground = true
        };
        _stdoutThread.Start();
    }

    public void EncodeFrame(byte[] bgraBuffer, int length)
    {
        if (!_running) return;
        lock (_writeLock)
        {
            if (!_running || _stdin == null) return;
            try
            {
                _stdin.Write(bgraBuffer, 0, length);
                _stdin.Flush();
            }
            catch
            {
                _running = false;
            }
        }
    }

    private void ReadAnnexBLoop()
    {
        if (_ffmpegProcess == null) return;
        var stdout = _ffmpegProcess.StandardOutput.BaseStream;
        var sw = Stopwatch.StartNew();

        byte[] readChunk = new byte[65536];
        var pending = new MemoryStream(256 * 1024);
        var pendingConfig = new MemoryStream(4096);

        try
        {
            while (_running)
            {
                int n = stdout.Read(readChunk, 0, readChunk.Length);
                if (n <= 0) break;

                pending.Write(readChunk, 0, n);
                byte[] buf = pending.GetBuffer();
                int len = (int)pending.Length;

                int firstStart = FindStartCode(buf, 0, len);
                if (firstStart < 0) continue;

                int cursor = firstStart;
                while (true)
                {
                    int nextStart = FindStartCode(buf, cursor + 4, len);
                    if (nextStart < 0) break;

                    int nalLen = nextStart - cursor;
                    if (nalLen > 4)
                    {
                        byte[] nal = new byte[nalLen];
                        Buffer.BlockCopy(buf, cursor, nal, 0, nalLen);
                        DispatchNalUnit(nal, pendingConfig, (uint)sw.ElapsedMilliseconds);
                    }
                    cursor = nextStart;
                }

                // Keep remainder from cursor..len
                int remaining = len - cursor;
                if (cursor > 0)
                {
                    if (remaining > 0)
                        Buffer.BlockCopy(buf, cursor, buf, 0, remaining);
                    pending.SetLength(remaining);
                }
            }
        }
        catch
        {
            // Stream closed during shutdown
        }
    }

    private void DispatchNalUnit(byte[] nalWithStartCode, MemoryStream pendingConfig, uint ptsMs)
    {
        int headerOffset = (nalWithStartCode.Length >= 4 &&
                            nalWithStartCode[0] == 0 && nalWithStartCode[1] == 0 &&
                            nalWithStartCode[2] == 0 && nalWithStartCode[3] == 1) ? 4 : 3;
        if (headerOffset >= nalWithStartCode.Length) return;

        byte nalHeader = nalWithStartCode[headerOffset];

        if (_codec == VideoCodecOption.HEVC)
        {
            int nalType = (nalHeader >> 1) & 0x3F;
            // VPS (32), SPS (33), PPS (34)
            if (nalType is 32 or 33 or 34)
            {
                pendingConfig.Write(nalWithStartCode, 0, nalWithStartCode.Length);
                return;
            }
            if (nalType is 39 or 40) return; // Skip SEI

            bool isIdr = nalType is 19 or 20 or 21;
            if (isIdr && pendingConfig.Length > 0)
            {
                _onPacket(new EncodedPacket(PacketFrameType.Config, 0, pendingConfig.ToArray()));
                pendingConfig.SetLength(0);
            }

            _onPacket(new EncodedPacket(isIdr ? PacketFrameType.Keyframe : PacketFrameType.PFrame, ptsMs, nalWithStartCode));
        }
        else
        {
            int nalType = nalHeader & 0x1F;
            // SPS (7), PPS (8)
            if (nalType is 7 or 8)
            {
                pendingConfig.Write(nalWithStartCode, 0, nalWithStartCode.Length);
                return;
            }
            if (nalType == 6) return; // Skip SEI

            bool isIdr = nalType == 5;
            if (isIdr && pendingConfig.Length > 0)
            {
                _onPacket(new EncodedPacket(PacketFrameType.Config, 0, pendingConfig.ToArray()));
                pendingConfig.SetLength(0);
            }

            _onPacket(new EncodedPacket(isIdr ? PacketFrameType.Keyframe : PacketFrameType.PFrame, ptsMs, nalWithStartCode));
        }
    }

    private static int FindStartCode(byte[] buf, int start, int length)
    {
        for (int i = start; i <= length - 4; i++)
        {
            if (buf[i] == 0x00 && buf[i + 1] == 0x00 && buf[i + 2] == 0x00 && buf[i + 3] == 0x01)
                return i;
        }
        return -1;
    }

    private static (string Name, string Args) SelectBestEncoder(
        string ffmpegPath,
        VideoCodecOption codec,
        int bitrateMbps,
        int fps)
    {
        int gop = fps * 2;
        string br = $"{bitrateMbps}M";
        string maxBr = $"{bitrateMbps}M";
        string bufSize = $"{Math.Max(2, bitrateMbps / 2)}M";

        var candidates = codec == VideoCodecOption.HEVC
            ? new (string Name, string Args)[]
            {
                ("hevc_nvenc", $"-c:v hevc_nvenc -preset p1 -tune ull -rc cbr -b:v {br} -maxrate {maxBr} -bufsize {bufSize} -bf 0 -g {gop} -zerolatency 1"),
                ("hevc_amf",   $"-c:v hevc_amf -usage ultralowlatency -rc cbr -b:v {br} -maxrate {maxBr} -bf 0 -g {gop}"),
                ("hevc_qsv",   $"-c:v hevc_qsv -preset veryfast -b:v {br} -maxrate {maxBr} -bf 0 -g {gop}"),
                ("hevc_mf",    $"-c:v hevc_mf -rate_control cbr -b:v {br} -g {gop}"),
                ("libx265",    $"-c:v libx265 -preset ultrafast -tune zerolatency -b:v {br} -x265-params keyint={gop}:bframes=0")
            }
            : new (string Name, string Args)[]
            {
                ("h264_nvenc", $"-c:v h264_nvenc -preset p1 -tune ull -rc cbr -b:v {br} -maxrate {maxBr} -bufsize {bufSize} -bf 0 -g {gop} -zerolatency 1"),
                ("h264_amf",   $"-c:v h264_amf -usage ultralowlatency -rc cbr -b:v {br} -maxrate {maxBr} -bf 0 -g {gop}"),
                ("h264_qsv",   $"-c:v h264_qsv -preset veryfast -b:v {br} -maxrate {maxBr} -bf 0 -g {gop}"),
                ("h264_mf",    $"-c:v h264_mf -rate_control cbr -b:v {br} -g {gop}"),
                ("libx264",    $"-c:v libx264 -preset ultrafast -tune zerolatency -b:v {br} -maxrate {maxBr} -bufsize {bufSize} -bf 0 -g {gop}")
            };

        foreach (var candidate in candidates)
        {
            if (ProbeEncoderWorks(ffmpegPath, candidate.Name))
                return candidate;
        }

        return candidates[^1];
    }

    private static bool ProbeEncoderWorks(string ffmpegPath, string encoderName)
    {
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = ffmpegPath,
                Arguments = $"-hide_banner -loglevel error -f lavfi -i color=c=black:s=256x256:d=0.05 -pix_fmt nv12 -c:v {encoderName} -f null -",
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardError = true,
                RedirectStandardOutput = true
            };
            using var proc = Process.Start(psi);
            if (proc == null) return false;
            proc.WaitForExit(2500);
            return proc.HasExited && proc.ExitCode == 0;
        }
        catch
        {
            return false;
        }
    }

    public static string? LocateFFmpeg()
    {
        string baseDir = AppContext.BaseDirectory;
        string[] candidates =
        [
            Path.Combine(baseDir, "ffmpeg.exe"),
            Path.Combine(baseDir, "tools", "ffmpeg.exe"),
            Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "ffmpeg", "bin", "ffmpeg.exe")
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
                var full = Path.Combine(dir.Trim(), "ffmpeg.exe");
                if (File.Exists(full)) return full;
            }
        }
        return null;
    }

    public void Dispose()
    {
        _running = false;
        lock (_writeLock)
        {
            try { _stdin?.Close(); } catch { }
            _stdin = null;
        }

        if (_ffmpegProcess != null)
        {
            try
            {
                if (!_ffmpegProcess.HasExited)
                    _ffmpegProcess.Kill(entireProcessTree: true);
            }
            catch { }
            _ffmpegProcess.Dispose();
            _ffmpegProcess = null;
        }

        if (_stdoutThread is { IsAlive: true })
        {
            _stdoutThread.Join(500);
        }
    }
}
