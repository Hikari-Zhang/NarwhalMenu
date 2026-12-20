namespace Narwhal;

internal record PlanCard(Plan Plan, Visibility Link)
{
    public string Price => Money(Plan.PriceMonthly) + " /月";
    public string Stock => !Plan.Available ? "售罄" : Plan.Remaining > 0 ? $"剩 {Plan.Remaining} 台" : "有货";
    public string Config => $"{Plan.Cpu} 核 · {Plan.RamMb} MB 内存 · {Plan.DiskGb} GB 硬盘";
    public string Quota => (Plan.BandwidthMbps == 0 ? "带宽不限" : $"{Plan.BandwidthMbps} Mbps") + " · "
        + (Plan.MonthlyTrafficGb == 0 ? "月流量不限" : $"{Plan.MonthlyTrafficGb} GB/月")
        + (Plan.MachineVmType is { Length: > 0 } type ? " · " + type : "");
    public string Owner => string.Join(" · ", new[] { Plan.OwnerName, Plan.MachineName }.Where(v => !string.IsNullOrEmpty(v)));
}

internal partial class MarketView : UserControl
{
    readonly PanelWindow app;
    readonly DispatcherTimer cooldown = new();
    readonly Dictionary<ComboBox, int[]> values = [];
    Plan[] plans = [];
    List<string> regions = [""];
    CancellationTokenSource? request;
    DateTimeOffset retry;
    DateTimeOffset? fetched;
    bool demo, active, updating;
    string? problem;
    public bool Loading => request != null;
    public bool CanRefresh => !Loading && !demo && Now >= retry;
    public string Status => Loading ? "正在获取套餐…" : fetched != null ? $"套餐更新于 {fetched.Value.LocalDateTime:HH:mm:ss}" : "公开套餐";
    public MarketView(PanelWindow host)
    {
        app = host;
        InitializeComponent();
        void Minimum(ComboBox box, string name, string unit, params int[] options)
        {
            values.Add(box, [0, .. options]);
            box.ItemsSource = options.Select(n => $"{name} ≥{n} {unit}").Prepend(name + " 不限").ToList();
        }
        Minimum(Cpu, "CPU", "核", 1, 2, 3, 4);
        Minimum(Ram, "内存", "MB", 64, 128, 192, 256, 512, 1024, 2048);
        Minimum(Disk, "磁盘", "GB", 1, 2, 3, 5, 10, 20, 50, 100);
        Minimum(Bandwidth, "带宽", "Mbps", 100, 200, 300, 500, 1000, 2000);
        Minimum(Traffic, "月流量", "GB", 100, 200, 300, 500, 1000, 2000);
        Sort.ItemsSource = new[] { "月价从低到高", "月价从高到低", "最新上架" };
        Region.ItemsSource = new[] { "全部地区" };
        cooldown.Tick += (_, _) =>
        {
            cooldown.Stop();
            if (!active) return;
            if (!CanRefresh) Cooldown();
            else if (fetched == null && problem == null) Refresh();
            else app.Render();
        };
        Reset();
    }

    void Reset()
    {
        updating = true;
        Query.Clear();
        Budget.Clear();
        InStock.IsChecked = true;
        foreach (var box in values.Keys) box.SelectedIndex = 0;
        Region.SelectedIndex = Sort.SelectedIndex = 0;
        updating = false;
        Apply();
    }
    void Apply()
    {
        if (updating || Rows == null) return;
        int Min(ComboBox box) => values[box][Math.Max(0, box.SelectedIndex)];
        var filter = new PlanFilter(Query.Text, regions[Math.Max(Region.SelectedIndex, 0)], Budget.Text,
            InStock.IsChecked == true, Min(Cpu), Min(Ram), Min(Disk), Min(Bandwidth), Min(Traffic), Sort.SelectedIndex);
        var result = filter.Apply(plans).Select(p => new PlanCard(p, ShowIf(!demo))).ToArray();
        Count.Text = Loading ? "正在获取套餐…" : $"{result.Length} 个套餐";
        Error.Text = filter.Invalid ? "请填写有效的美元月价。" : problem;
        Error.Visibility = ShowIf(!string.IsNullOrEmpty(Error.Text));
        Rows.ItemsSource = result;
    }
    void Install(Plan[] items)
    {
        plans = items;
        problem = null;
        fetched = Now;
        var selected = regions[Math.Max(Region.SelectedIndex, 0)];
        updating = true;
        regions = items.Select(p => p.Region).Append(selected).Where(k => k.Length > 0).Distinct().Order().Prepend("").ToList();
        Region.ItemsSource = regions.Select(k => k == "" ? "全部地区" : RegionNames.Label(k)).ToList();
        Region.SelectedIndex = regions.IndexOf(selected);
        updating = false;
        Apply();
    }
    public void Open()
    {
        if (!app.Options.Allows("catalog.read")) return;
        active = true;
        if (demo != app.IsDemo)
        {
            demo = app.IsDemo;
            Install([]);
            fetched = null;
            Reset();
        }
        if (demo) Install(Demo.Plans);
        else if (Now < retry) Cooldown();
        else if (fetched == null || Now >= fetched.Value.AddSeconds(60)) Refresh();
    }
    void Cooldown()
    {
        cooldown.Stop();
        if (!active || demo || Now >= retry) return;
        cooldown.Interval = TimeSpan.FromMilliseconds(Math.Clamp((retry - Now).TotalMilliseconds + 10, 20, 86400000));
        cooldown.Start();
    }
    public async void Refresh()
    {
        if (!active || !app.Options.Allows("catalog.read") || !CanRefresh) return;
        using var task = new CancellationTokenSource();
        request = task;
        retry = Now.AddSeconds(7);
        problem = null;
        Apply();
        app.Render();
        try
        {
            var items = await app.Api.Plans(task.Token);
            if (request == task) Install(items);
        }
        catch (Exception e)
        {
            if (request != task) return;
            var error = e as CloudError ?? new CloudError("套餐加载失败。");
            if (error.RetrySeconds > 0) retry = Now.AddSeconds(error.RetrySeconds);
            problem = error.Blocked ? "平台暂时拒绝访问公开套餐。" : error.Message;
        }
        finally
        {
            if (request == task)
            {
                request = null;
                Cooldown();
                Apply();
                app.Render();
            }
        }
    }
    public void Clear()
    {
        Close();
        Install([]);
        fetched = null;
        Reset();
    }
    public void Close()
    {
        active = false;
        cooldown.Stop();
        var old = request;
        request = null;
        old?.Cancel();
    }
    void Changed(object s, RoutedEventArgs e) => Apply();
    void ResetClick(object s, RoutedEventArgs e) => Reset();
    void Details(object s, RoutedEventArgs e)
    {
        if (!demo && ((Button)s).DataContext is PlanCard card) Browse(card.Plan.DetailUrl);
    }
}
