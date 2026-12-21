namespace Narwhal;

internal record Detail(string Key, string Value, Visibility Copy = Visibility.Collapsed);
internal sealed record AccountHeader(Guid? AccountId, PluginManifest Provider, string Label, bool Collapsed,
    int Matches, int? Total, string Stamp)
{
    public string Count => Total == null ? "—" : Total == Matches ? $"{Total}" : $"{Matches}/{Total}";
    public string Arrow => Collapsed ? "\uE76C" : "\uE70D";
    public string Hint => (Collapsed ? "展开 " : "折叠 ") + Label;
    public string? Website => Provider.Website;
    public Visibility WebsiteVisible => ShowIf(Website != null);
    public string WebsiteHint => "打开" + Provider.DisplayName + "控制台";
}

internal sealed class CardModel(Instance vm, PanelWindow app, DateTimeOffset now, Guid? expanded, ReadConnection? source = null)
{
    public Instance Vm => vm;
    public Guid? AccountId => source?.Account.Id;
    bool Has(string capability) => source == null ? app.Options.Allows(capability) :
        capability == "metrics.read" ? source.Account.Metrics : capability == "traffic.read" && source.Account.Traffic;
    public Pending? Pending => source != null || app.IsDemo ? null : app.Actions.Find(vm);
    public int Priority => vm.Priority(now);
    public bool Issue => Pending != null || Priority < 3;
    public Visibility Open => ShowIf(expanded == vm.Id);
    public string Arrow => expanded == vm.Id ? "\uE70E" : "\uE76C";
    public string Status => (Pending != null ? "◷ " : "● ") + vm.Power;
    public Brush Color => (Brush)app.FindResource(vm.Running ? "Green" : vm.Power is "已停止" or "未知" ? "Secondary" : "Orange");
    public Brush ExpiryColor => (Brush)app.FindResource(vm.Due(now) ? "Orange" : "Secondary");
    public string Expiry
    {
        get
        {
            if (vm.Expiry is not { } expiry) return "到期时间未知";
            var days = (expiry.LocalDateTime.Date - now.LocalDateTime.Date).Days;
            return "▣  " + (expiry <= now ? "已到期" : days switch
            {
                0 => "今天到期",
                1 => "明天到期",
                <= 7 => $"{days} 天后到期",
                _ => $"{expiry.LocalDateTime:yyyy/MM/dd} 到期"
            });
        }
    }
    bool IsQQG => source?.Account.Provider == QQGPlugin.PluginId;
    public string? QQGUrl => IsQQG && uint.TryParse(vm.ExternalId, out var id) && id > 0
        ? $"https://www.qqg.net/productdetail.htm?id={id}" : null;
    public Visibility QQGLink => ShowIf(QQGUrl != null);
    public string? SampleNotice
    {
        get
        {
            if (Metrics != Visibility.Visible) return vm.MonitorNotice;
            var delayed = new List<string>();
            if (vm.CpuSample < now.AddMinutes(-10)) delayed.Add("CPU");
            if (vm.MemorySample < now.AddMinutes(-10)) delayed.Add("内存");
            if (delayed.Count == 0) return vm.MonitorNotice;
            return string.Join("、", delayed) + "采样延迟 · 展开查看时间";
        }
    }
    public Visibility NoticeVisible => ShowIf(SampleNotice != null);
    public string Price => IsQQG ? vm.RenewalPrice ?? "续费价未知" : vm.PriceMonthly == null ? "月价未知" : Money(vm.PriceMonthly) + "/月";
    public Visibility Auto => ShowIf(vm.AutoRenew == true);
    public string CpuText => vm.CpuPct >= 0 ? $"{vm.CpuPct:0.#}%" : "—";
    public double CpuValue => Math.Clamp(vm.CpuPct ?? 0, 0, 100);
    public string RamText => vm.Memory != null ? $"{vm.Memory:0.#}%" : "—";
    public double RamValue => Math.Min(vm.Memory ?? 0, 100);
    double? Traffic => vm.Traffic(app.IsDemo ? 1073741824 : app.Prefs.Divisor);
    public double TrafficValue => vm.MonthlyTrafficGb > 0 ? Math.Min(100, 100 * (Traffic ?? 0) / vm.MonthlyTrafficGb.Value) : 0;
    public string TrafficText => (Traffic?.ToString("0.##") ?? "—") + (vm.MonthlyTrafficGb switch
    { null => " GB / —", 0 => " GB / 不限", _ => $" / {vm.MonthlyTrafficGb:0.##} GB" });
    public Visibility Metrics => ShowIf(Has("metrics.read") && !app.Options.HiddenFields.Contains("CPU 与内存"));
    public Visibility Usage => ShowIf(Has("traffic.read") && !app.Options.HiddenFields.Contains("月流量"));
    public Visibility ShowPrice => ShowIf(!app.Options.HiddenFields.Contains("价格"));
    public Visibility ShowExpiry => ShowIf(!app.Options.HiddenFields.Contains("到期日"));
    public Visibility ShowRenew => ShowIf(source == null && app.Options.Allows(Operation.Renew));
    public Visibility ShowRestart => ShowIf(source == null && app.Options.Allows(Operation.Restart));
    public Visibility ShowConsole => ShowIf(Has("console.connect"));
    public bool ConsoleEnabled => source == null && app.CanConnect(vm);
    public bool RenewEnabled => !app.Busy && app.Healthy && vm.Power is "运行中" or "已停止";
    public bool RestartEnabled => !app.Busy && app.Healthy && vm.Running;
    public Visibility Normal => ShowIf(source == null && Pending == null);
    public Visibility Waiting => ShowIf(Pending != null);
    public string Resolve => $"核对{Pending?.Label}结果…";
    public IEnumerable<Detail> Details
    {
        get
        {
            if (expanded != vm.Id) yield break;
            yield return new("实例 ID", vm.DisplayId, Visibility.Visible);
            if (!string.IsNullOrEmpty(vm.MachineEntryHost)) yield return new("入口地址", vm.MachineEntryHost, Visibility.Visible);
            yield return new("系统", vm.OsName ?? vm.OsImage ?? "—");
            yield return new("配置", $"{Units(vm.Cpu, "核")} · {Units(vm.RamMb, "MB")} · {Units(vm.DiskGb, "GB")}");
            if (Has("metrics.read"))
            {
                yield return new("已用内存", Units(vm.RamUsedMb, "MB"));
                yield return new("CPU", CpuText);
                if (vm.CpuSample != null) yield return new("CPU 采样", DateText(vm.CpuSample));
                if (vm.MemorySample != null) yield return new("内存采样", DateText(vm.MemorySample));
            }
            if (Has("traffic.read")) yield return new("月流量", TrafficText);
            yield return new(IsQQG ? "续费价" : "月价", Price);
            if (!IsQQG) yield return new("带宽", vm.BandwidthMbps == 0 ? "不限" : Units(vm.BandwidthMbps, "Mbps"));
            yield return new("到期时间", DateText(vm.Expiry));
            if (!IsQQG) yield return new("自动续费", ToggleText(vm.AutoRenew));
        }
    }
}

