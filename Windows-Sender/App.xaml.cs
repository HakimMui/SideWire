using System.Drawing;
using System.Windows;
using Forms = System.Windows.Forms;

namespace SideWireWindows;

public partial class App : System.Windows.Application
{
    private Forms.NotifyIcon? _trayIcon;
    private MainWindow? _mainWindow;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        _mainWindow = new MainWindow();

        var menu = new Forms.ContextMenuStrip();
        menu.Items.Add("Open SideWire", null, (_, _) => ShowControlWindow());
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("Quit SideWire", null, (_, _) => ExitApplication());

        _trayIcon = new Forms.NotifyIcon
        {
            Icon = SystemIcons.Application,
            Text = "SideWire (Windows Sender)",
            Visible = true,
            ContextMenuStrip = menu
        };
        _trayIcon.MouseClick += (_, args) =>
        {
            if (args.Button == Forms.MouseButtons.Left)
            {
                ToggleControlWindow();
            }
        };

        ShowControlWindow();
    }

    private void ToggleControlWindow()
    {
        if (_mainWindow == null) return;
        if (_mainWindow.IsVisible)
        {
            _mainWindow.Hide();
        }
        else
        {
            ShowControlWindow();
        }
    }

    private void ShowControlWindow()
    {
        if (_mainWindow == null) return;
        var workArea = SystemParameters.WorkArea;
        _mainWindow.Left = workArea.Right - _mainWindow.Width - 14;
        _mainWindow.Top = workArea.Bottom - _mainWindow.Height - 14;
        _mainWindow.Show();
        _mainWindow.Activate();
    }

    public void ExitApplication()
    {
        _mainWindow?.ForceShutdownCleanup();
        if (_trayIcon != null)
        {
            _trayIcon.Visible = false;
            _trayIcon.Dispose();
            _trayIcon = null;
        }
        Shutdown();
    }
}
