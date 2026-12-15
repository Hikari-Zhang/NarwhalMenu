global using System.IO;
global using System.Windows;
global using System.Windows.Controls;
global using System.Windows.Input;
global using System.Windows.Media;
global using System.Windows.Threading;
global using static Narwhal.Display;
using System.Globalization;
using System.Diagnostics;

namespace Narwhal;

internal static class Display
{
    public static string Money(decimal? n) => n.HasValue ? "$" + n.Value.ToString("0.00##", CultureInfo.InvariantCulture) : "—";
    public static string DateText(DateTimeOffset? d) => d?.LocalDateTime.ToString("yyyy/MM/dd HH:mm:ss") ?? "—";
    public static string ToggleText(bool? b) => b switch { true => "已开启", false => "已关闭", _ => "未知" };
    public static string Units(long? n, string suffix) => n == null ? "—" : $"{n} {suffix}";
    public static Visibility ShowIf(bool visible) => visible ? Visibility.Visible : Visibility.Collapsed;
    public static DateTimeOffset Now => DateTimeOffset.UtcNow;
    public static void Browse(string url = "https://dash.fuckip.me/")
    {
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); }
        catch { MessageBox.Show("请手动访问 " + url, "NarwhalMenu"); }
    }
    public static void Theme(ResourceDictionary res, bool dark)
    {
        void Set(string key, string light, string night) =>
            res[key] = new SolidColorBrush((Color)ColorConverter.ConvertFromString(dark ? night : light));
        Set("Ink", "#202328", "#F0F3F5");
        res["Clear"] = Brushes.Transparent;
        Set("Secondary", "#656C73", "#B0B5BD");
        Set("Accent", "#007D96", "#4CD4E8");
        Set("Green", "#008765", "#36D3A3");
        Set("Orange", "#CA5A00", "#FFA139");
        Set("CardFill", "#FFFFFF", "#303237");
        Set("Field", "#E4E8EC", "#44474E");
        Set("Track", "#E6EAED", "#555960");
        Set("Rule", "#DCE0E4", "#474B51");
        Set("Top", "#EDF6F8", "#1B2A31");
        Set("Bottom", "#FAFAFB", "#202125");
        res["Backdrop"] = new LinearGradientBrush(((SolidColorBrush)res["Top"]).Color, ((SolidColorBrush)res["Bottom"]).Color, 90);
    }
}

internal record Settings(int Interval = 30, int Scale = 0)
{
    public double Divisor => Scale switch { 1 => 1e9, 2 => 1, _ => 1073741824 };
}
