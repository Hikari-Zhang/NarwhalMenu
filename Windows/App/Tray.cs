using System.Runtime.InteropServices;
using System.Windows.Interop;
using System.Windows.Media.Imaging;

namespace Narwhal;

internal sealed class Tray : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    struct Rect { public int Left, Top, Right, Bottom; }
    [StructLayout(LayoutKind.Sequential)]
    struct PointPx { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)]
    struct MonitorInfo { public int Size; public Rect Bounds, Work; public int Flags; }
    [StructLayout(LayoutKind.Sequential)]
    struct Identifier { public int Size; public nint Window; public int Id; public Guid Guid; }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct Notify
    {
        public int Size;
        public nint Window;
        public int Id, Flags, Message;
        public nint Icon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string Tip;
        public int State, Mask;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)] public string Info;
        public int Version;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string Title;
        public int InfoFlags;
        public Guid Guid;
        public nint Balloon;
    }
    [DllImport("shell32", CharSet = CharSet.Unicode)] static extern bool Shell_NotifyIconW(int op, ref Notify data);
    [DllImport("shell32")] static extern int Shell_NotifyIconGetRect(ref Identifier id, out Rect rect);
    [DllImport("user32")] static extern bool GetCursorPos(out PointPx point);
    [DllImport("user32")] static extern nint MonitorFromPoint(PointPx pt, int flags);
    [DllImport("user32")] static extern bool GetMonitorInfoW(nint monitor, ref MonitorInfo info);
    [DllImport("shcore")] static extern int GetDpiForMonitor(nint monitor, int kind, out uint x, out uint y);
    [DllImport("user32")] static extern bool SetWindowPos(nint hwnd, nint after, int x, int y, int w, int h, int flags);
    [DllImport("user32")] static extern bool SetForegroundWindow(nint window);
    [DllImport("user32")] static extern int RegisterWindowMessageW([MarshalAs(UnmanagedType.LPWStr)] string name);
    [DllImport("user32")] static extern nint CreateIconFromResourceEx(byte[] data, int size, bool icon, int version, int w, int h, int flags);
    [DllImport("user32")] static extern bool DestroyIcon(nint icon);
    [DllImport("dwmapi")] static extern int DwmSetWindowAttribute(nint hwnd, int attr, ref int value, int size);

    const int Callback = 0x8021;
    readonly PanelWindow panel;
    readonly double panelWidth;
    Rect anchor, work;
    int gap;
    double scale;
    readonly HwndSource source;
    readonly int taskbar = RegisterWindowMessageW("TaskbarCreated");
    readonly ContextMenu menu = new();
    Notify data;
    (bool Dim, int Count, int Size)? current;
    bool installed;
    readonly DispatcherTimer retry = new() { Interval = TimeSpan.FromSeconds(3) };

    public Tray(PanelWindow window)
    {
        panel = window;
        panelWidth = panel.Width;
        panel.SizeChanged += PanelSizeChanged;
        var hwnd = new WindowInteropHelper(panel).EnsureHandle();
        source = HwndSource.FromHwnd(hwnd)!;
        source.AddHook(Hook);
        int corner = 2;
        DwmSetWindowAttribute(hwnd, 33, ref corner, 4);
        data = new Notify
        {
            Size = Marshal.SizeOf<Notify>(),
            Window = hwnd,
            Id = 1,
            Flags = 1 | 2 | 4 | 128,
            Message = Callback,
            Tip = "WhaleDock",
            Title = "",
            Info = ""
        };
        panel.ShowPanel = Show;
        retry.Tick += (_, _) => Install();
        Update(false, 0, "WhaleDock");
    }

    void BuildMenu()
    {
        menu.Items.Clear();
        void Item(string name, Action run)
        {
            var item = new MenuItem { Header = name };
            item.Click += (_, _) => panel.Dispatcher.InvokeAsync(run, DispatcherPriority.Background);
            menu.Items.Add(item);
        }
        foreach (var tab in panel.VisibleTabs)
            Item(panel.TabName(tab), () => { Show(); panel.SelectTab(tab); });
        Item("立即刷新", () => { Show(); panel.RefreshActive(); });
        menu.Items.Add(new Separator());
        Item("插件与页签管理…", panel.ShowPlugins);
        if (panel.Options.Enabled || panel.Multiple) Item("账号与刷新", panel.OpenConnection);
        foreach (var provider in panel.Registry.Manifests)
        {
            if (panel.Available(provider.Id) && provider.Website is { } site)
                Item(provider.DisplayName + " 控制台 ↗", () => Browse(site));
        }
        menu.Items.Add(new Separator());
        Item("退出", () => Application.Current.Shutdown());
    }

    void Install()
    {
        installed = Shell_NotifyIconW(0, ref data) || Shell_NotifyIconW(1, ref data);
        if (installed)
        {
            data.Version = 4;
            Shell_NotifyIconW(4, ref data);
            retry.Stop();
        }
        else retry.Start();
    }

    nint Hook(nint hwnd, int message, nint w, nint l, ref bool handled)
    {
        if (message == taskbar) Install();
        if (message == 0x1a || message == 0x31a || message == 0x7e)
            panel.Dispatcher.InvokeAsync(() =>
            {
                if (panel.IsVisible) UpdateWorkArea();
                App.ApplyTheme();
                panel.Render();
            });
        if (message == 0x218 && w is 7 or 18) panel.Dispatcher.InvokeAsync(panel.Schedule);
        if (message != Callback) return 0;
        handled = true;
        switch ((int)l & 65535)
        {
            case 0x400:
            case 0x401: // NIN_SELECT / NIN_KEYSELECT
                if (panel.IsVisible) panel.Hide();
                else if (Environment.TickCount64 - panel.HiddenAt > 220) Show();
                break;
            case 0x7b:
                panel.Hide();
                SetForegroundWindow(hwnd);
                BuildMenu();
                menu.PlacementTarget = panel;
                menu.Placement = System.Windows.Controls.Primitives.PlacementMode.MousePoint;
                menu.IsOpen = true;
                break;
        }
        return 0;
    }

    public void Show()
    {
        panel.ClosePlugins();
        UpdateWorkArea();
        panel.Show();
        Position();
        SetForegroundWindow(data.Window);
        panel.Activate();
    }

    void UpdateWorkArea()
    {
        var id = new Identifier { Size = Marshal.SizeOf<Identifier>(), Window = data.Window, Id = 1 };
        if (Shell_NotifyIconGetRect(ref id, out anchor) != 0 || anchor.Right <= anchor.Left)
        {
            GetCursorPos(out var cursor);
            anchor = new Rect { Left = cursor.X, Right = cursor.X, Top = cursor.Y, Bottom = cursor.Y };
        }
        var monitor = MonitorFromPoint(new PointPx { X = anchor.Left, Y = anchor.Top }, 2);
        var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        if (!GetMonitorInfoW(monitor, ref info)) return;
        work = info.Work;
        scale = GetDpiForMonitor(monitor, 0, out var dpi, out _) == 0 ? dpi / 96d : 1;
        gap = (int)Math.Round(8 * scale);
        panel.Width = Math.Min(panelWidth, (work.Right - work.Left) / scale);
        panel.SetAvailableHeight((work.Bottom - work.Top - 2 * gap) / scale);
        Position();
    }

    void PanelSizeChanged(object sender, SizeChangedEventArgs e)
    {
        if (panel.IsVisible) Position();
    }

    // Reuse the original tray anchor even when the pointer has moved onto a card.
    // WPF owns the size, so only move the native window here.
    void Position()
    {
        if (scale <= 0) return;
        int width = (int)Math.Round(panel.Width * scale);
        int height = (int)Math.Round(Math.Clamp(panel.ActualHeight, panel.MinHeight, panel.MaxHeight) * scale);
        int x = Math.Clamp((anchor.Left + anchor.Right - width) / 2, work.Left, work.Right - width);
        int y = anchor.Top - work.Top >= work.Bottom - anchor.Bottom
            ? anchor.Top - height - gap : anchor.Bottom + gap;
        y = Math.Clamp(y, work.Top + gap, work.Bottom - height - gap);
        const int noSize = 0x0001, noActivate = 0x0010;
        SetWindowPos(data.Window, -1, x, y, 0, 0, noSize | noActivate);
    }

    public void Update(bool dim, int count, string tip)
    {
        int size = Math.Clamp((int)(32 * VisualTreeHelper.GetDpi(panel).DpiScaleX), 32, 96);
        var state = (dim, Math.Min(count, 10), size);
        if (installed && current == state && data.Tip == tip) return;
        if (current != state)
        {
            var old = data.Icon;
            data.Icon = DrawIcon(dim, count, size);
            if (old != 0) DestroyIcon(old);
            current = state;
        }
        data.Tip = tip.Length > 127 ? tip[..127] : tip;
        if (!installed || !Shell_NotifyIconW(1, ref data)) Install();
    }

    static nint DrawIcon(bool dim, int count, int size)
    {
        var image = new BitmapImage(new Uri("pack://application:,,,/WhaleDock;component/Mark.png"));
        var visual = new DrawingVisual();
        using (var dc = visual.RenderOpen())
        {
            dc.PushTransform(new ScaleTransform(size / 32d, size / 32d));
            if (dim) dc.PushOpacity(0.55);
            dc.DrawImage(dim ? Dimmed(image) : image, new System.Windows.Rect(0, 0, 32, 32));
            if (dim) dc.Pop();
            if (!dim && count > 0)
            {
                dc.DrawEllipse(Brushes.OrangeRed, null, new Point(23, 9), 9, 9);
                var text = new FormattedText(count > 9 ? "9+" : count.ToString(),
                    System.Globalization.CultureInfo.InvariantCulture, FlowDirection.LeftToRight,
                    new Typeface("Segoe UI Bold"), count > 9 ? 11 : 14, Brushes.White, 1);
                dc.DrawText(text, new Point(23 - text.Width / 2, 9 - text.Height / 2));
            }
            dc.Pop();
        }
        var target = new RenderTargetBitmap(size, size, 96, 96, PixelFormats.Pbgra32);
        target.Render(visual);
        var png = new PngBitmapEncoder();
        png.Frames.Add(BitmapFrame.Create(target));
        using var buffer = new MemoryStream();
        png.Save(buffer);
        return CreateIconFromResourceEx(buffer.ToArray(), (int)buffer.Length, true, 0x30000, size, size, 0);
    }

    static BitmapSource Dimmed(BitmapSource source)
    {
        var bgra = new FormatConvertedBitmap(source, PixelFormats.Bgra32, null, 0);
        int stride = bgra.PixelWidth * 4;
        var pixels = new byte[stride * bgra.PixelHeight];
        bgra.CopyPixels(pixels, stride, 0);
        for (int i = 0; i < pixels.Length; i += 4)
        {
            var gray = (byte)((pixels[i] + 2 * pixels[i + 1] + pixels[i + 2]) / 4);
            pixels[i] = pixels[i + 1] = pixels[i + 2] = gray;
        }
        return BitmapSource.Create(bgra.PixelWidth, bgra.PixelHeight, 96, 96, PixelFormats.Bgra32, null, pixels, stride);
    }

    public void Dispose()
    {
        panel.SizeChanged -= PanelSizeChanged;
        retry.Stop();
        source.RemoveHook(Hook);
        Shell_NotifyIconW(2, ref data);
        if (data.Icon != 0) DestroyIcon(data.Icon);
    }
}
