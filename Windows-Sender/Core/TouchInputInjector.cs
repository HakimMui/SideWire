using System.Runtime.InteropServices;
using SideWireWindows.Models;

namespace SideWireWindows.Core;

/// <summary>
/// Translates SideWire Touch ("TOUC") and Virtual Keyboard ("KEYB") packets from Android
/// into native Windows Win32 SendInput mouse, wheel, zoom (Ctrl+/-), and Unicode key events.
/// </summary>
public sealed class TouchInputInjector
{
    private const uint INPUT_MOUSE = 0;
    private const uint INPUT_KEYBOARD = 1;

    private const uint MOUSEEVENTF_MOVE = 0x0001;
    private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
    private const uint MOUSEEVENTF_LEFTUP = 0x0004;
    private const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
    private const uint MOUSEEVENTF_RIGHTUP = 0x0010;
    private const uint MOUSEEVENTF_WHEEL = 0x0800;
    private const uint MOUSEEVENTF_HWHEEL = 0x1000;
    private const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;
    private const uint MOUSEEVENTF_ABSOLUTE = 0x8000;

    private const uint KEYEVENTF_KEYUP = 0x0002;
    private const uint KEYEVENTF_UNICODE = 0x0004;

    private const int SM_XVIRTUALSCREEN = 76;
    private const int SM_YVIRTUALSCREEN = 77;
    private const int SM_CXVIRTUALSCREEN = 78;
    private const int SM_CYVIRTUALSCREEN = 79;

    private const ushort VK_BACK = 0x08;
    private const ushort VK_TAB = 0x09;
    private const ushort VK_RETURN = 0x0D;
    private const ushort VK_CONTROL = 0x11;
    private const ushort VK_ESCAPE = 0x1B;
    private const ushort VK_LEFT = 0x25;
    private const ushort VK_UP = 0x26;
    private const ushort VK_RIGHT = 0x27;
    private const ushort VK_DOWN = 0x28;
    private const ushort VK_OEM_PLUS = 0xBB;
    private const ushort VK_OEM_MINUS = 0xBD;

    [StructLayout(LayoutKind.Sequential)]
    private struct INPUT
    {
        public uint type;
        public InputUnion U;
    }

