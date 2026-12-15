using System.Runtime.InteropServices;
using HallE.Core;

internal static class AudioCapturePolicyChecks
{
    public static void Run(Action<bool, string> check, LibraryStore store)
    {
        var freshSettings = store.LoadSettings();
        check(freshSettings.PreferredCaptureMode == CaptureMode.MicrophoneAndSystem,
            "Fresh settings default to microphone + computer audio capture");
        store.SaveSettings(freshSettings with { PreferredCaptureMode = CaptureMode.Microphone });
        check(store.LoadSettings().PreferredCaptureMode == CaptureMode.Microphone,
            "Capture mode preference persists when switched to microphone-only");
        store.SaveSettings(freshSettings with { PreferredCaptureMode = CaptureMode.MicrophoneAndSystem });
        check(store.LoadSettings().PreferredCaptureMode == CaptureMode.MicrophoneAndSystem,
            "Capture mode preference persists when switched back to microphone + computer audio");

        var emptyPlan = LoopbackEndpointSelector.SelectTargets(null, null);
        check(emptyPlan.Targets.Count == 0 && !emptyPlan.IsDualEndpoint,
            "Loopback selector returns empty plan when no render endpoints exist");

        var speakers = new RenderEndpointDescriptor("{0.0.0.00000000}.{speakers}", "Speakers (Realtek)", AudioEndpointRole.Multimedia);
        var singleMultimedia = LoopbackEndpointSelector.SelectTargets(speakers, null);
        check(singleMultimedia.Targets.Count == 1 && !singleMultimedia.IsDualEndpoint && singleMultimedia.Targets[0].Id == speakers.Id,
            "Loopback selector uses Multimedia endpoint when Communications is absent");

        var hfp = new RenderEndpointDescriptor("{0.0.0.00000000}.{bt-hfp}", "Headset (Hands-Free AG Audio)", AudioEndpointRole.Communications);
        var singleComm = LoopbackEndpointSelector.SelectTargets(null, hfp);
        check(singleComm.Targets.Count == 1 && !singleComm.IsDualEndpoint && singleComm.Targets[0].Id == hfp.Id,
            "Loopback selector uses Communications endpoint when Multimedia is absent");

        var sameAsComm = new RenderEndpointDescriptor("  {0.0.0.00000000}.{SPEAKERS}  ", "Speakers (Realtek)", AudioEndpointRole.Communications);
        var deduped = LoopbackEndpointSelector.SelectTargets(speakers, sameAsComm);
        check(deduped.Targets.Count == 1 && !deduped.IsDualEndpoint,
            "Loopback selector deduplicates identical Multimedia and Communications endpoints");

        var a2dp = new RenderEndpointDescriptor("{0.0.0.00000000}.{bt-a2dp}", "Headphones (Stereo A2DP)", AudioEndpointRole.Multimedia);
        var dualBt = LoopbackEndpointSelector.SelectTargets(a2dp, hfp);
        check(dualBt.Targets.Count == 2 && dualBt.IsDualEndpoint
              && dualBt.Targets.Any(t => t.Role == AudioEndpointRole.Multimedia && t.Id == a2dp.Id)
              && dualBt.Targets.Any(t => t.Role == AudioEndpointRole.Communications && t.Id == hfp.Id),
            "Loopback selector captures both Multimedia (A2DP) and Communications (Bluetooth HFP) when endpoints differ");

        var invalidatedCom = new COMException("Device invalidated", AudioRecoveryPolicy.AudclntEDeviceInvalidated);
        var wrappedInvalidated = new InvalidOperationException("Capture failed", invalidatedCom);
        check(AudioRecoveryPolicy.IsDeviceInvalidated(invalidatedCom)
              && AudioRecoveryPolicy.IsDeviceInvalidated(wrappedInvalidated)
              && AudioRecoveryPolicy.IsDeviceInvalidated(new COMException("Not found", AudioRecoveryPolicy.ElementNotFoundHResult))
              && AudioRecoveryPolicy.IsDeviceInvalidated(new IOException("MmException NoDriver calling waveInAddBuffer")),
            "Recovery policy identifies AUDCLNT_E_DEVICE_INVALIDATED and disconnected audio drivers");
        check(!AudioRecoveryPolicy.IsDeviceInvalidated(new UnauthorizedAccessException("Access denied")),
            "Recovery policy does not misclassify unrelated errors as device invalidation");

        var rebindLoopback = AudioRecoveryPolicy.DecideOnCaptureFailure(
            CaptureStreamKind.Loopback,
            invalidatedCom,
            hasActiveOutputEndpoints: true,
            hasActiveMicrophone: true);
        check(rebindLoopback.Action == CaptureRecoveryAction.RebindStream
              && !rebindLoopback.StopMicrophone
              && rebindLoopback.IsRecoverableDeviceChange,
            "Loopback AUDCLNT_E_DEVICE_INVALIDATED rebinds without stopping the microphone");

        var micOnlyFallback = AudioRecoveryPolicy.DecideOnCaptureFailure(
            CaptureStreamKind.Loopback,
            invalidatedCom,
            hasActiveOutputEndpoints: false,
            hasActiveMicrophone: true);
        check(micOnlyFallback.Action == CaptureRecoveryAction.ContinueMicrophoneOnly
              && !micOnlyFallback.StopMicrophone
              && micOnlyFallback.IsRecoverableDeviceChange,
            "Loopback disconnection with no remaining outputs falls back to microphone-only without aborting");

        var genericLoopbackError = AudioRecoveryPolicy.DecideOnCaptureFailure(
            CaptureStreamKind.Loopback,
            new InvalidOperationException("Unexpected loopback stream error"),
            hasActiveOutputEndpoints: true,
            hasActiveMicrophone: true);
        check(genericLoopbackError.Action == CaptureRecoveryAction.ContinueMicrophoneOnly
              && !genericLoopbackError.StopMicrophone,
            "Unexpected loopback errors never abort the microphone recording");

        var rebindMic = AudioRecoveryPolicy.DecideOnCaptureFailure(
            CaptureStreamKind.Microphone,
            invalidatedCom,
            hasActiveOutputEndpoints: true,
            hasActiveMicrophone: true);
        check(rebindMic.Action == CaptureRecoveryAction.RebindStream
              && !rebindMic.StopLoopback
              && rebindMic.IsRecoverableDeviceChange,
            "Microphone disconnection rebinds to the active microphone when one is available");

        var abortMic = AudioRecoveryPolicy.DecideOnCaptureFailure(
            CaptureStreamKind.Microphone,
            invalidatedCom,
            hasActiveOutputEndpoints: true,
            hasActiveMicrophone: false);
        check(abortMic.Action == CaptureRecoveryAction.AbortSession && abortMic.StopLoopback,
            "Microphone loss aborts cleanly only when no microphone remains available");

        check(!AudioRecoveryPolicy.ShouldRebindLoopbackOnDeviceChange([a2dp.Id.ToUpperInvariant(), hfp.Id], dualBt),
            "Device change notification is ignored when active loopback endpoints already match the plan");
        check(AudioRecoveryPolicy.ShouldRebindLoopbackOnDeviceChange([a2dp.Id], dualBt),
            "Device change notification triggers loopback rebind when Bluetooth HFP Communications endpoint appears");
        check(AudioRecoveryPolicy.ShouldRebindLoopbackOnDeviceChange([a2dp.Id, hfp.Id], singleMultimedia),
            "Device change notification triggers loopback rebind when headphones disconnect and fallback to speakers");
    }
}
