using Microsoft.Win32;

namespace Narwhal;

public partial class App : Application
{
    EventWaitHandle? opened;
    RegisteredWaitHandle? watch;
    Tray? tray;
    PanelWindow? panel;
    internal static void ApplyTheme()
    {
        var value = Registry.GetValue(@"HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize", "AppsUseLightTheme", 1);
        Theme(Current.Resources, value is 0);
    }
    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        opened = new EventWaitHandle(false, EventResetMode.AutoReset, @"Local\NarwhalMenu.Show", out var first);
        if (!first) { opened.Set(); Shutdown(); return; }
        ApplyTheme();
        panel = new PanelWindow();
        MainWindow = panel;
        tray = new Tray(panel);
        panel.StatusChanged = tray.Update;
        watch = ThreadPool.RegisterWaitForSingleObject(opened, (_, _) => Dispatcher.InvokeAsync(tray.Show), null, -1, false);
        panel.Start(e.Args.Contains("--demo"));
        if (!panel.Live) Dispatcher.InvokeAsync(tray.Show, System.Windows.Threading.DispatcherPriority.Loaded);
    }
    protected override void OnExit(ExitEventArgs e)
    {
        watch?.Unregister(null);
        opened?.Dispose();
        tray?.Dispose();
        panel?.Stop();
        base.OnExit(e);
    }
}
