using System.Runtime.InteropServices;

namespace HallE.Core;

public enum AudioEndpointRole
{
    Multimedia,
    Communications
}

public sealed record RenderEndpointDescriptor(string Id, string FriendlyName, AudioEndpointRole Role);

public sealed record LoopbackEndpointPlan(IReadOnlyList<RenderEndpointDescriptor> Targets, bool IsDualEndpoint);

public enum CaptureStreamKind
{
    Microphone,
    Loopback
}

public enum CaptureRecoveryAction
{
    RebindStream,
    ContinueMicrophoneOnly,
    AbortSession
}

public sealed record CaptureFailureDecision(
    CaptureRecoveryAction Action,
    bool StopMicrophone,
    bool StopLoopback,
    bool IsRecoverableDeviceChange,
    string UserWarning);

/// <summary>
/// Pure selection logic for WASAPI loopback endpoints.
/// Resolves both Multimedia (A2DP stereo / default speakers) and Communications
/// (Bluetooth HFP Hands-Free AG Audio / call headset) so calls on Bluetooth
/// headsets never record silence when the OS splits media and call roles.
/// </summary>
public static class LoopbackEndpointSelector
{
    public static LoopbackEndpointPlan SelectTargets(
        RenderEndpointDescriptor? multimedia,
        RenderEndpointDescriptor? communications)
    {
        var targets = new List<RenderEndpointDescriptor>(2);

        if (IsValid(multimedia))
        {
            targets.Add(multimedia!);
        }

        if (IsValid(communications))
        {
            var alreadyIncluded = targets.Any(existing =>
                string.Equals(existing.Id.Trim(), communications!.Id.Trim(), StringComparison.OrdinalIgnoreCase));
            if (!alreadyIncluded)
            {
                targets.Add(communications!);
            }
        }

        return new LoopbackEndpointPlan(targets, targets.Count > 1);
    }

    private static bool IsValid(RenderEndpointDescriptor? endpoint) =>
        endpoint is not null && !string.IsNullOrWhiteSpace(endpoint.Id);
}

/// <summary>
/// Pure recovery policy for WASAPI/WaveIn capture interruptions, device swaps,
/// and headset disconnections (including AUDCLNT_E_DEVICE_INVALIDATED).
/// </summary>
public static class AudioRecoveryPolicy
{
    public const int AudclntEDeviceInvalidated = unchecked((int)0x88890004);
    public const int AudclntEServiceNotRunning = unchecked((int)0x88890010);
    public const int AudclntEResourcesInvalidated = unchecked((int)0x88890026);
    public const int ElementNotFoundHResult = unchecked((int)0x80070490);
    public const int DeviceNotConnectedHResult = unchecked((int)0x8007048F);

    public static bool IsDeviceInvalidated(Exception? exception)
    {
        if (exception is null)
        {
            return false;
        }

        var pending = new Stack<Exception>();
        pending.Push(exception);
        while (pending.Count > 0)
        {
            var current = pending.Pop();
            if (IsDeviceInvalidatedHResult(current.HResult))
            {
                return true;
            }

            if (current is COMException comException && IsDeviceInvalidatedHResult(comException.ErrorCode))
            {
                return true;
            }

            var message = current.Message;
            if (!string.IsNullOrEmpty(message) && (
                message.Contains("AUDCLNT_E_DEVICE_INVALIDATED", StringComparison.OrdinalIgnoreCase)
                || message.Contains("0x88890004", StringComparison.OrdinalIgnoreCase)
                || message.Contains("88890004", StringComparison.OrdinalIgnoreCase)
                || message.Contains("NoDriver", StringComparison.OrdinalIgnoreCase)
                || message.Contains("BadDeviceId", StringComparison.OrdinalIgnoreCase)
                || message.Contains("InvalidHandle", StringComparison.OrdinalIgnoreCase)
                || message.Contains("device has been invalidated", StringComparison.OrdinalIgnoreCase)))
            {
                return true;
            }

            if (current is AggregateException aggregate)
            {
                foreach (var inner in aggregate.InnerExceptions)
                {
                    pending.Push(inner);
                }
            }
            else if (current.InnerException is not null)
            {
                pending.Push(current.InnerException);
            }
        }

        return false;
    }

    public static CaptureFailureDecision DecideOnCaptureFailure(
        CaptureStreamKind stream,
        Exception exception,
        bool hasActiveOutputEndpoints,
        bool hasActiveMicrophone)
    {
        ArgumentNullException.ThrowIfNull(exception);
        var invalidated = IsDeviceInvalidated(exception);

        if (stream == CaptureStreamKind.Loopback)
        {
            // Never abort the microphone recording when computer audio loopback fails or disconnects.
            if (invalidated)
            {
                return hasActiveOutputEndpoints
                    ? new CaptureFailureDecision(
                        CaptureRecoveryAction.RebindStream,
                        StopMicrophone: false,
                        StopLoopback: false,
                        IsRecoverableDeviceChange: true,
                        UserWarning: "Audio output device changed; reconnecting computer audio capture.")
                    : new CaptureFailureDecision(
                        CaptureRecoveryAction.ContinueMicrophoneOnly,
                        StopMicrophone: false,
                        StopLoopback: false,
                        IsRecoverableDeviceChange: true,
                        UserWarning: "Audio output device disconnected; continuing recording with microphone only.");
            }

            return new CaptureFailureDecision(
                CaptureRecoveryAction.ContinueMicrophoneOnly,
                StopMicrophone: false,
                StopLoopback: false,
                IsRecoverableDeviceChange: false,
                UserWarning: $"Computer audio capture interrupted ({exception.Message}); continuing recording with microphone only.");
        }

        // Microphone stream
        if (invalidated && hasActiveMicrophone)
        {
            return new CaptureFailureDecision(
                CaptureRecoveryAction.RebindStream,
                StopMicrophone: false,
                StopLoopback: false,
                IsRecoverableDeviceChange: true,
                UserWarning: "Microphone device changed; reconnecting to the active microphone.");
        }

        return new CaptureFailureDecision(
            CaptureRecoveryAction.AbortSession,
            StopMicrophone: false,
            StopLoopback: true,
            IsRecoverableDeviceChange: false,
            UserWarning: $"Microphone capture stopped unexpectedly: {exception.Message}");
    }

    public static bool ShouldRebindLoopbackOnDeviceChange(
        IReadOnlyCollection<string> activeLoopbackEndpointIds,
        LoopbackEndpointPlan currentPlan)
    {
        ArgumentNullException.ThrowIfNull(activeLoopbackEndpointIds);
        ArgumentNullException.ThrowIfNull(currentPlan);

        var activeSet = new HashSet<string>(
            activeLoopbackEndpointIds.Where(id => !string.IsNullOrWhiteSpace(id)).Select(id => id.Trim()),
            StringComparer.OrdinalIgnoreCase);

        var desiredSet = new HashSet<string>(
            currentPlan.Targets.Where(t => !string.IsNullOrWhiteSpace(t.Id)).Select(t => t.Id.Trim()),
            StringComparer.OrdinalIgnoreCase);

        return !activeSet.SetEquals(desiredSet);
    }

    private static bool IsDeviceInvalidatedHResult(int hresult) =>
        hresult is AudclntEDeviceInvalidated
            or AudclntEServiceNotRunning
            or AudclntEResourcesInvalidated
            or ElementNotFoundHResult
            or DeviceNotConnectedHResult;
}