    [StructLayout(LayoutKind.Explicit)]
    private struct InputUnion
    {
        [FieldOffset(0)] public MOUSEINPUT mi;
        [FieldOffset(0)] public KEYBDINPUT ki;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MOUSEINPUT
    {
        public int dx;
        public int dy;
        public uint mouseData;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct KEYBDINPUT
    {
        public ushort wVk;
        public ushort wScan;
        public uint dwFlags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    [DllImport("user32.dll", SetLastError = true)]
    private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

    [DllImport("user32.dll")]
    private static extern int GetSystemMetrics(int nIndex);

    public void HandleTouch(TouchEventPacket packet, DisplayOutputInfo targetDisplay)
    {
        switch (packet.Kind)
        {
            case TouchEventKind.Down:
                SendMouseAt(packet.X, packet.Y, targetDisplay, MOUSEEVENTF_MOVE | MOUSEEVENTF_LEFTDOWN);
                break;

            case TouchEventKind.Drag:
            case TouchEventKind.Move:
                SendMouseAt(packet.X, packet.Y, targetDisplay, MOUSEEVENTF_MOVE);
                break;

            case TouchEventKind.Up:
                SendMouseAt(packet.X, packet.Y, targetDisplay, MOUSEEVENTF_MOVE | MOUSEEVENTF_LEFTUP);
                break;

            case TouchEventKind.RightClick:
                SendMouseAt(packet.X, packet.Y, targetDisplay, MOUSEEVENTF_MOVE | MOUSEEVENTF_RIGHTDOWN);
                SendMouseAt(packet.X, packet.Y, targetDisplay, MOUSEEVENTF_RIGHTUP);
                break;

            case TouchEventKind.Scroll:
                int dy = (int)Math.Round(packet.Y * 3.0f);
                int dx = (int)Math.Round(-packet.X * 3.0f);
                if (dy != 0) SendWheel(MOUSEEVENTF_WHEEL, dy);
                if (dx != 0) SendWheel(MOUSEEVENTF_HWHEEL, dx);
                break;

            case TouchEventKind.Zoom:
                // Pinch-to-zoom -> Ctrl + / Ctrl -
                SendCtrlCombo(packet.X >= 0 ? VK_OEM_PLUS : VK_OEM_MINUS);
                break;
        }
    }

    public void HandleKey(KeyEventPacket packet)
    {
        if (packet.IsUnicode)
        {
            string str = char.ConvertFromUtf32((int)packet.Code);
            foreach (char ch in str)
            {
                var inputs = new INPUT[2];
                inputs[0].type = INPUT_KEYBOARD;
                inputs[0].U.ki = new KEYBDINPUT { wVk = 0, wScan = ch, dwFlags = KEYEVENTF_UNICODE };
                inputs[1].type = INPUT_KEYBOARD;
                inputs[1].U.ki = new KEYBDINPUT { wVk = 0, wScan = ch, dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP };
                SendInput(2, inputs, Marshal.SizeOf<INPUT>());
            }
            return;
        }

        // Special keys (maps macOS Cmd+A/C/V/Z shortcuts automatically to Windows Ctrl+A/C/V/Z)
        switch (packet.Code)
        {
            case 1: SendVirtualKey(VK_BACK); break;
            case 2: SendVirtualKey(VK_RETURN); break;
            case 3: SendVirtualKey(VK_TAB); break;
            case 4: SendVirtualKey(VK_ESCAPE); break;
            case 5: SendVirtualKey(VK_LEFT); break;
            case 6: SendVirtualKey(VK_RIGHT); break;
            case 7: SendVirtualKey(VK_UP); break;
            case 8: SendVirtualKey(VK_DOWN); break;
            case 9: SendCtrlCombo((ushort)'C'); break;
            case 10: SendCtrlCombo((ushort)'V'); break;
            case 11: SendCtrlCombo((ushort)'Z'); break;
            case 12: SendCtrlCombo((ushort)'A'); break;
        }
    }

    private static void SendMouseAt(float nx, float ny, DisplayOutputInfo display, uint flags)
    {
        float cx = Math.Clamp(nx, 0f, 1f);
        float cy = Math.Clamp(ny, 0f, 1f);

        double screenX = display.Left + cx * display.Width;
        double screenY = display.Top + cy * display.Height;

        int vLeft = GetSystemMetrics(SM_XVIRTUALSCREEN);
        int vTop = GetSystemMetrics(SM_YVIRTUALSCREEN);
        int vWidth = Math.Max(1, GetSystemMetrics(SM_CXVIRTUALSCREEN));
        int vHeight = Math.Max(1, GetSystemMetrics(SM_CYVIRTUALSCREEN));

        int absX = (int)Math.Round(((screenX - vLeft) * 65535.0) / vWidth);
        int absY = (int)Math.Round(((screenY - vTop) * 65535.0) / vHeight);

        var input = new INPUT
        {
            type = INPUT_MOUSE,
            U = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    dx = absX,
                    dy = absY,
                    dwFlags = flags | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK
                }
            }
        };
        SendInput(1, [input], Marshal.SizeOf<INPUT>());
    }

    private static void SendWheel(uint wheelFlag, int delta)
    {
        var input = new INPUT
        {
            type = INPUT_MOUSE,
            U = new InputUnion
            {
                mi = new MOUSEINPUT
                {
                    mouseData = unchecked((uint)delta),
                    dwFlags = wheelFlag
                }
            }
        };
        SendInput(1, [input], Marshal.SizeOf<INPUT>());
    }

    private static void SendVirtualKey(ushort vk)
    {
        var inputs = new INPUT[2];
        inputs[0].type = INPUT_KEYBOARD;
        inputs[0].U.ki = new KEYBDINPUT { wVk = vk };
        inputs[1].type = INPUT_KEYBOARD;
        inputs[1].U.ki = new KEYBDINPUT { wVk = vk, dwFlags = KEYEVENTF_KEYUP };
        SendInput(2, inputs, Marshal.SizeOf<INPUT>());
    }

    private static void SendCtrlCombo(ushort vk)
    {
        var inputs = new INPUT[4];
        inputs[0].type = INPUT_KEYBOARD;
        inputs[0].U.ki = new KEYBDINPUT { wVk = VK_CONTROL };
        inputs[1].type = INPUT_KEYBOARD;
        inputs[1].U.ki = new KEYBDINPUT { wVk = vk };
        inputs[2].type = INPUT_KEYBOARD;
        inputs[2].U.ki = new KEYBDINPUT { wVk = vk, dwFlags = KEYEVENTF_KEYUP };
        inputs[3].type = INPUT_KEYBOARD;
        inputs[3].U.ki = new KEYBDINPUT { wVk = VK_CONTROL, dwFlags = KEYEVENTF_KEYUP };
        SendInput(4, inputs, Marshal.SizeOf<INPUT>());
    }
}
