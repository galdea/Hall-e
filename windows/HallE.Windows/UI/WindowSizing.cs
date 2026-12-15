using System.Windows;

namespace HallE.Windows.UI;

internal static class WindowSizing
{
    private const double ScreenMargin = 16;

    /// <summary>
    /// Keeps the initial and minimum size inside the usable screen area
    /// (taskbar excluded, in device-independent pixels), so 1920x1080 at 150 %
    /// and 1366x768 at 125 % never open a window taller than the screen.
    /// </summary>
    public static void FitToWorkArea(Window window)
    {
        var area = SystemParameters.WorkArea;
        var maxWidth = Math.Max(320, area.Width - ScreenMargin);
        var maxHeight = Math.Max(320, area.Height - ScreenMargin);

        window.MinWidth = Math.Min(window.MinWidth, maxWidth);
        window.MinHeight = Math.Min(window.MinHeight, maxHeight);
        if (window.Width > maxWidth) window.Width = maxWidth;
        if (window.Height > maxHeight) window.Height = maxHeight;
    }
}
