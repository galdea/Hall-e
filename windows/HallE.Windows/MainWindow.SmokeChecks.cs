using HallE.Core;
using HallE.Windows.UI;
using NAudio.Wave;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;

namespace HallE.Windows;

public partial class MainWindow
{
    // Exercise the real meeting view using synthetic data in smoke-test storage.
    // This never activates an audio device or a cloud transcription provider.
    internal async Task VerifySmokeMeetingRefreshAsync()
    {
        if (!_smokeMode) throw new InvalidOperationException("This check requires isolated smoke-test storage.");
        var meeting = _library.CreateMeeting("Installation check", null, "en-US", CaptureMode.Microphone);
        _library.UpdateMeeting(meeting.Id, fresh => fresh with { Status = "recording" });
        await RefreshMeetingsAsync(meeting.Id);
        if (PlayPauseButton.IsEnabled || TranscribeButton.IsEnabled)
            throw new InvalidOperationException("An active recording must not be playable or transcribable.");

        // Generate a silent fixture, not a captured recording.
        using (var writer = new WaveFileWriter(_library.GetAudioPath(meeting.Id), new WaveFormat(48000, 16, 1)))
            writer.Write(new byte[9600], 0, 9600);
        _library.UpdateMeeting(meeting.Id, fresh => fresh with { Status = "ready", DurationSeconds = 0.1 });
        const string notes = "Synthetic installation check. No microphone or cloud provider was used.";
        if (CancelTranscriptionButton.Visibility != Visibility.Collapsed)
            throw new InvalidOperationException("Idle transcription should not offer cancellation.");
        SetTranscriptionUi(running: true);
        if (CancelTranscriptionButton.Visibility != Visibility.Visible || TranscribeButton.Visibility != Visibility.Collapsed)
            throw new InvalidOperationException("Only cancellation should be visible while transcribing.");
        SetTranscriptionUi(running: false);
        if (CancelTranscriptionButton.Visibility != Visibility.Collapsed || TranscribeButton.Visibility != Visibility.Visible)
            throw new InvalidOperationException("Transcription action was not restored.");
        NotesTextBox.Text = notes;
        _library.SaveTranscript(meeting.Id, "Synthetic transcript for startup verification.");
        await RefreshMeetingsAsync(meeting.Id);

        if (_selectedMeeting?.Status != "ready" || !PlayPauseButton.IsEnabled || !TranscribeButton.IsEnabled
            || NotesTextBox.Text != notes || _library.GetNotes(meeting.Id) != notes
            || TranscriptTextBox.Text != _library.GetTranscript(meeting.Id))
            throw new InvalidOperationException("The completed recording did not refresh correctly or preserve notes.");

        NotesTextBox.Text = notes + " Notes were edited and saved again.";
        await RefreshMeetingsAsync(meeting.Id);
        if (NotesTextBox.Text != _library.GetNotes(meeting.Id))
            throw new InvalidOperationException("A repeated meeting refresh lost the current notes.");
    }

    // Text pairs need 4.5:1; interactive edges (field borders, focus ring,
    // selection accent) need 3:1 against the card and window they sit on.
    // Focus and selection are measured against the surrounding surface, not the
    // control's own fill: the focus ring is drawn outside the button.
    private static readonly (string Foreground, string Background)[] SmokeTextPairs =
    [
        ("TextBrush", "BackgroundBrush"), ("TextBrush", "PanelBrush"), ("TextBrush", "PanelRaisedBrush"),
        ("MutedTextBrush", "BackgroundBrush"), ("MutedTextBrush", "PanelBrush"), ("MutedTextBrush", "PanelRaisedBrush"),
        ("InkBrush", "PaperBrush"), ("DangerBrush", "PanelBrush"), ("DangerBrush", "BackgroundBrush"),
        ("DangerBrush", "DangerBackgroundBrush"), ("WarningBrush", "WarningBackgroundBrush")
    ];

    private static readonly (string Foreground, string Background)[] SmokeInteractivePairs =
    [
        ("FieldBorderBrush", "PanelBrush"), ("FieldBorderBrush", "BackgroundBrush"), ("FieldBorderBrush", "PanelRaisedBrush"),
        ("FocusBrush", "PanelBrush"), ("FocusBrush", "BackgroundBrush"),
        ("MintBrush", "PanelBrush"), ("MintBrush", "BackgroundBrush")
    ];