internal partial class Dashboard : UserControl
{
    readonly PanelWindow app;
    Guid? expanded, expandedSource;
    public Dashboard(PanelWindow host)
    {
        app = host;
        InitializeComponent();
        Filter.ItemsSource = new[] { "全部", "待处理", "运行中", "已停止", "未知" };
        Filter.SelectedIndex = 0;
    }
    public void Reset()
    {
        expanded = expandedSource = null;
        Search.Clear();
        Filter.SelectedIndex = 0;
        Search.Visibility = Visibility.Collapsed;
        Heading.Visibility = Visibility.Visible;
        Rows.ItemsSource = null;
    }
    public void ToggleSearch()
    {
        if (Search.Visibility == Visibility.Visible) { Search.Clear(); Search.Visibility = Visibility.Collapsed; Heading.Visibility = Visibility.Visible; }
        else { Search.Visibility = Visibility.Visible; Heading.Visibility = Visibility.Collapsed; Search.Focus(); }
    }
    public void Render(int running, int issues)
    {
        Heading.Text = app.Selected.Title;
        BalanceStat.Visibility = ShowIf(app.Multiple || app.Options.Allows("balance.read"));
        Stats.Columns = app.Multiple || app.Options.Allows("balance.read") ? 3 : 2;
        Stats.Visibility = ShowIf(app.Multiple || app.Data != null);
        Running.Text = $"{running} / {app.Data?.Instances.Count}";
        Issues.Text = issues.ToString();
        BalanceLabel.Text = app.Multiple ? "已同步账号" : "可用余额";
        Balance.Text = Money(app.Data?.Balance);
        if (app.Multiple)
        {
            var primary = app.Live && app.Data != null && !app.Clock.Dim(Now);
            var current = app.ActiveAccounts.Where(r => r.Current).ToArray();
            var count = current.Sum(r => r.Data!.Instances.Count) + (primary ? app.Data!.Instances.Count : 0);
            Running.Text = $"{running} / {count}";
            Balance.Text = $"{current.Length + (primary ? 1 : 0)} / {app.ActiveAccounts.Count() + (app.Live ? 1 : 0)}";
        }
        Message.Text = app.Clock.Error ?? (app.Clock.Stale(Now) ? "数据已过期，请刷新。" :
            app.Actions.StorageFailed && !app.IsDemo ? Operations.StorageError : app.Notice);
        var errors = app.ActiveAccounts.Where(x => x.Clock.Dim(Now)).Select(x =>
            x.Label + " · " + (x.Clock.Error ?? "数据已过期") + (x.Data == null ? "" : $" · 缓存 {x.Data.Fetched.LocalDateTime:HH:mm:ss}"));
        Message.Text = string.Join("\n", errors.Prepend(Message.Text).Where(t => !string.IsNullOrEmpty(t)));
        Message.ToolTip = Message.Text;
        Notice.Visibility = ShowIf(!string.IsNullOrEmpty(Message.Text));
        RefreshList();
    }
    void RefreshList()
    {
        if (Rows == null) return;
        var now = Now;
        var rows = new List<object>();
        void AddGroup(ReadConnection? source)
        {
            var provider = source?.Manifest ?? app.Manifest;
            if (app.Selected.Provider is { } selected && selected != provider.Id) return;
            var id = source?.Account.Id;
            var data = source == null ? app.Data : source.Data;
            var cards = (data?.Instances ?? [])
                .Where(v => app.Selected.Matches(v, now) && v.Matches(Search.Text))
                .Select(v => new CardModel(v, app, now, expandedSource == id ? expanded : null, source))
                .Where(c => Filter.SelectedIndex switch
                {
                    1 => c.Issue,
                    2 => c.Vm.Running,
                    3 => c.Vm.Power == "已停止",
                    4 => c.Vm.Power == "未知",
                    _ => true
                })
                .OrderBy(c => c.Priority).ThenBy(c => c.Priority < 3 ? c.Vm.Expiry ?? DateTimeOffset.MaxValue : now)
                .ThenBy(c => c.Vm.Name).ThenBy(c => c.Vm.Id).ToList();
            if (!app.IsDemo)
            {
                var clock = source?.Clock ?? app.Clock;
                var stamp = (source?.Busy ?? app.Busy) ? "同步中…" : clock.Error != null ? "同步失败" :
                    clock.Stale(now) ? "已过期" : data == null ? "待同步" : $"{data.Fetched.LocalDateTime:T}";
                var collapsed = app.Options.IsCollapsed(id);
                rows.Add(new AccountHeader(id, provider, source?.Label ?? provider.DisplayName + " · 主账号",
                    collapsed, cards.Count, data?.Instances.Count, stamp));
                if (collapsed) return;
            }
            rows.AddRange(cards);
        }

        if (app.Live || app.IsDemo) AddGroup(null);
        foreach (var source in app.ActiveAccounts) AddGroup(source);
        Rows.ItemsSource = rows;
        Empty.Text = rows.OfType<CardModel>().Any() || rows.OfType<AccountHeader>().Any(h => h.Collapsed) ? "" :
            !app.Multiple && app.Data == null ? app.Busy ? "正在同步实例…" : "点击右上角刷新重试" :
            app.Data?.Instances.Count == 0 && !app.Multiple ? "暂无 VPS" : "没有符合条件的实例";
        if (rows.OfType<CardModel>().FirstOrDefault(c => c.Vm.Id == expanded && c.AccountId == expandedSource) is { } active)
            Rows.ScrollIntoView(active);
    }
    void GroupClick(object sender, RoutedEventArgs e)
    {
        var header = (AccountHeader)((Button)sender).DataContext;
        try { app.ToggleGroup(header.AccountId); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            app.Notice = "无法保存账号分组状态，请检查本机存储。";
            app.Render();
            return;
        }
        if (expandedSource == header.AccountId) expanded = expandedSource = null;
        RefreshList();
        if (Rows.Items.OfType<AccountHeader>().FirstOrDefault(h => h.AccountId == header.AccountId) is { } current)
            Rows.ScrollIntoView(current);
    }
    void StatClick(object s, RoutedEventArgs e)
    {
        var index = int.Parse((string)((Button)s).Tag);
        if (index != 0) Filter.SelectedIndex = Filter.SelectedIndex == index ? 0 : index;
    }
    void FilterChanged(object s, RoutedEventArgs e) => RefreshList();
    void Dismiss(object s, RoutedEventArgs e) { app.Notice = null; Notice.Visibility = Visibility.Collapsed; }
    static CardModel Card(object s) => (CardModel)((Button)s).DataContext;
    void Expand(object s, RoutedEventArgs e)
    {
        var vm = Card(s).Vm;
        expanded = expanded == vm.Id && expandedSource == Card(s).AccountId ? null : vm.Id;
        expandedSource = Card(s).AccountId;
        RefreshList();
    }
    void ProviderClick(object s, RoutedEventArgs e)
    {
        if (((Button)s).DataContext is AccountHeader { Website: { } site }) Browse(site);
    }
    void QQGClick(object s, RoutedEventArgs e)
    {
        if (Card(s).QQGUrl is { } url) Browse(url);
    }
    void Commands(object s, RoutedEventArgs e) => app.Terminal(Card(s).Vm);
    void Renew(object s, RoutedEventArgs e) => app.Begin(Card(s).Vm, Operation.Renew);
    void Restart(object s, RoutedEventArgs e) => app.Begin(Card(s).Vm, Operation.Restart);
    void Resolve(object s, RoutedEventArgs e) { if (Card(s).Pending is { } p) app.Begin(Card(s).Vm, p.Kind); }
    void CopyValue(object s, RoutedEventArgs e)
    {
        try { Clipboard.SetText(((Detail)((Button)s).DataContext).Value); }
        catch { app.Notice = "剪贴板忙，请稍后重试。"; app.Render(); }
    }
}
