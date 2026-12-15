using System.ComponentModel;

namespace Narwhal;

internal partial class PanelWindow : Window
{
    internal readonly CloudApi Api;
    internal readonly string Folder;
    internal readonly Operations Actions;
    internal Settings Prefs = new();
    internal RefreshClock Clock = new();
    internal Snapshot? Data;
    internal bool IsDemo;
    internal string? Key;
    internal bool Live => Key != null;
    internal string? Notice, ConnectionError;
    internal bool Busy => fetch != null;
    internal bool Healthy => IsVisible && Data != null && (IsDemo ||
        (!Clock.Dim(Now) && Now >= Clock.RetryAt && !Actions.StorageFailed));
    internal long HiddenAt = -1000;
    internal Action<bool, int, string>? StatusChanged;
    readonly DispatcherTimer timer = new();
    readonly Dashboard dashboard;
    readonly MarketView market;
    readonly ConnectView connect;
    readonly Credentials credentials;
    CancellationTokenSource? fetch;
    bool validating;
    string PrefFile => Path.Combine(Folder, "settings.json");

    public PanelWindow() : this(new CloudApi(), Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "NarwhalMenu")) { }
    internal PanelWindow(CloudApi api, string folder, Credentials? vault = null)
    {
        credentials = vault ?? new();
        Api = api;
        Folder = folder;
        Actions = new(api, Path.Combine(folder, "pending.json"));
        InitializeComponent();
        dashboard = new(this);
        market = new(this);
        connect = new(this);
        timer.Tick += (_, _) => Schedule();
        Deactivated += (_, _) => Dispatcher.InvokeAsync(() =>
        {
            if (!IsActive && IsVisible && IsEnabled) Hide();
        }, DispatcherPriority.Background);
        Closing += (_, e) => { if (!stopping && IsVisible) { e.Cancel = true; Hide(); } };
        IsVisibleChanged += (_, _) =>
        {
            if (IsVisible)
            {
                Clock.Reopen();
                if (Page.Content == market) market.Open();
            }
            else
            {
                HiddenAt = Environment.TickCount64;
                market.Close();
                connect.Clear();
                if (!validating) CancelFetch();
                if (Page.Content is TerminalView or ActionView && !Actions.Sending) Home();
            }
            Schedule();
        };
        KeyDown += (_, e) =>
        {
            if (e.Key == System.Windows.Input.Key.R && Keyboard.Modifiers == ModifierKeys.Control) { RefreshActive(); e.Handled = true; }
            if (e.Key != System.Windows.Input.Key.Escape) return;
            e.Handled = true;
            if (Page.Content is TerminalView terminal) terminal.Back();
            else if (Page.Content is ActionView && !Actions.Sending) Home();
            else if (Page.Content == connect && (Live || IsDemo) && !validating && Data != null) Home();
            else Hide();
        };
    }

    bool stopping;
    internal void Stop()
    {
        stopping = true;
        timer.Stop();
        CancelFetch();
        market.Close();
        if (Page.Content is TerminalView t) t.End();
        if (Page.Content is ActionView a) a.Cancel();
        Api.Dispose();
    }

    internal void Start(bool demo)
    {
        try
        {
            var saved = LocalFiles.Read(PrefFile, new Settings());
            if (saved.Interval is >= 5 and <= 600 && saved.Scale is >= 0 and <= 2) Prefs = saved;
        }
        catch { ConnectionError = "无法读取本机设置，已使用默认值。"; }
        Clock.Seconds = Prefs.Interval;
        if (demo) { TryDemo(); return; }
        try { Key = credentials.Read(); }
        catch (Win32Exception) { ConnectionError = "无法读取 Windows 凭据管理器。"; }
        Home();
    }

    internal void Save(Settings settings)
    {
        LocalFiles.Save(PrefFile, settings);
        Prefs = settings;
        Clock.Seconds = settings.Interval;
        Schedule();
    }

    internal void TryDemo()
    {
        if (Live || Busy) return;
        Data = Demo.Snapshot(Now);
        IsDemo = true;
        ConnectionError = null;
        Home();
    }

    internal void Disconnect()
    {
        if (Actions.Sending || validating) return;
        try { if (Live) credentials.Delete(); }
        catch (Win32Exception) { connect.Error("无法删除本机凭据。"); return; }
        CancelFetch();
        Key = null;
        IsDemo = false;
        Data = null;
        Notice = ConnectionError = null;
        Clock = new() { Seconds = Prefs.Interval };
        dashboard.Reset();
        Home();
    }

    void Navigate(UserControl target)
    {
        if (Actions.Sending || validating) return;
        if (Page.Content is TerminalView t) t.End();
        if (Page.Content is ActionView a) a.Cancel();
        if (Page.Content == market) market.Close();
        if (Page.Content == connect) connect.Clear();
        Page.Content = target;
        if (target == market && IsVisible) market.Open();
        if (target == connect) connect.Open();
        Schedule();
    }

    internal void Home() => Navigate(!Live && !IsDemo || Data == null && Clock.Blocked ? connect : dashboard);
    internal void Shop() => Navigate(market);
    internal void SettingsPage() => Navigate(connect);
    internal void Begin(Instance vm, Operation kind)
    {
        if (Busy || Page.Content != dashboard || !IsVisible || (!Healthy && Actions.Find(vm) == null)
            || !IsDemo && Actions.StorageFailed) return;
        Notice = null;
        var action = new ActionView(this, vm, kind);
        Navigate(action);
        if (Page.Content == action) action.Load();
    }
    internal bool CanConnect(Instance vm) => Healthy && vm.Running && (IsDemo || Actions.Find(vm) == null)
        && Data!.Instances.Any(vm.SameTarget);
    internal void Terminal(Instance vm)
    {
        if (CanConnect(vm) && Page.Content == dashboard) Navigate(new TerminalView(this, vm));
    }
    internal void RefreshActive()
    {
        if (Page.Content == market) market.Refresh();
        else if (Page.Content == dashboard || Page.Content == connect) Fetch();
    }
    internal void Schedule()
    {
        timer.Stop();
        if (stopping) return;
        var next = Clock.Next(Live && IsVisible, Busy || Page.Content is ActionView || Actions.Sending);
        var now = Now;
        if (next <= now) { Fetch(); return; }
        var stale = Clock.Fetched?.AddMinutes(10);
        if (stale > now && (next == null || stale < next)) next = stale;
        if (Clock.RetryAt > now && IsVisible && (next == null || Clock.RetryAt < next)) next = Clock.RetryAt;
        if (next != null)
        {
            timer.Interval = TimeSpan.FromMilliseconds(Math.Clamp((next.Value - now).TotalMilliseconds + 10, 20, 86400000));
            timer.Start();
        }
        if (Page.Content is TerminalView t && !CanConnect(t.Vm))
        {
            Notice = "实例状态或连接信息变化，已断开控制台。";
            Home();
            return;
        }
        Render();
    }

    internal void Render()
    {
        var now = Now;
        int issues = Data?.Instances.Count(vm => vm.Priority(now) < 3 || (!IsDemo && Actions.Find(vm) != null)) ?? 0;
        int running = Data?.Instances.Count(vm => vm.Running) ?? 0;
        var dim = Live && Clock.Dim(now);
        var hint = IsDemo ? "演示模式" : !Live ? "连接独角鲸云" : Clock.Error ??
            (dim ? "数据已过期" : Data == null ? "打开查看最新状态" : $"{running} / {Data.Instances.Count} 运行中，{issues} 台待处理");
        StatusChanged?.Invoke(dim, dim || IsDemo ? 0 : issues, "NarwhalMenu · " + hint +
            (Data == null ? "" : "\n更新于 " + DateText(Data.Fetched)));
        bool shop = Page.Content == market, main = Page.Content == dashboard;
        bool settings = Page.Content == connect && (Live || IsDemo) && !(Clock.Blocked && Data == null);
        Header.Visibility = Footer.Visibility = ShowIf(Page.Content is not (ActionView or TerminalView));
        Tabs.Visibility = ShowIf(!settings);
        Back.Visibility = SettingsTitle.Visibility = ShowIf(settings);
        Back.IsEnabled = !validating;
        Mine.Content = Live || IsDemo ? "我的 VPS" : "连接账号";
        Mine.SetResourceReference(BackgroundProperty, shop ? "Clear" : "CardFill");
        MarketTab.SetResourceReference(BackgroundProperty, shop ? "CardFill" : "Clear");
        DemoBadge.Visibility = LeaveDemo.Visibility = ShowIf(IsDemo);
        SearchButton.Visibility = ShowIf(main);
        Gear.Visibility = ShowIf(!settings && (Live || IsDemo));
        Reload.Visibility = ShowIf(main || shop && !IsDemo);
        Reload.IsEnabled = shop ? market.CanRefresh : !Busy && now >= Clock.RetryAt;
        Reload.Content = (shop ? market.Loading : Busy) ? "\uE895" : "\uE72C";
        Stamp.Visibility = ShowIf(!IsDemo);
        Stamp.Text = shop ? market.Status : !Live ? "未连接" : Clock.Blocked ? "验证未通过" :
            Data == null ? (Busy ? "正在同步…" : "待同步") : $"{(dim ? "上次更新" : "更新于")} {Data.Fetched.LocalDateTime:HH:mm:ss}";
        Stamp.ToolTip = hint;
        Stamp.SetResourceReference(ForegroundProperty, dim && !shop ? "Orange" : "Secondary");
        if (main && IsVisible) dashboard.Render(running, issues);
        if (Page.Content == connect) connect.UpdateState();
    }

    void CancelFetch()
    {
        var old = fetch;
        fetch = null;
        old?.Cancel();
    }

    internal async void Fetch(string? input = null)
    {
        if (!IsVisible || Busy || Page.Content is ActionView || Actions.Sending) return;
        if (IsDemo) { Data = Demo.Snapshot(Now); Render(); return; }
        if (Now < Clock.RetryAt) { connect.Error("平台限流，请稍后再试。"); return; }
        var key = input ?? Key;
        if (key == null) return;
        using var request = new CancellationTokenSource();
        fetch = request;
        validating = input != null;
        ConnectionError = null;
        Schedule();
        bool goHome = false;
        try
        {
            key = CloudApi.Normalize(key);
            var data = await Api.Snapshot(key, request.Token);
            if (request.IsCancellationRequested) return;
            if (input != null)
            {
                credentials.Save(key);
                Key = key;
                Notice = null;
                dashboard.Reset();
            }
            goHome = input != null || Clock.Blocked && Data == null && Page.Content == connect;
            Data = data;
            Clock.Success(data.Fetched);
            try { Notice = Actions.Reconcile(data.Instances) ?? Notice; }
            catch (CloudError e) { Notice = e.Message; }
        }
        catch (Exception e) when (!request.IsCancellationRequested)
        {
            var error = e as CloudError ?? new CloudError(e is Win32Exception ? "无法写入凭据管理器，原密钥已保留。" : "网络请求失败。");
            if (input != null) { ConnectionError = error.Message; Clock.Limit(error, Now); }
            else { Clock.Fail(error, Now); goHome = Data == null && Clock.Blocked && Page.Content == dashboard; }
        }
        catch (Exception) when (request.IsCancellationRequested) { }
        finally
        {
            if (fetch == request)
            {
                fetch = null;
                validating = false;
                if (goHome) Home(); else Schedule();
            }
        }
    }

    void SearchClick(object s, RoutedEventArgs e) => dashboard.ToggleSearch();
    void RefreshClick(object s, RoutedEventArgs e) => RefreshActive();
    void SettingsClick(object s, RoutedEventArgs e) => SettingsPage();
    void HomeClick(object s, RoutedEventArgs e) => Home();
    void MarketClick(object s, RoutedEventArgs e) => Shop();
    void BrowseClick(object s, RoutedEventArgs e) => Browse();
    void DisconnectClick(object s, RoutedEventArgs e) => Disconnect();
    void QuitClick(object s, RoutedEventArgs e) => Application.Current.Shutdown();
}
