using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using Microsoft.Win32;

namespace HallE.Windows.UI;

public enum AppTheme
{
    GrafitoDark,
    GrafitoLight,
    HighContrast
}

/// <summary>
/// Follows the Windows app theme (light/dark) and High Contrast. Every brush in
/// the UI is referenced dynamically by key, so swapping the palette entries in
/// Application.Resources restyles open windows too.
/// </summary>
internal static class ThemeManager
{
    // Keys keep their historic names so every call site stays valid.
    internal static readonly string[] BrushKeys =
    [
        "BackgroundBrush", "PanelBrush", "PanelRaisedBrush", "PanelHoverBrush", "MintBrush", "MintDarkBrush",
        "PaperBrush", "InkBrush", "TextBrush", "MutedTextBrush", "BorderBrush", "CardBorderBrush", "DangerBrush",
        "DangerBackgroundBrush", "WarningBrush", "WarningBackgroundBrush", "ScrimBrush", "DisabledTextBrush",
        "PrimaryDisabledTextBrush", "FocusBrush", "FieldBorderBrush"
    ];

    // Grafito Oscuro: docs/design/grafito/GRAFITO.md surfaces and text.
    // Warning and danger background were added so they differ from body text
    // and from the window tone (WCAG >= 4.5:1 on their own surfaces).
    private static readonly IReadOnlyDictionary<string, Color> Dark = Palette(
        ("BackgroundBrush", "#33353A"), ("PanelBrush", "#43464D"), ("PanelRaisedBrush", "#4A4D55"),
        ("PanelHoverBrush", "#50545C"), ("MintBrush", "#60A5FA"), ("MintDarkBrush", "#50545C"),
        ("PaperBrush", "#F6F4F0"), ("InkBrush", "#1D1A17"), ("TextBrush", "#EEF0F3"),
        ("MutedTextBrush", "#C3C7CE"), ("BorderBrush", "#50545C"), ("CardBorderBrush", "#43464D"),
        ("DangerBrush", "#FF9B92"), ("DangerBackgroundBrush", "#4D3537"), ("WarningBrush", "#F2C879"),
        ("WarningBackgroundBrush", "#33353A"), ("ScrimBrush", "#E633353A"), ("DisabledTextBrush", "#C3C7CE"),
        ("PrimaryDisabledTextBrush", "#1D1A17"), ("FocusBrush", "#EEF0F3"),
        // Interactive edge of fields, passwords and pickers (>= 3:1 on card, window
        // and raised popup). BorderBrush stays the decorative, tone-on-tone edge.
        ("FieldBorderBrush", "#9CA1AA"));

    // Grafito Claro: same family, light surfaces, ink text, graphite primary button.
    private static readonly IReadOnlyDictionary<string, Color> Light = Palette(
        ("BackgroundBrush", "#F2F2F0"), ("PanelBrush", "#FFFFFF"), ("PanelRaisedBrush", "#ECECE9"),
        ("PanelHoverBrush", "#E3E3E0"), ("MintBrush", "#1E5BC6"), ("MintDarkBrush", "#E3E3E0"),
        ("PaperBrush", "#2E3036"), ("InkBrush", "#FFFFFF"), ("TextBrush", "#1F2125"),
        ("MutedTextBrush", "#4D5158"), ("BorderBrush", "#878B93"), ("CardBorderBrush", "#DADAD6"),
        ("DangerBrush", "#A8231B"), ("DangerBackgroundBrush", "#FBE9E7"), ("WarningBrush", "#7A4A00"),
        ("WarningBackgroundBrush", "#FFF4E0"), ("ScrimBrush", "#E6F2F2F0"), ("DisabledTextBrush", "#4D5158"),
        ("PrimaryDisabledTextBrush", "#FFFFFF"), ("FocusBrush", "#1F2125"),
        ("FieldBorderBrush", "#7A7E86"));

    public static AppTheme Current { get; private set; } = AppTheme.GrafitoDark;

