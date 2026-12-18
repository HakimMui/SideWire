using System.Runtime.InteropServices;
using SideWireWindows.Models;
using Vortice.DXGI;

namespace SideWireWindows.Core;

/// <summary>
/// Enumerates Windows displays (including Virtual Display Driver / Indirect Display monitors)
/// and optionally adjusts target resolution & orientation (Landscape/Portrait) via ChangeDisplaySettingsEx.
/// </summary>
public static class DisplayManager
{
    private const int ENUM_CURRENT_SETTINGS = -1;
    private const int CDS_UPDATEREGISTRY = 0x00000001;
    private const int CDS_NORESET = 0x10000000;
    private const int DM_PELSWIDTH = 0x00080000;
    private const int DM_PELSHEIGHT = 0x00100000;
    private const int DM_DISPLAYORIENTATION = 0x00000080;
    private const int DMDO_DEFAULT = 0;
    private const int DMDO_90 = 1;
    private const int DISP_CHANGE_SUCCESSFUL = 0;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DEVMODE
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string dmDeviceName;
        public ushort dmSpecVersion;
        public ushort dmDriverVersion;
        public ushort dmSize;
        public ushort dmDriverExtra;
        public int dmFields;
        public int dmPositionX;
        public int dmPositionY;
        public int dmDisplayOrientation;
        public int dmDisplayFixedOutput;
        public short dmColor;
        public short dmDuplex;
        public short dmYResolution;
        public short dmTTOption;
        public short dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string dmFormName;
        public ushort dmLogPixels;
        public int dmBitsPerPel;
        public int dmPelsWidth;
        public int dmPelsHeight;
        public int dmDisplayFlags;
        public int dmDisplayFrequency;
        public int dmICMMethod;
        public int dmICMIntent;
        public int dmMediaType;
        public int dmDitherType;
        public int dmReserved1;
        public int dmReserved2;
        public int dmPanningWidth;
        public int dmPanningHeight;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct DISPLAY_DEVICE
    {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
        public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
        public string DeviceKey;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool EnumDisplaySettingsEx(string lpszDeviceName, int iModeNum, ref DEVMODE lpDevMode, int dwFlags);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern int ChangeDisplaySettingsEx(string? lpszDeviceName, ref DEVMODE lpDevMode, IntPtr hwnd, int dwflags, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    private static extern bool EnumDisplayDevices(string? lpDevice, uint iDevNum, ref DISPLAY_DEVICE lpDisplayDevice, uint dwFlags);

    public static List<DisplayOutputInfo> EnumerateDisplays()
    {
        var results = new List<DisplayOutputInfo>();

        using var factory = DXGI.CreateDXGIFactory1<IDXGIFactory1>();
        for (int aIdx = 0; factory.EnumAdapters1(aIdx, out var adapter).Success; aIdx++)
        {
            using (adapter)
            {
                for (int oIdx = 0; adapter.EnumOutputs(oIdx, out var output).Success; oIdx++)
                {
                    using (output)
                    {
                        var desc = output.Description;
                        if (!desc.AttachedToDesktop) continue;

                        string devName = desc.DeviceName.TrimEnd('\0');
                        int left = desc.DesktopCoordinates.Left;
                        int top = desc.DesktopCoordinates.Top;
                        int width = desc.DesktopCoordinates.Right - left;
                        int height = desc.DesktopCoordinates.Bottom - top;
                        bool isPrimary = left == 0 && top == 0;

                        var (friendly, isVirtual) = QueryFriendlyName(devName);
                        results.Add(new DisplayOutputInfo(
                            aIdx, oIdx, devName, friendly, left, top, width, height, isPrimary, isVirtual));
                    }
                }
            }
        }

        // Prefer virtual displays first in the list so users with Virtual Display Driver get 1-click Extend
        return results
            .OrderByDescending(d => d.IsLikelyVirtual)
            .ThenBy(d => d.IsPrimary)
            .ThenBy(d => d.DeviceName, StringComparer.Ordinal)
            .ToList();
    }

    private static (string Friendly, bool IsVirtual) QueryFriendlyName(string deviceName)
    {
        var dd = new DISPLAY_DEVICE { cb = Marshal.SizeOf<DISPLAY_DEVICE>() };
        string monitorName = deviceName;
        bool isVirtual = false;

        if (EnumDisplayDevices(deviceName, 0, ref dd, 0))
        {
            if (!string.IsNullOrWhiteSpace(dd.DeviceString))
            {
                monitorName = dd.DeviceString.Trim();
            }
            string combined = $"{dd.DeviceString} {dd.DeviceID}".ToLowerInvariant();
            isVirtual = combined.Contains("virtual") ||
                        combined.Contains("idd") ||
                        combined.Contains("parsec") ||
                        combined.Contains("sidewire") ||
                        combined.Contains("mttvdd") ||
                        combined.Contains("indirect");
        }

        return (monitorName, isVirtual);
    }

    public static bool TryApplyResolutionAndOrientation(string deviceName, int width, int height, bool portrait)
    {
        var dm = new DEVMODE { dmSize = (ushort)Marshal.SizeOf<DEVMODE>() };
        if (!EnumDisplaySettingsEx(deviceName, ENUM_CURRENT_SETTINGS, ref dm, 0))
            return false;

        int targetW = portrait ? Math.Min(width, height) : Math.Max(width, height);
        int targetH = portrait ? Math.Max(width, height) : Math.Min(width, height);

        if (dm.dmPelsWidth == targetW && dm.dmPelsHeight == targetH)
            return true;

        dm.dmPelsWidth = targetW;
        dm.dmPelsHeight = targetH;
        dm.dmDisplayOrientation = portrait ? DMDO_90 : DMDO_DEFAULT;
        dm.dmFields = DM_PELSWIDTH | DM_PELSHEIGHT | DM_DISPLAYORIENTATION;

        int res = ChangeDisplaySettingsEx(deviceName, ref dm, IntPtr.Zero, CDS_UPDATEREGISTRY, IntPtr.Zero);
        return res == DISP_CHANGE_SUCCESSFUL;
    }
}
