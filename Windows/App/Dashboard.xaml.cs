namespace Narwhal;

internal record Detail(string Key, string Value, Visibility Copy = Visibility.Collapsed);
internal sealed class CardModel(Instance vm, PanelWindow app, DateTimeOffset now, Guid? expanded)
{
    public Instance Vm => vm;
    public Pending? Pending => app.IsDemo ? null : app.Actions.Find(vm);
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
    public string Price => vm.PriceMonthly == null ? "月价未知" : Money(vm.PriceMonthly) + "/月";
    public Visibility Auto => ShowIf(vm.AutoRenew == true);
    public string CpuText => vm.CpuPct >= 0 ? $"{vm.CpuPct:0.#}%" : "—";
    public double CpuValue => Math.Clamp(vm.CpuPct ?? 0, 0, 100);
    public string RamText => vm.Memory != null ? $"{vm.Memory:0.#}%" : "—";
    public double RamValue => Math.Min(vm.Memory ?? 0, 100);
    double? Traffic => vm.Traffic(app.IsDemo ? 1073741824 : app.Prefs.Divisor);
    public double TrafficValue => vm.MonthlyTrafficGb > 0 ? Math.Min(100, 100 * (Traffic ?? 0) / vm.MonthlyTrafficGb.Value) : 0;
    public string TrafficText => (Traffic?.ToString("0.##") ?? "—") + (vm.MonthlyTrafficGb switch
    { null => " GB / —", 0 => " GB / 不限", _ => $" / {vm.MonthlyTrafficGb:0.##} GB" });
    public bool ConsoleEnabled => app.CanConnect(vm);
    public bool RenewEnabled => !app.Busy && app.Healthy && vm.Power is "运行中" or "已停止";
    public bool RestartEnabled => !app.Busy && app.Healthy && vm.Running;
    public Visibility Normal => ShowIf(Pending == null);
    public Visibility Waiting => ShowIf(Pending != null);
    public string Resolve => $"核对{Pending?.Label}结果…";
    public IEnumerable<Detail> Details
    {
        get
        {
            if (expanded != vm.Id) yield break;
            yield return new("实例 ID", vm.Id.ToString(), Visibility.Visible);
            if (!string.IsNullOrEmpty(vm.MachineEntryHost)) yield return new("入口地址", vm.MachineEntryHost, Visibility.Visible);
            yield return new("系统", vm.OsName ?? vm.OsImage ?? "—");
            yield return new("配置", $"{Units(vm.Cpu, "核")} · {Units(vm.RamMb, "MB")} · {Units(vm.DiskGb, "GB")}");
            yield return new("已用内存", Units(vm.RamUsedMb, "MB"));
            yield return new("带宽", vm.BandwidthMbps == 0 ? "不限" : Units(vm.BandwidthMbps, "Mbps"));
            yield return new("到期时间", DateText(vm.Expiry));
            yield return new("自动续费", ToggleText(vm.AutoRenew));
        }
    }
}

internal partial class Dashboard : UserControl
{
    readonly PanelWindow app;
    Guid? expanded;
    public Dashboard(PanelWindow host)
    {
        app = host;
        InitializeComponent();
        Filter.ItemsSource = new[] { "全部", "待处理", "运行中", "已停止", "未知" };
        Filter.SelectedIndex = 0;
    }
    public void Reset()
    {
        expanded = null;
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
        Stats.Visibility = ShowIf(app.Data != null);
        Running.Text = $"{running} / {app.Data?.Instances.Count}";
        Issues.Text = issues.ToString();
        Balance.Text = Money(app.Data?.Balance);
        Message.Text = app.Clock.Error ?? (app.Clock.Stale(Now) ? "数据已过期，请刷新。" :
            app.Actions.StorageFailed && !app.IsDemo ? Operations.StorageError : app.Notice);
        Message.ToolTip = Message.Text;
        Notice.Visibility = ShowIf(!string.IsNullOrEmpty(Message.Text));
        RefreshList();
    }
    void RefreshList()
    {
        if (Rows == null) return;
        var now = Now;
        var all = app.Data?.Instances ?? [];
        if (expanded != null && !all.Any(v => v.Id == expanded)) expanded = null;
        var cards = all.Where(v => v.Matches(Search.Text)).Select(v => new CardModel(v, app, now, expanded))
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
        Rows.ItemsSource = cards;
        Empty.Text = cards.Count != 0 ? "" : app.Data == null ? app.Busy ? "正在同步实例…" : "点击右上角刷新重试" :
            all.Count == 0 ? "暂无 VPS" : "没有符合条件的实例";
        if (cards.FirstOrDefault(c => c.Vm.Id == expanded) is { } active) Rows.ScrollIntoView(active);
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
        expanded = expanded == vm.Id ? null : vm.Id;
        RefreshList();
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