    public static AppTheme Detect()
    {
        if (SystemParameters.HighContrast)
            return AppTheme.HighContrast;
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize");
            if (key?.GetValue("AppsUseLightTheme") is int useLight)
                return useLight == 0 ? AppTheme.GrafitoDark : AppTheme.GrafitoLight;
        }
        catch
        {
            // Older or locked-down systems: keep the Grafito dark default.
        }
        return AppTheme.GrafitoDark;
    }

    public static IReadOnlyDictionary<string, Color> ColorsFor(AppTheme theme) => theme switch
    {
        AppTheme.GrafitoLight => Light,
        AppTheme.HighContrast => HighContrastColors(),
        _ => Dark
    };

    /// <summary>Applies the detected theme and keeps following Windows while the app runs.</summary>
    public static void Initialize(Application app)
    {
        Apply(app, Detect());
        EventManager.RegisterClassHandler(typeof(Window), FrameworkElement.LoadedEvent,
            new RoutedEventHandler((sender, _) => { if (sender is Window window) ApplyTitleBar(window); }));
        SystemParameters.StaticPropertyChanged += (_, e) =>
        {
            if (e.PropertyName == nameof(SystemParameters.HighContrast))
                app.Dispatcher.BeginInvoke(() => Apply(app, Detect()));
        };
        SystemEvents.UserPreferenceChanged += (_, e) =>
        {
            if (e.Category is UserPreferenceCategory.General or UserPreferenceCategory.Color or UserPreferenceCategory.VisualStyle)
                app.Dispatcher.BeginInvoke(() => Apply(app, Detect()));
        };
    }

    public static void Apply(Application app, AppTheme theme)
    {
        Current = theme;
        foreach (var (key, color) in ColorsFor(theme))
        {
            var brush = new SolidColorBrush(color);
            brush.Freeze();
            app.Resources[key] = brush;
        }
        // System colours already encode disabled state in High Contrast (GrayText);
        // fading them would break the user's chosen contrast.
        app.Resources["DisabledOpacity"] = theme == AppTheme.HighContrast ? 1.0 : 0.45;
        // White cards on the light window tone and system-coloured cards in High
        // Contrast need a drawn edge; Grafito dark separates by tone alone.
        app.Resources["CardBorderThickness"] = new Thickness(theme == AppTheme.GrafitoDark ? 0 : 1);
        foreach (Window window in app.Windows)
            ApplyTitleBar(window);
    }

    // High Contrast uses the system pairs only: Window/WindowText for content,
    // ButtonFace/ButtonText for primary actions and Highlight for selection and focus.
    private static IReadOnlyDictionary<string, Color> HighContrastColors()
    {
        var window = SystemColors.WindowColor;
        var text = SystemColors.WindowTextColor;
        var highlight = SystemColors.HighlightColor;
        return new Dictionary<string, Color>
        {
            ["BackgroundBrush"] = window,
            ["PanelBrush"] = window,
            ["PanelRaisedBrush"] = window,
            ["PanelHoverBrush"] = window,
            ["MintBrush"] = highlight,
            ["MintDarkBrush"] = window,
            ["PaperBrush"] = SystemColors.ControlColor,
            ["InkBrush"] = SystemColors.ControlTextColor,
            ["TextBrush"] = text,
            ["MutedTextBrush"] = text,
            ["BorderBrush"] = text,
            ["CardBorderBrush"] = text,
            ["DangerBrush"] = text,
            ["DangerBackgroundBrush"] = window,
            ["WarningBrush"] = HighContrastWarning(window, text, highlight),
            ["WarningBackgroundBrush"] = window,
            ["ScrimBrush"] = window,
            ["DisabledTextBrush"] = SystemColors.GrayTextColor,
            ["PrimaryDisabledTextBrush"] = SystemColors.GrayTextColor,
            ["FocusBrush"] = highlight,
            ["FieldBorderBrush"] = text
        };
    }

    // Warnings need their own system colour so they are not mistaken for body
    // text. HotTrack (the hyperlink colour) is the remaining system foreground
    // that is neither disabled text nor selection; fall back to Highlight when a
    // custom theme makes it unreadable or identical to the text colour.
    private static Color HighContrastWarning(Color window, Color text, Color highlight)
    {
        var hotTrack = SystemColors.HotTrackColor;
        if (hotTrack != text && Contrast(hotTrack, window) >= 4.5)
            return hotTrack;
        return highlight != text && Contrast(highlight, window) >= 4.5 ? highlight : text;
    }

    private static IReadOnlyDictionary<string, Color> Palette(params (string Key, string Hex)[] entries) =>
        entries.ToDictionary(e => e.Key, e => (Color)ColorConverter.ConvertFromString(e.Hex));

    // Dark title bar for the dark palette; light otherwise. Ignored on Windows builds without the attribute.
    private static void ApplyTitleBar(Window window)
    {
        try
        {
            var handle = new WindowInteropHelper(window).Handle;
            if (handle == IntPtr.Zero)
                return;
            var dark = Current == AppTheme.GrafitoDark ? 1 : 0;
            _ = DwmSetWindowAttribute(handle, DwmUseImmersiveDarkMode, ref dark, sizeof(int));
        }
        catch (Exception ex) when (ex is DllNotFoundException or EntryPointNotFoundException)
        {
            // Pre-Windows 10 builds keep the default title bar.
        }
    }

    private const int DwmUseImmersiveDarkMode = 20;

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);

    /// <summary>WCAG relative-luminance contrast ratio.</summary>
    public static double Contrast(Color first, Color second)
    {
        static double Linear(byte channel)
        {
            var value = channel / 255d;
            return value <= 0.04045 ? value / 12.92 : Math.Pow((value + 0.055) / 1.055, 2.4);
        }
        static double Luminance(Color c) => 0.2126 * Linear(c.R) + 0.7152 * Linear(c.G) + 0.0722 * Linear(c.B);
        var a = Luminance(first);
        var b = Luminance(second);
        return (Math.Max(a, b) + 0.05) / (Math.Min(a, b) + 0.05);
    }
}
