using System.Runtime.InteropServices;
using SideWireWindows.Models;

namespace SideWireWindows.Core;

/// <summary>
/// Implements "Tablet Only" mode on Windows:
/// confines the cursor to the target display bounds and optionally blanks the built-in laptop panel
/// via a black click-through cover overlay on other monitors (safely restored on stop/disconnect/exit).
/// </summary>
public sealed class BuiltInDisplayController : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    private struct RECT
    {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [DllImport("user32.dll")]
    private static extern bool ClipCursor(ref RECT lpRect);

    [DllImport("user32.dll")]
    private static extern bool ClipCursor(IntPtr lpRect);

    [DllImport("user32.dll")]
    private static extern bool SetCursorPos(int x, int y);

    private readonly List<System.Windows.Window> _blackoutWindows = [];
    private bool _isActive;

    public void EnableTabletOnly(DisplayOutputInfo targetDisplay, IReadOnlyList<DisplayOutputInfo> allDisplays)
    {
        if (_isActive) return;
        _isActive = true;

        // 1. Confine cursor strictly to the tablet/target display
        var rect = new RECT
        {
            Left = targetDisplay.Left,
            Top = targetDisplay.Top,
            Right = targetDisplay.Left + targetDisplay.Width,
            Bottom = targetDisplay.Top + targetDisplay.Height
        };
        SetCursorPos(targetDisplay.Left + targetDisplay.Width / 2, targetDisplay.Top + targetDisplay.Height / 2);
        ClipCursor(ref rect);

        // 2. Cover all other physical displays with a pure-black topmost blackout window
        //    (safe on all Windows laptops; avoids putting the virtual display to sleep too)
        System.Windows.Application.Current?.Dispatcher.Invoke(() =>
        {
            foreach (var d in allDisplays)
            {
                if (string.Equals(d.DeviceName, targetDisplay.DeviceName, StringComparison.OrdinalIgnoreCase))
                    continue;

                var win = new System.Windows.Window
                {
                    WindowStyle = System.Windows.WindowStyle.None,
                    ResizeMode = System.Windows.ResizeMode.NoResize,
                    Background = System.Windows.Media.Brushes.Black,
                    ShowInTaskbar = false,
                    Topmost = true,
                    WindowStartupLocation = System.Windows.WindowStartupLocation.Manual,
                    Left = d.Left,
                    Top = d.Top,
                    Width = d.Width,
                    Height = d.Height,
                    AllowsTransparency = false
                };
                win.Show();
                _blackoutWindows.Add(win);
            }
        });
    }

    public void RestoreDisplays()
    {
        if (!_isActive) return;
        _isActive = false;

        ClipCursor(IntPtr.Zero);

        System.Windows.Application.Current?.Dispatcher.Invoke(() =>
        {
            foreach (var win in _blackoutWindows)
            {
                try { win.Close(); } catch { }
            }
            _blackoutWindows.Clear();
        });
    }

    public void Dispose()
    {
        RestoreDisplays();
    }
}