    internal void VerifySmokeThemeContrast()
    {
        if (!_smokeMode) throw new InvalidOperationException("This check requires isolated smoke-test storage.");
        var app = Application.Current;
        var original = ThemeManager.Current;
        try
        {
            // Walk all three palettes, then restore the one Windows asked for.
            foreach (var theme in new[] { AppTheme.GrafitoDark, AppTheme.GrafitoLight, AppTheme.HighContrast })
            {
                VerifySmokePalette(theme, ThemeManager.ColorsFor(theme));
                ThemeManager.Apply(app, theme);
                VerifySmokeRenderedContrast(theme);
            }
        }
        finally
        {
            ThemeManager.Apply(app, original);
            UpdateLayout();
        }
    }

    private static void VerifySmokePalette(AppTheme theme, IReadOnlyDictionary<string, Color> colors)
    {
        foreach (var key in ThemeManager.BrushKeys)
            if (!colors.ContainsKey(key))
                throw new InvalidOperationException($"{theme} is missing the {key} colour.");

        static void Require(AppTheme theme, IReadOnlyDictionary<string, Color> colors, (string Foreground, string Background) pair, double minimum)
        {
            var contrast = ThemeManager.Contrast(colors[pair.Foreground], colors[pair.Background]);
            if (contrast < minimum)
                throw new InvalidOperationException($"{theme}: {pair.Foreground} on {pair.Background} is {contrast:F2}:1 (needs {minimum}:1).");
        }
        foreach (var pair in SmokeTextPairs) Require(theme, colors, pair, 4.5);
        foreach (var pair in SmokeInteractivePairs) Require(theme, colors, pair, 3.0);

        if (theme == AppTheme.HighContrast && colors["WarningBrush"] == colors["TextBrush"])
            throw new InvalidOperationException("High Contrast warnings must use a system colour distinct from body text.");
    }

    private void VerifySmokeRenderedContrast(AppTheme theme)
    {
        UpdateLayout();

        // Inspect the rendered label, not just the control's Foreground: an
        // implicit TextBlock style can override the foreground inside a template.
        VerifySmokeLabelContrast(this, "Imba Context", Background, theme);
        foreach (var button in new[] { TranscribeButton, OpenLibraryButton, DeleteAudioButton })
        {
            if (button.Template.FindName("Border", button) is not Border border)
                throw new InvalidOperationException("The button template did not render its background.");
            VerifySmokeLabelContrast(button, (string)button.Content, border.Background, theme);
            if (button.Template.FindName("FocusRing", button) is not Border ring || ring.BorderBrush is not SolidColorBrush)
                throw new InvalidOperationException("The button template did not render its focus ring.");
        }

        var originalSelection = MeetingDetailsTabControl.SelectedIndex;
        try
        {
            for (var selected = 0; selected < MeetingDetailsTabControl.Items.Count; selected++)
            {
                MeetingDetailsTabControl.SelectedIndex = selected;
                UpdateLayout();
                foreach (TabItem tab in MeetingDetailsTabControl.Items)
                {
                    if (tab.Template.FindName("TabBorder", tab) is not Border border)
                        throw new InvalidOperationException("The tab template did not render its background.");
                    VerifySmokeLabelContrast(tab, (string)tab.Header, border.Background, theme);
                }
            }
        }
        finally
        {
            MeetingDetailsTabControl.SelectedIndex = originalSelection;
            UpdateLayout();
        }
    }

    private static void VerifySmokeLabelContrast(DependencyObject root, string text, Brush background, AppTheme theme)
    {
        var label = SmokeVisualDescendants<TextBlock>(root).FirstOrDefault(block => block.Text == text)
            ?? throw new InvalidOperationException($"The rendered label '{text}' was not found.");
        if (label.Foreground is not SolidColorBrush foreground || background is not SolidColorBrush surface
            || foreground.Color.A != 255 || surface.Color.A != 255)
            throw new InvalidOperationException($"The label '{text}' requires opaque theme colors.");

        var contrast = ThemeManager.Contrast(foreground.Color, surface.Color);
        if (contrast < 4.5)
            throw new InvalidOperationException($"{theme}: the rendered label '{text}' has insufficient contrast ({contrast:F2}:1).");
    }

    private static IEnumerable<T> SmokeVisualDescendants<T>(DependencyObject root) where T : DependencyObject
    {
        for (var index = 0; index < VisualTreeHelper.GetChildrenCount(root); index++)
        {
            var child = VisualTreeHelper.GetChild(root, index);
            if (child is T match) yield return match;
            foreach (var descendant in SmokeVisualDescendants<T>(child)) yield return descendant;
        }
    }
}
