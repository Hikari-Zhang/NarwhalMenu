using System.ComponentModel;

namespace Narwhal;

internal partial class PanelWindow : Window
{
    const double BaseHeight = 550;
    double availableHeight = double.PositiveInfinity;

    internal void SetAvailableHeight(double height)
    {
        availableHeight = height;
        UpdateHeightLimits();
    }

    void UpdateHeightLimits()
    {
        MinHeight = Math.Min(BaseHeight, availableHeight);
        var limit = Page.Content is Dashboard or MarketView ? BaseHeight * 1.5 : BaseHeight;
        MaxHeight = Math.Min(limit, availableHeight);
    }

    internal readonly IProviderPlugin Api;
    internal PluginManifest Manifest => Api.Manifest;
    internal PluginOptions Options { get; private set; }
    internal PanelTab Selected { get; private set; } = PanelTab.Home;
    internal IEnumerable<PanelTab> VisibleTabs => Options.Visible(Manifest, ActiveAccounts.Select(x => x.Account.Provider)
        .Concat(Live || IsDemo ? [Manifest.Id] : Array.Empty<string>()));
    internal string TabName(PanelTab tab) => tab.Provider is { } id ? tab.Title + " · " + Registry[id].Manifest.DisplayName : tab.Title;
    string PluginFile => Path.Combine(Folder, Manifest.Id + ".json");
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

