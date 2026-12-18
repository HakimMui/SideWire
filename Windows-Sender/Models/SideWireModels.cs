namespace SideWireWindows.Models;

public enum ConnectionTransport
{
    USB,
    WiFi
}

public enum VideoCodecOption : uint
{
    H264 = 1,
    HEVC = 2
}

public enum PacketFrameType : uint
{
    Config = 0,
    Keyframe = 1,
    PFrame = 2
}

public enum TouchEventKind : byte
{
    Down = 1,
    Drag = 2,
    Up = 3,
    RightClick = 4,
    Scroll = 5,
    Move = 6,
    Zoom = 7
}

public readonly record struct TouchEventPacket(TouchEventKind Kind, float X, float Y);

public readonly record struct KeyEventPacket(bool IsUnicode, uint Code);

public readonly record struct EncodedPacket(PacketFrameType FrameType, uint PtsMs, byte[] AnnexBData);

public sealed record DisplayPreset(string Id, string Label, int Width, int Height)
{
    public override string ToString() => Label;

    public static readonly DisplayPreset[] Presets =
    [
        new("1920x1200", "1920×1200 (MatePad T10s / 16:10)", 1920, 1200),
        new("2000x1200", "2000×1200 (MatePad 10.4\")", 2000, 1200),
        new("2560x1600", "2560×1600 (MatePad 11\")", 2560, 1600),
        new("2800x1840", "2800×1840 (MatePad 11.5\" S / Pro)", 2800, 1840),
        new("1920x1080", "1920×1080 (Full HD 16:9)", 1920, 1080),
        new("2560x1440", "2560×1440 (QHD 16:9)", 2560, 1440)
    ];
}

public sealed record ConnectedAndroidDevice(
    string Serial,
    string Model,
    int? PhysicalWidth,
    int? PhysicalHeight)
{
    public (int Width, int Height)? LandscapeSize =>
        PhysicalWidth is > 0 && PhysicalHeight is > 0
            ? (Math.Max(PhysicalWidth.Value, PhysicalHeight.Value), Math.Min(PhysicalWidth.Value, PhysicalHeight.Value))
            : null;
}

public sealed record DiscoveredWiFiDevice(
    string Ip,
    string Model,
    int? PhysicalWidth,
    int? PhysicalHeight)
{
    public (int Width, int Height)? LandscapeSize =>
        PhysicalWidth is > 0 && PhysicalHeight is > 0
            ? (Math.Max(PhysicalWidth.Value, PhysicalHeight.Value), Math.Min(PhysicalWidth.Value, PhysicalHeight.Value))
            : null;
}

public sealed record DisplayOutputInfo(
    int AdapterIndex,
    int OutputIndex,
    string DeviceName,
    string FriendlyName,
    int Left,
    int Top,
    int Width,
    int Height,
    bool IsPrimary,
    bool IsLikelyVirtual)
{
    public string Label =>
        $"{FriendlyName} ({Width}×{Height}){(IsPrimary ? " [Primary]" : "")}{(IsLikelyVirtual ? " [Virtual]" : "")}";

    public override string ToString() => Label;
}
