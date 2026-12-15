using HallE.Core;

namespace HallE.Windows.UI;

public sealed record ProjectOption(string? Id, string DisplayName, bool IsAll = false)
{
    public override string ToString() => DisplayName;
}

public sealed record ProviderOption(TranscriptionProvider Provider, string DisplayName)
{
    public override string ToString() => DisplayName;
}

public sealed record RegionOption(string Id, string DisplayName)
{
    public override string ToString() => DisplayName;
}

/// <summary>One status map for the library list and the meeting detail panel.</summary>
public static class MeetingStatusText
{
    /// <summary>Label for a non-default state, or null when the meeting is simply ready.</summary>
    public static string? Describe(string status) => status switch
    {
        "recording" => "Recording",
        "recording-error" => "Recording needs attention",
        "transcribing" => "Transcribing",
        "transcription-error" => "Transcription needs attention",
        "transcription-cancelled" => "Transcription paused",
        "audio-deleted" => "Audio deleted",
        _ => null
    };

    /// <summary>States shown in the danger colour with a red dot.</summary>
    public static bool NeedsAttention(string status) => status is "recording-error" or "transcription-error";

    public static string ForDetail(string status) =>
        Describe(status) ?? (status == "ready" ? "Ready" : status.Replace('-', ' '));
}

public sealed record MeetingListItem(MeetingRecord Meeting, string ProjectName)
{
    public string StatusLabel => MeetingStatusText.Describe(Meeting.Status) ?? Meeting.DisplayDuration;

    public bool NeedsAttention => MeetingStatusText.NeedsAttention(Meeting.Status);
}