    // Keep the original data directory for settings, commands and pending operations.
    public PanelWindow() : this(new NarwhalPlugin(), Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "NarwhalMenu"), null, new QQGPlugin()) { }
    internal PanelWindow(IProviderPlugin api, string folder, Credentials? vault = null, params IProviderPlugin[] additional)
    {
        credentials = vault ?? new();
        Registry.Register(api);
        foreach (var other in additional) Registry.Register(other);
        Api = Registry[api.Manifest.Id];
        Options = PluginOptions.Initial(Manifest, true);
        Folder = folder;
        Actions = new(api, Path.Combine(folder, "pending.json"));
        InitializeComponent();
        UpdateHeightLimits();
        InitializePlugins();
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
                foreach (var row in ActiveAccounts) row.Clock.Reopen();
                if (Page.Content == market) market.Open();
            }
            else
            {
                HiddenAt = Environment.TickCount64;
                market.Close();
                connect.Clear();
                foreach (var row in accounts) row.Stop(false);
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
        settingsWindow?.Close();
        timer.Stop();
        CancelFetch();
        market.Close();
        if (Page.Content is TerminalView t) t.End();
        if (Page.Content is ActionView a) a.Cancel();
        foreach (var row in accounts) row.Stop(true);
        foreach (var spec in Registry.Manifests) Registry[spec.Id].Dispose();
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
        try
        {
            Options = LocalFiles.Read(PluginFile, Options);
            Options.Normalize(Manifest, Registry.Manifests);
        }
        catch
        {
            Options = PluginOptions.Initial(Manifest, false);
            Options.Enabled = false;
            ConnectionError = "插件设置无效，已暂停插件。";
        }
        RestoreAccounts();
        if (!Options.Enabled && !Multiple) { Home(); return; }
        if (demo && Options.Enabled) { TryDemo(); return; }
        try { if (Options.Enabled) Key = credentials.Read(); }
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
        if (!Options.Enabled || Live || Busy) return;
        foreach (var row in accounts) row.Stop(true);
        Data = Options.Limit(Demo.Snapshot(Now));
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
        UpdateHeightLimits();
        if (target == market && IsVisible) market.Open();
        if (target == connect) connect.Open();
        Schedule();
    }

    internal void Home() => SelectTab(PanelTab.Home);
    internal void Shop()
    {
        if (VisibleTabs.FirstOrDefault(t => t.View == "catalog") is { } t) SelectTab(t);
    }
    internal void SettingsPage() => Navigate(Options.Enabled || Multiple ? connect : inactive);
    internal void Begin(Instance vm, Operation kind)
    {
        if (!Options.Enabled || Busy || Page.Content != dashboard || !IsVisible ||
            Data?.Instances.Any(x => ReferenceEquals(x, vm)) != true || !IsDemo && Actions.StorageFailed) return;
        var pending = IsDemo ? null : Actions.Find(vm);
        if (pending == null ? !Options.Allows(kind) || !Healthy : pending.Kind != kind) return;
        Notice = null;
        var action = new ActionView(this, vm, kind);
        Navigate(action);
        if (Page.Content == action) action.Load();
    }
    internal bool CanConnect(Instance vm) => Options.Allows("console.connect") && Healthy && vm.Running && (IsDemo || Actions.Find(vm) == null)
        && Data!.Instances.Any(vm.SameTarget);
    internal void Terminal(Instance vm)
    {
        if (CanConnect(vm) && Data!.Instances.Any(x => ReferenceEquals(x, vm)) && Page.Content == dashboard) Navigate(new TerminalView(this, vm));
    }
    bool CanRefreshPrimary(DateTimeOffset now) => !Busy && (IsDemo || Live && now >= Clock.RetryAt);

    internal void RefreshActive()
    {
        if (Page.Content == market) market.Refresh();
        else if (Page.Content == dashboard || Page.Content == connect)
        {
            if (!IsVisible) return;
            foreach (var row in ActiveAccounts) row.Fetch(Schedule);
            if (CanRefreshPrimary(Now)) Fetch();
            else Render();
        }
    }
    internal void Schedule()
    {
        timer.Stop();
        if (stopping) return;
        var next = Clock.Next(Options.Allows("instances.read") && Live && IsVisible, Busy || Page.Content is ActionView || Actions.Sending);
        var now = Now;
        if (next <= now) { Fetch(); return; }
        var stale = Clock.Fetched?.AddMinutes(10);
        if (stale > now && (next == null || stale < next)) next = stale;
        if (Clock.RetryAt > now && IsVisible && (next == null || Clock.RetryAt < next)) next = Clock.RetryAt;
        next = ScheduleAccounts(next, now);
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
        var hint = !Options.Enabled ? "未启用服务商插件" : IsDemo ? "演示模式" : !Live ? "连接" + Manifest.DisplayName : Clock.Error ??
            (dim ? "数据已过期" : Data == null ? "打开查看最新状态" : $"{running} / {Data.Instances.Count} 运行中，{issues} 台待处理");
        if (Multiple)
        {
            var primary = Live && !dim && Data != null;
            if (!primary) running = issues = 0;
            var others = ActiveAccounts.Where(x => x.Current).SelectMany(x => x.Data!.Instances).ToList();
            running += others.Count(vm => vm.Running);
            issues += others.Count(vm => vm.Priority(now) < 3);
            var failed = ActiveAccounts.Count(x => !x.Current) + (Live && !primary ? 1 : 0);
            dim = !primary && ActiveAccounts.All(x => !x.Current && (x.Clock.Error != null || x.Data != null));
            hint = $"{running} 台运行中，{failed} 个账号未同步";
        }
        StatusChanged?.Invoke(dim, dim || IsDemo ? 0 : issues, "WhaleDock（鲸港）· " + hint +
            (Data == null ? "" : "\n更新于 " + DateText(Data.Fetched)));
        bool shop = Page.Content == market, main = Page.Content == dashboard;
        bool settings = Page.Content == connect && (Multiple || (Live || IsDemo) && !(Clock.Blocked && Data == null));
        Header.Visibility = Footer.Visibility = ShowIf(Page.Content is not (ActionView or TerminalView));
        Tabs.Visibility = ShowIf(!settings);
        Back.Visibility = SettingsTitle.Visibility = ShowIf(settings);
        Back.IsEnabled = !validating;
        Mine.Content = PanelTab.Home.Title;
        var extra = Selected == PanelTab.Home ? VisibleTabs.Skip(1).FirstOrDefault() : Selected;
        ExtraTab.Tag = extra;
        ExtraTab.ToolTip = extra?.Title;
        ExtraTab.Content = new TextBlock { Text = extra?.Title, MaxWidth = 72, TextTrimming = TextTrimming.CharacterEllipsis };
        ExtraTab.Visibility = ShowIf(extra != null);
        MoreTabs.Visibility = ShowIf(!settings);
        Mine.SetResourceReference(BackgroundProperty, Selected == PanelTab.Home ? "CardFill" : "Clear");
        ExtraTab.SetResourceReference(BackgroundProperty, Selected == PanelTab.Home ? "Clear" : "CardFill");
        DemoBadge.Visibility = LeaveDemo.Visibility = ShowIf(IsDemo);
        SearchButton.Visibility = ShowIf(main);
        Gear.Visibility = ShowIf(!settings);
        Gear.IsEnabled = !validating;
        Reload.Visibility = ShowIf(main || shop && !IsDemo);
        Reload.IsEnabled = shop ? market.CanRefresh : CanRefreshPrimary(now) || ActiveAccounts.Any(x => x.CanRefresh(now));
        Reload.Content = (shop ? market.Loading : Busy || ActiveAccounts.Any(x => x.Busy)) ? "\uE895" : "\uE72C";
        Stamp.Visibility = ShowIf(!IsDemo);
        Stamp.Text = shop ? market.Status : Multiple ? hint : !Live ? "未连接" : Clock.Blocked ? "验证未通过" :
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
        if (!Options.Allows("instances.read") || !IsVisible || Busy || Page.Content is ActionView || Actions.Sending) return;
        if (IsDemo) { Data = Options.Limit(Demo.Snapshot(Now)); Render(); return; }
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
            key = Api.NormalizeKey(key);
            if (input != null && HasKey(Manifest.Id, key)) throw new CloudError("该密钥已用于其他监控账号。");
            var policy = Options.Copy();
            if (input != null && key != Key) policy.ResetConnection(Manifest);
            var data = policy.Limit(await Api.Snapshot(key, request.Token, policy.Allows("balance.read")));
            if (request.IsCancellationRequested) return;
            if (input != null)
            {
                LocalFiles.Save(PluginFile, policy);
                try { credentials.Save(key); }
                catch
                {
                    LocalFiles.Save(PluginFile, Options);
                    throw;
                }
                Options = policy;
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
            else { Clock.Fail(error, Now); goHome = Data == null && !Multiple && Clock.Blocked && Page.Content == dashboard; }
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
    void HomeClick(object s, RoutedEventArgs e) => Home();
    void DisconnectClick(object s, RoutedEventArgs e) => Disconnect();
    void QuitClick(object s, RoutedEventArgs e) => Application.Current.Shutdown();
}
