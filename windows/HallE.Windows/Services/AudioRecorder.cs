using System.Diagnostics;
using System.Text.Json;
using HallE.Core;
using NAudio.CoreAudioApi;
using NAudio.CoreAudioApi.Interfaces;
using NAudio.Wave;
using NAudio.Wave.SampleProviders;

namespace HallE.Windows.Services;

public sealed class AudioRecorder : IDisposable
{
    private const int OutputSampleRate = 48_000;
    private const int MicrophoneBits = 16;
    private const int MicrophoneChannels = 1;
    private const int GapToleranceMilliseconds = 100;
    private static readonly TimeSpan StopTimeout = TimeSpan.FromSeconds(15);
    private static readonly TimeSpan RebindChannelStopTimeout = TimeSpan.FromSeconds(3);
    private static readonly TimeSpan DeviceNotificationDebounce = TimeSpan.FromMilliseconds(120);

    private readonly object _gate = new();
    private readonly SemaphoreSlim _rebindGate = new(1, 1);

    private MicrophoneChannel? _microphoneChannel;
    private readonly List<LoopbackChannel> _loopbackChannels = [];
    private readonly List<IDisposable> _retiredResources = [];
    private readonly List<Task> _retiredStopTasks = [];
    private readonly List<TrackSegmentEntry> _extraSegments = [];

    private MMDeviceEnumerator? _deviceEnumerator;
    private DeviceNotificationClient? _notificationClient;
    private CancellationTokenSource? _sessionCts;
    private Stopwatch? _clock;
    private RecordingManifest? _manifest;
    private string? _manifestPath;
    private string? _targetPath;
    private string? _preferredMicrophoneId;
    private CaptureMode _captureMode;
    private int _segmentCounter;
    private int _loopbackRebindQueued;
    private int _microphoneRebindQueued;

    private bool _sessionActive;
    private bool _stopRequested;
    private bool _disposed;
    private string? _captureWarning;
    private string? _fatalCaptureError;

    public bool IsRecording
    {
        get
        {
            lock (_gate)
            {
                return _sessionActive && !_stopRequested && _fatalCaptureError is null;
            }
        }
    }

    // A capture warning or a pending stop does not release device/file ownership.
    public bool HasActiveSession
    {
        get { lock (_gate) { return _sessionActive; } }
    }

    public event Action<float>? LevelChanged;
    public event Action<string>? Warning;

    public IReadOnlyList<AudioDevice> GetMicrophones()
    {
        ThrowIfDisposed();
        var devices = new List<AudioDevice>();
        for (var index = 0; index < WaveIn.DeviceCount; index++)
        {
            var capabilities = WaveIn.GetCapabilities(index);
            devices.Add(new AudioDevice($"wavein:{index}", capabilities.ProductName));
        }

        return devices;
    }

    public async Task StartAsync(string wavPath, CaptureMode mode, string? microphoneId = null)
    {
        ThrowIfDisposed();
        if (string.IsNullOrWhiteSpace(wavPath))
        {
            throw new ArgumentException("A WAV output path is required.", nameof(wavPath));
        }

        var fullPath = Path.GetFullPath(wavPath);
        var directory = Path.GetDirectoryName(fullPath)
            ?? throw new InvalidOperationException("The recording path has no parent directory.");
        Directory.CreateDirectory(directory);

        lock (_gate)
        {
            if (_sessionActive)
            {
                throw new InvalidOperationException("A recording is already active in this recorder.");
            }

            _sessionActive = true;
            _stopRequested = false;
            _captureWarning = null;
            _fatalCaptureError = null;
            _segmentCounter = 0;
            _loopbackRebindQueued = 0;
            _microphoneRebindQueued = 0;
            _extraSegments.Clear();
            _loopbackChannels.Clear();
            _retiredResources.Clear();
            _retiredStopTasks.Clear();
        }

        var microphonePath = PartialPath(fullPath, "mic");
        var manifestPath = ManifestPath(fullPath);

        try
        {
            var microphoneIndex = ResolveMicrophoneIndex(microphoneId);
            var clock = new Stopwatch();
            var sessionCts = new CancellationTokenSource();

            var microphoneChannel = CreateMicrophoneChannel(microphoneIndex, microphonePath, clock, startOffsetSeconds: 0);

            MMDeviceEnumerator? enumerator = null;
            DeviceNotificationClient? notificationClient = null;
            string? primarySystemFileName = null;
            var initialLoopbackChannels = new List<LoopbackChannel>();
            var initialExtraSegments = new List<TrackSegmentEntry>();
            string? startupNotice = null;

            try
            {
                enumerator = new MMDeviceEnumerator();
                notificationClient = new DeviceNotificationClient(
                    OnDefaultDeviceChangedNotification,
                    OnDeviceStateChangedNotification,
                    OnDeviceRemovedNotification,
                    OnDeviceAddedNotification);
                enumerator.RegisterEndpointNotificationCallback(notificationClient);
            }
            catch (Exception ex)
            {
                Trace.TraceWarning($"Audio device change notifications unavailable: {ex.Message}");
                enumerator?.Dispose();
                enumerator = null;
                notificationClient = null;
            }

            if (mode == CaptureMode.MicrophoneAndSystem)
            {
                var plan = enumerator is not null
                    ? ResolveLoopbackPlan(enumerator)
                    : new LoopbackEndpointPlan([], IsDualEndpoint: false);

                if (plan.Targets.Count == 0)
                {
                    startupNotice = "No active audio output device was found; recording with microphone only until an output device is connected.";
                }
                else
                {
                    for (var i = 0; i < plan.Targets.Count; i++)
                    {
                        var target = plan.Targets[i];
                        var segmentPath = i == 0
                            ? PartialPath(fullPath, "system")
                            : PartialPath(fullPath, $"system-comm-{i}");

                        try
                        {
                            var channel = CreateLoopbackChannel(enumerator!, target, segmentPath, clock, startOffsetSeconds: 0);
                            initialLoopbackChannels.Add(channel);
                            if (i == 0)
                            {
                                primarySystemFileName = Path.GetFileName(segmentPath);
                            }
                            else
                            {
                                initialExtraSegments.Add(new TrackSegmentEntry(Path.GetFileName(segmentPath), 0));
                            }
                        }
                        catch (Exception ex)
                        {
                            Trace.TraceWarning($"Loopback capture could not open endpoint '{target.FriendlyName}' ({target.Role}): {ex.Message}");
                            TryDelete(segmentPath);
                        }
                    }

                    if (initialLoopbackChannels.Count == 0)
                    {
                        startupNotice = "Computer audio capture could not open the active output device; continuing with microphone only.";
                    }
                    else if (initialLoopbackChannels.Count > 1)
                    {
                        startupNotice = "Computer audio capture is active on both media and headset communications outputs.";
                    }
                }
            }

            var manifest = new RecordingManifest(
                Path.GetFileName(fullPath),
                Path.GetFileName(microphonePath),
                primarySystemFileName,
                mode,
                DateTimeOffset.UtcNow,
                initialExtraSegments.Count > 0 ? initialExtraSegments.ToArray() : null);
            WriteManifest(manifestPath, manifest);

            lock (_gate)
            {
                _microphoneChannel = microphoneChannel;
                _loopbackChannels.AddRange(initialLoopbackChannels);
                _extraSegments.AddRange(initialExtraSegments);
                _deviceEnumerator = enumerator;
                _notificationClient = notificationClient;
                _sessionCts = sessionCts;
                _clock = clock;
                _manifest = manifest;
                _manifestPath = manifestPath;
                _targetPath = fullPath;
                _preferredMicrophoneId = microphoneId;
                _captureMode = mode;
            }

            clock.Start();
            microphoneChannel.Start();

            if (initialLoopbackChannels.Count > 0)
            {
                var startedCount = 0;
                foreach (var channel in initialLoopbackChannels.ToArray())
                {
                    try
                    {
                        channel.Start();
                        startedCount++;
                    }
                    catch (Exception ex)
                    {
                        Trace.TraceWarning($"Loopback endpoint '{channel.FriendlyName}' failed to start: {ex.Message}");
                        channel.Stopped.TrySetResult(null);
                        lock (_gate)
                        {
                            _loopbackChannels.Remove(channel);
                        }
                        channel.Dispose();
                    }
                }

                if (startedCount == 0)
                {
                    startupNotice = "Computer audio capture could not start; continuing recording with microphone only.";
                }
            }

            if (!string.IsNullOrWhiteSpace(startupNotice))
            {
                Warning?.Invoke(startupNotice);
            }
        }
        catch (Exception exception)
        {
            var message = $"Recording could not start: {exception.Message}";
            Warning?.Invoke(message);
            try
            {
                await AbortStartAsync().ConfigureAwait(false);
            }
            catch
            {
                // Preserve the original start failure. A timed-out rollback
                // retains ownership so the user can retry Stop safely.
            }
            throw new InvalidOperationException(message, exception);
        }
    }

    public async Task<CaptureResult> StopAsync()
    {
        ThrowIfDisposed();

        CancellationTokenSource? sessionCts;
        lock (_gate)
        {
            if (!_sessionActive || _manifest is null || _manifestPath is null || _clock is null)
            {
                throw new InvalidOperationException("No recording is active.");
            }

            if (_stopRequested)
            {
                throw new InvalidOperationException("This recording is already stopping.");
            }

            _stopRequested = true;
            sessionCts = _sessionCts;
        }

        try { sessionCts?.Cancel(); } catch { }

        // Wait for any in-flight device rebind to finish before snapshotting active channels.
        var enteredRebind = await _rebindGate.WaitAsync(StopTimeout).ConfigureAwait(false);
        if (!enteredRebind)
        {
            lock (_gate) { _stopRequested = false; }
            throw new InvalidOperationException("Windows is still finishing an audio device switch. The source files are preserved; retry Stop.");
        }

        MicrophoneChannel? microphoneChannel;
        LoopbackChannel[] loopbackChannels;
        Task[] retiredStopTasks;
        Stopwatch clock;
        RecordingManifest manifest;
        string manifestPath;
        string? captureWarning;

        try
        {
            lock (_gate)
            {
                microphoneChannel = _microphoneChannel;
                loopbackChannels = _loopbackChannels.ToArray();
                retiredStopTasks = _retiredStopTasks.ToArray();
                clock = _clock!;
                manifest = _manifest!;
                manifestPath = _manifestPath!;
                captureWarning = _fatalCaptureError ?? _captureWarning;
            }
        }
        finally
        {
            _rebindGate.Release();
        }

        if (microphoneChannel is not null)
        {
            RequestStop(microphoneChannel.Capture, microphoneChannel.Stopped);
        }
        foreach (var channel in loopbackChannels)
        {
            RequestStop(channel.Capture, channel.Stopped);
        }

        var stopTasks = new List<Task>();
        if (microphoneChannel is not null)
        {
            stopTasks.Add(microphoneChannel.Stopped.Task);
        }
        foreach (var channel in loopbackChannels)
        {
            stopTasks.Add(channel.Stopped.Task);
        }
        stopTasks.AddRange(retiredStopTasks);

        try
        {
            if (stopTasks.Count > 0)
            {
                await Task.WhenAll(stopTasks).WaitAsync(StopTimeout).ConfigureAwait(false);
            }
        }
        catch (TimeoutException exception)
        {
            // Do not dispose or mix files while a driver may still be writing.
            // Keep ownership so the UI can offer Stop again and safe close waits.
            lock (_gate) { _stopRequested = false; }
            throw new InvalidOperationException("Windows has not finished stopping audio capture. The source files are preserved; retry Stop.", exception);
        }
        catch (Exception exception)
        {
            var message = $"Windows reported an error while stopping audio capture: {exception.GetBaseException().Message}";
            captureWarning ??= message;
            Warning?.Invoke(message);
        }

        clock.Stop();
        var duration = Math.Max(0, clock.Elapsed.TotalSeconds);

        DisposeCaptureObjects();

        var directory = Path.GetDirectoryName(manifestPath)!;
        var targetPath = SafeCombine(directory, manifest.TargetFileName);
        var segmentInputs = BuildTrackInputs(directory, manifest);

        try
        {
            await Task.Run(() => FinalizeTracks(targetPath, segmentInputs)).ConfigureAwait(false);
            TryDelete(manifestPath);
            foreach (var segment in segmentInputs)
            {
                TryDelete(segment.Path);
            }
        }
        catch (Exception exception)
        {
            ResetSessionState();
            var message = $"Recording stopped, but the final WAV could not be created. The recorded source WAV files were preserved for recovery. {exception.Message}";
            Warning?.Invoke(message);
            throw new InvalidOperationException(message, exception);
        }

        lock (_gate)
        {
            captureWarning ??= _fatalCaptureError ?? _captureWarning;
        }
        ResetSessionState();
        return new CaptureResult(duration, captureWarning);
    }

    public static void RecoverInterruptedAudio(string directory)
    {
        if (string.IsNullOrWhiteSpace(directory) || !Directory.Exists(directory))
        {
            return;
        }

        foreach (var manifestPath in Directory.EnumerateFiles(directory, ".*.halle-recording.json", SearchOption.TopDirectoryOnly))
        {
            RecordingManifest? manifest;
            try
            {
                manifest = JsonSerializer.Deserialize<RecordingManifest>(File.ReadAllText(manifestPath));
            }
            catch
            {
                continue;
            }

            if (manifest is null)
            {
                continue;
            }

            try
            {
                var targetPath = SafeCombine(directory, manifest.TargetFileName);
                var candidates = BuildTrackInputs(directory, manifest);
                var repaired = new List<TrackInput>();

                foreach (var candidate in candidates)
                {
                    if (RepairWaveHeader(candidate.Path))
                    {
                        repaired.Add(candidate);
                    }
                }

                if (repaired.Count == 0)
                {
                    continue;
                }

                FinalizeTracks(targetPath, repaired);
                TryDelete(manifestPath);
                foreach (var segment in candidates)
                {
                    TryDelete(segment.Path);
                }
            }
            catch
            {
                // Recovery is intentionally best-effort. Source WAVs and the
                // manifest remain in place so a later attempt can recover them.
            }
        }
    }

    public void Dispose()
    {
        if (_disposed)
        {
            return;
        }

        if (_sessionActive)
        {
            try
            {
                StopAsync().GetAwaiter().GetResult();
            }
            catch
            {
                DisposeCaptureObjects();
                ResetSessionState();
            }
        }

        _rebindGate.Dispose();
        _disposed = true;
    }

    private MicrophoneChannel CreateMicrophoneChannel(int deviceIndex, string path, Stopwatch clock, double startOffsetSeconds)
    {
        var capture = new WaveInEvent
        {
            DeviceNumber = deviceIndex,
            WaveFormat = new WaveFormat(OutputSampleRate, MicrophoneBits, MicrophoneChannels),
            BufferMilliseconds = 50,
            NumberOfBuffers = 4,
        };
        TimedWaveSink? sink = null;
        try
        {
            sink = new TimedWaveSink(path, capture.WaveFormat, clock, startOffsetSeconds);
            return new MicrophoneChannel(deviceIndex, capture, sink, OnMicrophoneData, OnMicrophoneStopped);
        }
        catch
        {
            sink?.Dispose();
            capture.Dispose();
            throw;
        }
    }

    private LoopbackChannel CreateLoopbackChannel(
        MMDeviceEnumerator enumerator,
        RenderEndpointDescriptor target,
        string path,
        Stopwatch clock,
        double startOffsetSeconds)
    {
        MMDevice? device = null;
        WasapiLoopbackCapture? capture = null;
        TimedWaveSink? sink = null;
        try
        {
            device = enumerator.GetDevice(target.Id);
            capture = new WasapiLoopbackCapture(device);
            sink = new TimedWaveSink(path, capture.WaveFormat, clock, startOffsetSeconds);
            return new LoopbackChannel(target.Id, target.FriendlyName, target.Role, device, capture, sink, OnLoopbackData, OnLoopbackStopped);
        }
        catch
        {
            sink?.Dispose();
            capture?.Dispose();
            device?.Dispose();
            throw;
        }
    }

    private static LoopbackEndpointPlan ResolveLoopbackPlan(MMDeviceEnumerator enumerator)
    {
        var multimedia = TryGetDefaultRenderEndpoint(enumerator, Role.Multimedia);
        var communications = TryGetDefaultRenderEndpoint(enumerator, Role.Communications);
        return LoopbackEndpointSelector.SelectTargets(multimedia, communications);
    }

    private static RenderEndpointDescriptor? TryGetDefaultRenderEndpoint(MMDeviceEnumerator enumerator, Role role)
    {
        try
        {
            using var device = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, role);
            if (device is null || device.State != DeviceState.Active || string.IsNullOrWhiteSpace(device.ID))
            {
                return null;
            }

            return new RenderEndpointDescriptor(
                device.ID,
                device.FriendlyName ?? role.ToString(),
                role == Role.Communications ? AudioEndpointRole.Communications : AudioEndpointRole.Multimedia);
        }
        catch
        {
            return null;
        }
    }

    private void OnMicrophoneData(MicrophoneChannel channel, WaveInEventArgs args)
    {
        try
        {
            channel.Sink.Write(args.Buffer, args.BytesRecorded);
            LevelChanged?.Invoke(CalculateLevel(args.Buffer, args.BytesRecorded));
        }
        catch (Exception exception)
        {
            HandleMicrophoneFailure(channel, exception, alreadyStopped: false);
        }
    }

    private void OnMicrophoneStopped(MicrophoneChannel channel, StoppedEventArgs args)
    {
        channel.Stopped.TrySetResult(null);

        if (channel.DetachRequested)
        {
            return;
        }

        bool stopRequested;
        lock (_gate)
        {
            stopRequested = _stopRequested || !_sessionActive;
        }

        if (stopRequested)
        {
            return;
        }

        var exception = args.Exception ?? new IOException("Microphone capture stopped unexpectedly.");
        HandleMicrophoneFailure(channel, exception, alreadyStopped: true);
    }

    private void OnLoopbackData(LoopbackChannel channel, WaveInEventArgs args)
    {
        try
        {
            channel.Sink.Write(args.Buffer, args.BytesRecorded);
        }
        catch (Exception exception)
        {
            HandleLoopbackFailure(channel, exception, alreadyStopped: false);
        }
    }

    private void OnLoopbackStopped(LoopbackChannel channel, StoppedEventArgs args)
    {
        channel.Stopped.TrySetResult(null);

        if (channel.DetachRequested)
        {
            return;
        }

        bool stopRequested;
        lock (_gate)
        {
            stopRequested = _stopRequested || !_sessionActive;
        }

        if (stopRequested)
        {
            return;
        }

        var exception = args.Exception ?? new IOException($"Audio output device '{channel.FriendlyName}' disconnected.");
        HandleLoopbackFailure(channel, exception, alreadyStopped: true);
    }

    private void HandleMicrophoneFailure(MicrophoneChannel channel, Exception exception, bool alreadyStopped)
    {
        var hasAvailableMicrophone = WaveIn.DeviceCount > 0;
        var decision = AudioRecoveryPolicy.DecideOnCaptureFailure(
            CaptureStreamKind.Microphone,
            exception,
            hasActiveOutputEndpoints: false,
            hasActiveMicrophone: hasAvailableMicrophone);

        if (decision.Action == CaptureRecoveryAction.RebindStream)
        {
            Warning?.Invoke(decision.UserWarning);
            if (!alreadyStopped)
            {
                channel.DetachRequested = true;
                RequestStop(channel.Capture, channel.Stopped);
            }
            ScheduleMicrophoneRebind(decision.UserWarning);
            return;
        }

        RecordFatalFailure(decision.UserWarning, stopMicrophone: !alreadyStopped, stopLoopback: decision.StopLoopback);
    }

    private void HandleLoopbackFailure(LoopbackChannel channel, Exception exception, bool alreadyStopped)
    {
        bool hasActiveOutputs;
        lock (_gate)
        {
            if (_stopRequested || !_sessionActive)
            {
                return;
            }
        }

        MMDeviceEnumerator? enumerator;
        lock (_gate) { enumerator = _deviceEnumerator; }
        hasActiveOutputs = enumerator is not null && ResolveLoopbackPlan(enumerator).Targets.Count > 0;

        var decision = AudioRecoveryPolicy.DecideOnCaptureFailure(
            CaptureStreamKind.Loopback,
            exception,
            hasActiveOutputEndpoints: hasActiveOutputs,
            hasActiveMicrophone: true);

        // Critical invariant: loopback failure or headphone disconnect NEVER aborts microphone capture.
        if (!alreadyStopped)
        {
            channel.DetachRequested = true;
            RequestStop(channel.Capture, channel.Stopped);
        }

        Warning?.Invoke(decision.UserWarning);

        if (decision.Action == CaptureRecoveryAction.RebindStream)
        {
            ScheduleLoopbackRebind(decision.UserWarning, immediate: true, forceRebind: true);
        }
        else
        {
            lock (_gate)
            {
                _captureWarning ??= decision.UserWarning;
            }
            ScheduleLoopbackRebind(decision.UserWarning, immediate: true, forceRebind: false);
        }
    }

    private void RecordFatalFailure(string message, bool stopMicrophone, bool stopLoopback)
    {
        var first = false;
        MicrophoneChannel? microphoneChannel;
        LoopbackChannel[] loopbackChannels;
        lock (_gate)
        {
            microphoneChannel = _microphoneChannel;
            loopbackChannels = _loopbackChannels.ToArray();
            if (_fatalCaptureError is null)
            {
                _fatalCaptureError = message;
                _captureWarning ??= message;
                first = true;
            }
        }

        if (first)
        {
            Warning?.Invoke(message);
        }

        if (stopMicrophone || stopLoopback)
        {
            ThreadPool.QueueUserWorkItem(_ =>
            {
                if (stopMicrophone && microphoneChannel is not null)
                {
                    RequestStop(microphoneChannel.Capture, microphoneChannel.Stopped);
                }
                if (stopLoopback)
                {
                    foreach (var channel in loopbackChannels)
                    {
                        RequestStop(channel.Capture, channel.Stopped);
                    }
                }
            });
        }
    }

    private void OnDefaultDeviceChangedNotification(DataFlow flow, Role role, string defaultDeviceId)
    {
        if (flow == DataFlow.Render && (role == Role.Multimedia || role == Role.Communications))
        {
            ScheduleLoopbackRebind("Default audio output changed.", immediate: false, forceRebind: false);
        }
    }

    private void OnDeviceStateChangedNotification(string deviceId, DeviceState newState)
    {
        if (newState != DeviceState.Active)
        {
            bool affectsLoopback;
            lock (_gate)
            {
                affectsLoopback = _loopbackChannels.Any(c => string.Equals(c.EndpointId, deviceId, StringComparison.OrdinalIgnoreCase));
            }
            if (affectsLoopback)
            {
                ScheduleLoopbackRebind("Audio output device state changed.", immediate: false, forceRebind: false);
            }
        }
        else
        {
            ScheduleLoopbackRebind("Audio output device became active.", immediate: false, forceRebind: false);
        }
    }

    private void OnDeviceRemovedNotification(string deviceId)
    {
        bool affectsLoopback;
        lock (_gate)
        {
            affectsLoopback = _loopbackChannels.Any(c => string.Equals(c.EndpointId, deviceId, StringComparison.OrdinalIgnoreCase));
        }
        if (affectsLoopback)
        {
            ScheduleLoopbackRebind("Audio output device was removed.", immediate: false, forceRebind: false);
        }
    }

    private void OnDeviceAddedNotification(string deviceId)
    {
        ScheduleLoopbackRebind("Audio output device was connected.", immediate: false, forceRebind: false);
    }

    private void ScheduleLoopbackRebind(string reason, bool immediate, bool forceRebind)
    {
        CancellationToken token;
        lock (_gate)
        {
            if (!_sessionActive || _stopRequested || _captureMode != CaptureMode.MicrophoneAndSystem || _sessionCts is null)
            {
                return;
            }
            token = _sessionCts.Token;
        }

        if (Interlocked.Exchange(ref _loopbackRebindQueued, 1) == 1 && !forceRebind)
        {
            return;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                if (!immediate)
                {
                    await Task.Delay(DeviceNotificationDebounce, token).ConfigureAwait(false);
                }

                Interlocked.Exchange(ref _loopbackRebindQueued, 0);
                await RebindLoopbackCoreAsync(reason, forceRebind, token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                Interlocked.Exchange(ref _loopbackRebindQueued, 0);
            }
            catch (Exception ex)
            {
                Interlocked.Exchange(ref _loopbackRebindQueued, 0);
                Trace.TraceWarning($"Loopback rebind failed ({reason}): {ex.Message}");
            }
        }, CancellationToken.None);
    }

    private async Task RebindLoopbackCoreAsync(string reason, bool forceRebind, CancellationToken cancellationToken)
    {
        await _rebindGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            MMDeviceEnumerator? enumerator;
            Stopwatch? clock;
            string? targetPath;
            LoopbackChannel[] currentChannels;

            lock (_gate)
            {
                if (!_sessionActive || _stopRequested || _captureMode != CaptureMode.MicrophoneAndSystem
                    || _deviceEnumerator is null || _clock is null || _targetPath is null)
                {
                    return;
                }

                enumerator = _deviceEnumerator;
                clock = _clock;
                targetPath = _targetPath;
                currentChannels = _loopbackChannels.ToArray();
            }

            var plan = ResolveLoopbackPlan(enumerator);
            var runningIds = currentChannels
                .Where(c => !c.Stopped.Task.IsCompleted)
                .Select(c => c.EndpointId)
                .ToArray();

            var hasStoppedChannel = currentChannels.Any(c => c.Stopped.Task.IsCompleted);
            if (!forceRebind
                && !hasStoppedChannel
                && !AudioRecoveryPolicy.ShouldRebindLoopbackOnDeviceChange(runningIds, plan))
            {
                return;
            }

            var desiredIds = new HashSet<string>(plan.Targets.Select(t => t.Id), StringComparer.OrdinalIgnoreCase);
            var toRemove = currentChannels
                .Where(c => forceRebind || c.Stopped.Task.IsCompleted || !desiredIds.Contains(c.EndpointId))
                .ToArray();

            foreach (var oldChannel in toRemove)
            {
                oldChannel.DetachRequested = true;
                RequestStop(oldChannel.Capture, oldChannel.Stopped);
                try
                {
                    await oldChannel.Stopped.Task.WaitAsync(RebindChannelStopTimeout, cancellationToken).ConfigureAwait(false);
                    lock (_gate)
                    {
                        _loopbackChannels.Remove(oldChannel);
                    }
                    oldChannel.Dispose();
                }
                catch (TimeoutException)
                {
                    lock (_gate)
                    {
                        _loopbackChannels.Remove(oldChannel);
                        _retiredResources.Add(oldChannel);
                        _retiredStopTasks.Add(oldChannel.Stopped.Task);
                    }
                }
            }

            HashSet<string> stillActiveIds;
            lock (_gate)
            {
                if (!_sessionActive || _stopRequested)
                {
                    return;
                }

                stillActiveIds = new HashSet<string>(
                    _loopbackChannels.Select(c => c.EndpointId),
                    StringComparer.OrdinalIgnoreCase);
            }

            var startedAnyNew = false;
            foreach (var target in plan.Targets)
            {
                if (stillActiveIds.Contains(target.Id))
                {
                    continue;
                }

                var segmentId = Interlocked.Increment(ref _segmentCounter);
                var segmentPath = PartialPath(targetPath, $"system-seg{segmentId}");
                var offsetSeconds = Math.Max(0, clock.Elapsed.TotalSeconds);
                LoopbackChannel? newChannel = null;

                try
                {
                    newChannel = CreateLoopbackChannel(enumerator, target, segmentPath, clock, offsetSeconds);
                    AppendExtraSegmentAndPersistManifest(Path.GetFileName(segmentPath), offsetSeconds);
                    lock (_gate)
                    {
                        if (!_sessionActive || _stopRequested)
                        {
                            newChannel.Dispose();
                            return;
                        }
                        _loopbackChannels.Add(newChannel);
                    }
                    newChannel.Start();
                    startedAnyNew = true;
                }
                catch (Exception ex)
                {
                    Trace.TraceWarning($"Could not rebind loopback endpoint '{target.FriendlyName}' ({reason}): {ex.Message}");
                    if (newChannel is not null)
                    {
                        newChannel.Stopped.TrySetResult(null);
                        lock (_gate)
                        {
                            _loopbackChannels.Remove(newChannel);
                        }
                        newChannel.Dispose();
                    }
                    TryDelete(segmentPath);
                }
            }

            int activeLoopbackCount;
            lock (_gate)
            {
                activeLoopbackCount = _loopbackChannels.Count;
                if (activeLoopbackCount > 0)
                {
                    _captureWarning = null;
                }
            }

            if (activeLoopbackCount == 0)
            {
                var micOnlyNotice = "No active audio output device is available; continuing recording with microphone only.";
                lock (_gate)
                {
                    _captureWarning ??= micOnlyNotice;
                }
                Warning?.Invoke(micOnlyNotice);
            }
            else if (startedAnyNew)
            {
                Warning?.Invoke("Audio output device updated; computer audio capture reconnected.");
            }
        }
        finally
        {
            _rebindGate.Release();
        }
    }

    private void ScheduleMicrophoneRebind(string reason)
    {
        CancellationToken token;
        lock (_gate)
        {
            if (!_sessionActive || _stopRequested || _sessionCts is null)
            {
                return;
            }
            token = _sessionCts.Token;
        }

        if (Interlocked.Exchange(ref _microphoneRebindQueued, 1) == 1)
        {
            return;
        }

        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(DeviceNotificationDebounce, token).ConfigureAwait(false);
                Interlocked.Exchange(ref _microphoneRebindQueued, 0);
                await RebindMicrophoneCoreAsync(reason, token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                Interlocked.Exchange(ref _microphoneRebindQueued, 0);
            }
            catch (Exception ex)
            {
                Interlocked.Exchange(ref _microphoneRebindQueued, 0);
                RecordFatalFailure($"Microphone capture could not recover after device change: {ex.Message}", stopMicrophone: false, stopLoopback: true);
            }
        }, CancellationToken.None);
    }

    private async Task RebindMicrophoneCoreAsync(string reason, CancellationToken cancellationToken)
    {
        await _rebindGate.WaitAsync(cancellationToken).ConfigureAwait(false);
        try
        {
            MicrophoneChannel? oldChannel;
            Stopwatch? clock;
            string? targetPath;
            string? preferredMicrophoneId;

            lock (_gate)
            {
                if (!_sessionActive || _stopRequested || _clock is null || _targetPath is null)
                {
                    return;
                }

                oldChannel = _microphoneChannel;
                clock = _clock;
                targetPath = _targetPath;
                preferredMicrophoneId = _preferredMicrophoneId;
            }

            if (oldChannel is not null)
            {
                oldChannel.DetachRequested = true;
                RequestStop(oldChannel.Capture, oldChannel.Stopped);
                try
                {
                    await oldChannel.Stopped.Task.WaitAsync(RebindChannelStopTimeout, cancellationToken).ConfigureAwait(false);
                    oldChannel.Dispose();
                }
                catch (TimeoutException)
                {
                    lock (_gate)
                    {
                        _retiredResources.Add(oldChannel);
                        _retiredStopTasks.Add(oldChannel.Stopped.Task);
                    }
                }
            }

            if (WaveIn.DeviceCount <= 0)
            {
                RecordFatalFailure("Microphone disconnected and no other microphone is available.", stopMicrophone: false, stopLoopback: true);
                return;
            }

            var nextDeviceIndex = TryResolveFallbackMicrophoneIndex(preferredMicrophoneId);
            var segmentId = Interlocked.Increment(ref _segmentCounter);
            var segmentPath = PartialPath(targetPath, $"mic-seg{segmentId}");
            var offsetSeconds = Math.Max(0, clock.Elapsed.TotalSeconds);

            var newChannel = CreateMicrophoneChannel(nextDeviceIndex, segmentPath, clock, offsetSeconds);
            AppendExtraSegmentAndPersistManifest(Path.GetFileName(segmentPath), offsetSeconds);

            lock (_gate)
            {
                if (!_sessionActive || _stopRequested)
                {
                    newChannel.Dispose();
                    return;
                }
                _microphoneChannel = newChannel;
            }

            newChannel.Start();
            Warning?.Invoke("Microphone reconnected; recording continues.");
        }
        finally
        {
            _rebindGate.Release();
        }
    }

    private void AppendExtraSegmentAndPersistManifest(string segmentFileName, double startOffsetSeconds)
    {
        RecordingManifest? updatedManifest;
        string? manifestPath;

        lock (_gate)
        {
            if (_manifest is null || _manifestPath is null)
            {
                return;
            }

            _extraSegments.Add(new TrackSegmentEntry(segmentFileName, startOffsetSeconds));
            updatedManifest = _manifest with { ExtraSegments = _extraSegments.ToArray() };
            _manifest = updatedManifest;
            manifestPath = _manifestPath;
        }

        WriteManifest(manifestPath, updatedManifest);
    }

    private async Task AbortStartAsync()
    {
        CancellationTokenSource? sessionCts;
        MicrophoneChannel? microphoneChannel;
        LoopbackChannel[] loopbackChannels;
        lock (_gate)
        {
            sessionCts = _sessionCts;
            microphoneChannel = _microphoneChannel;
            loopbackChannels = _loopbackChannels.ToArray();
            _stopRequested = true;
            if (microphoneChannel is not null && !microphoneChannel.Started)
            {
                microphoneChannel.Stopped.TrySetResult(null);
            }
            foreach (var channel in loopbackChannels)
            {
                if (!channel.Started)
                {
                    channel.Stopped.TrySetResult(null);
                }
            }
        }

        try { sessionCts?.Cancel(); } catch { }

        if (microphoneChannel is not null)
        {
            RequestStop(microphoneChannel.Capture, microphoneChannel.Stopped);
        }
        foreach (var channel in loopbackChannels)
        {
            RequestStop(channel.Capture, channel.Stopped);
        }

        var waits = new List<Task>();
        if (microphoneChannel is not null)
        {
            waits.Add(microphoneChannel.Stopped.Task);
        }
        foreach (var channel in loopbackChannels)
        {
            waits.Add(channel.Stopped.Task);
        }

        if (waits.Count > 0)
        {
            try
            {
                await Task.WhenAll(waits).WaitAsync(StopTimeout).ConfigureAwait(false);
            }
            catch (TimeoutException)
            {
                // A failed start can still own a running microphone. Only a
                // native stopped callback authorizes disposal and file cleanup.
                lock (_gate) { _stopRequested = false; }
                throw;
            }
        }

        _clock?.Stop();
        DisposeCaptureObjects();
        ResetSessionState();
    }

    internal static void RequestStop(IWaveIn? capture, TaskCompletionSource<object?>? stopped)
    {
        if (capture is null || stopped is null || stopped.Task.IsCompleted)
        {
            return;
        }

        try
        {
            capture.StopRecording();
        }
        catch (Exception exception)
        {
            // A rejected stop request does not mean capture ended. Keep the
            // completion pending for its real callback, allowing a later retry.
            Trace.TraceError($"Audio capture stop request failed: {exception}");
        }
    }

    private void DisposeCaptureObjects()
    {
        MicrophoneChannel? microphoneChannel;
        LoopbackChannel[] loopbackChannels;
        IDisposable[] retiredResources;
        MMDeviceEnumerator? enumerator;
        DeviceNotificationClient? notificationClient;
        CancellationTokenSource? sessionCts;

        lock (_gate)
        {
            microphoneChannel = _microphoneChannel;
            loopbackChannels = _loopbackChannels.ToArray();
            retiredResources = _retiredResources.ToArray();
            enumerator = _deviceEnumerator;
            notificationClient = _notificationClient;
            sessionCts = _sessionCts;

            _microphoneChannel = null;
            _loopbackChannels.Clear();
            _retiredResources.Clear();
            _retiredStopTasks.Clear();
            _deviceEnumerator = null;
            _notificationClient = null;
            _sessionCts = null;
        }

        if (enumerator is not null && notificationClient is not null)
        {
            try { enumerator.UnregisterEndpointNotificationCallback(notificationClient); }
            catch { }
        }
        enumerator?.Dispose();
        sessionCts?.Dispose();

        microphoneChannel?.Dispose();
        foreach (var channel in loopbackChannels)
        {
            channel.Dispose();
        }
        foreach (var retired in retiredResources)
        {
            retired.Dispose();
        }
    }

    private void ResetSessionState()
    {
        lock (_gate)
        {
            _sessionActive = false;
            _stopRequested = false;
            _clock = null;
            _manifest = null;
            _manifestPath = null;
            _targetPath = null;
            _preferredMicrophoneId = null;
            _captureWarning = null;
            _fatalCaptureError = null;
            _extraSegments.Clear();
            _segmentCounter = 0;
            _loopbackRebindQueued = 0;
            _microphoneRebindQueued = 0;
        }
    }

    private static int ResolveMicrophoneIndex(string? microphoneId)
    {
        if (WaveIn.DeviceCount <= 0)
        {
            throw new InvalidOperationException("Windows reports no available microphone input devices.");
        }

        if (string.IsNullOrWhiteSpace(microphoneId))
        {
            return 0;
        }

        const string prefix = "wavein:";
        if (!microphoneId.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
            || !int.TryParse(microphoneId[prefix.Length..], out var index)
            || index < 0
            || index >= WaveIn.DeviceCount)
        {
            throw new InvalidOperationException("The selected microphone is no longer available. Choose a microphone again.");
        }

        return index;
    }

    private static int TryResolveFallbackMicrophoneIndex(string? preferredMicrophoneId)
    {
        if (WaveIn.DeviceCount <= 0)
        {
            return 0;
        }

        if (!string.IsNullOrWhiteSpace(preferredMicrophoneId))
        {
            const string prefix = "wavein:";
            if (preferredMicrophoneId.StartsWith(prefix, StringComparison.OrdinalIgnoreCase)
                && int.TryParse(preferredMicrophoneId[prefix.Length..], out var index)
                && index >= 0
                && index < WaveIn.DeviceCount)
            {
                return index;
            }
        }

        return 0;
    }

    private static float CalculateLevel(byte[] buffer, int count)
    {
        if (count < 2)
        {
            return 0;
        }

        double sumSquares = 0;
        var samples = count / 2;
        for (var offset = 0; offset + 1 < count; offset += 2)
        {
            var sample = (short)(buffer[offset] | (buffer[offset + 1] << 8));
            var normalized = sample / 32768.0;
            sumSquares += normalized * normalized;
        }

        return (float)Math.Clamp(Math.Sqrt(sumSquares / Math.Max(1, samples)), 0, 1);
    }

    private static List<TrackInput> BuildTrackInputs(string directory, RecordingManifest manifest)
    {
        var inputs = new List<TrackInput>();
        if (!string.IsNullOrWhiteSpace(manifest.MicrophoneFileName))
        {
            inputs.Add(new TrackInput(SafeCombine(directory, manifest.MicrophoneFileName), 0));
        }

        if (!string.IsNullOrWhiteSpace(manifest.SystemFileName))
        {
            inputs.Add(new TrackInput(SafeCombine(directory, manifest.SystemFileName), 0));
        }

        if (manifest.ExtraSegments is not null)
        {
            foreach (var segment in manifest.ExtraSegments)
            {
                if (string.IsNullOrWhiteSpace(segment.FileName))
                {
                    continue;
                }

                var offset = double.IsFinite(segment.StartOffsetSeconds) && segment.StartOffsetSeconds > 0
                    ? segment.StartOffsetSeconds
                    : 0;
                inputs.Add(new TrackInput(SafeCombine(directory, segment.FileName), offset));
            }
        }

        return inputs;
    }

    private static void FinalizeTracks(string targetPath, IReadOnlyList<TrackInput> inputs)
    {
        var tracks = new List<AudioFileReader>();
        var providers = new List<ISampleProvider>();
        var temporaryOutput = targetPath + ".halle-finalizing.wav";
        try
        {
            foreach (var input in inputs)
            {
                if (string.IsNullOrWhiteSpace(input.Path) || !File.Exists(input.Path) || new FileInfo(input.Path).Length <= 44)
                {
                    continue;
                }

                var reader = new AudioFileReader(input.Path);
                tracks.Add(reader);
                var normalized = NormalizeForMix(reader);
                if (input.StartOffsetSeconds > 0)
                {
                    normalized = new OffsetSampleProvider(normalized)
                    {
                        DelayBy = TimeSpan.FromSeconds(input.StartOffsetSeconds),
                    };
                }
                providers.Add(normalized);
            }

            if (providers.Count == 0)
            {
                throw new InvalidDataException("No recoverable audio samples were recorded.");
            }

            ISampleProvider output = providers.Count == 1
                ? providers[0]
                : new MixingSampleProvider(providers) { ReadFully = false };

            TryDelete(temporaryOutput);
            WaveFileWriter.CreateWaveFile16(temporaryOutput, output);
            File.Move(temporaryOutput, targetPath, true);
        }
        finally
        {
            foreach (var track in tracks)
            {
                track.Dispose();
            }

            if (File.Exists(temporaryOutput))
            {
                TryDelete(temporaryOutput);
            }
        }
    }

    private static ISampleProvider NormalizeForMix(ISampleProvider source)
    {
        ISampleProvider provider = source.WaveFormat.Channels switch
        {
            1 => new MonoToStereoSampleProvider(source),
            2 => source,
            _ => new DownmixToStereoSampleProvider(source),
        };

        if (provider.WaveFormat.SampleRate != OutputSampleRate)
        {
            provider = new WdlResamplingSampleProvider(provider, OutputSampleRate);
        }

        return provider;
    }

    private static bool RepairWaveHeader(string path)
    {
        if (!File.Exists(path))
        {
            return false;
        }

        using var stream = new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None);
        if (stream.Length < 44)
        {
            return false;
        }

        using var reader = new BinaryReader(stream, System.Text.Encoding.ASCII, leaveOpen: true);
        using var writer = new BinaryWriter(stream, System.Text.Encoding.ASCII, leaveOpen: true);
        if (new string(reader.ReadChars(4)) != "RIFF")
        {
            return false;
        }

        stream.Position = 8;
        if (new string(reader.ReadChars(4)) != "WAVE")
        {
            return false;
        }

        long dataSizeOffset = -1;
        long dataStart = -1;
        var blockAlign = 1;
        stream.Position = 12;
        while (stream.Position + 8 <= stream.Length)
        {
            var chunkId = new string(reader.ReadChars(4));
            var chunkSize = reader.ReadUInt32();
            var chunkData = stream.Position;

            if (chunkId == "fmt " && chunkSize >= 16 && chunkData + 16 <= stream.Length)
            {
                stream.Position = chunkData + 12;
                blockAlign = Math.Max(1, (int)reader.ReadUInt16());
            }
            else if (chunkId == "data")
            {
                dataSizeOffset = chunkData - 4;
                dataStart = chunkData;
                break;
            }

            var next = chunkData + chunkSize + (chunkSize & 1);
            if (next <= chunkData || next > stream.Length)
            {
                break;
            }
            stream.Position = next;
        }

        if (dataSizeOffset < 0 || dataStart < 0 || dataStart > stream.Length)
        {
            return false;
        }

        var available = stream.Length - dataStart;
        var aligned = available - (available % blockAlign);
        if (aligned <= 0 || aligned > uint.MaxValue)
        {
            return false;
        }

        var effectiveLength = dataStart + aligned;
        stream.Position = dataSizeOffset;
        writer.Write((uint)aligned);
        stream.Position = 4;
        writer.Write((uint)Math.Min(uint.MaxValue, effectiveLength - 8));
        writer.Flush();
        stream.Flush(true);
        return true;
    }

    private static void WriteManifest(string path, RecordingManifest manifest)
    {
        var temporaryPath = path + ".tmp";
        var json = JsonSerializer.Serialize(manifest);
        File.WriteAllText(temporaryPath, json);
        File.Move(temporaryPath, path, true);
    }

    private static string PartialPath(string targetPath, string source)
        => Path.Combine(Path.GetDirectoryName(targetPath)!, $".{Path.GetFileName(targetPath)}.halle-{source}.partial.wav");

    private static string ManifestPath(string targetPath)
        => Path.Combine(Path.GetDirectoryName(targetPath)!, $".{Path.GetFileName(targetPath)}.halle-recording.json");

    private static string SafeCombine(string directory, string fileName)
    {
        if (!string.Equals(Path.GetFileName(fileName), fileName, StringComparison.Ordinal))
        {
            throw new InvalidDataException("Interrupted recording metadata contains an invalid file name.");
        }

        return Path.Combine(directory, fileName);
    }

    private static TaskCompletionSource<object?> NewStoppedSource()
        => new(TaskCreationOptions.RunContinuationsAsynchronously);

    private static void TryDelete(string path)
    {
        try
        {
            File.Delete(path);
        }
        catch
        {
            // Cleanup after a successful finalization is best-effort.
        }
    }

    private void ThrowIfDisposed()
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
    }

    private sealed record TrackInput(string Path, double StartOffsetSeconds);

    private sealed record TrackSegmentEntry(string FileName, double StartOffsetSeconds = 0);

    private sealed record RecordingManifest(
        string TargetFileName,
        string MicrophoneFileName,
        string? SystemFileName,
        CaptureMode Mode,
        DateTimeOffset StartedUtc,
        IReadOnlyList<TrackSegmentEntry>? ExtraSegments = null);

    private sealed class MicrophoneChannel : IDisposable
    {
        private readonly EventHandler<WaveInEventArgs> _dataHandler;
        private readonly EventHandler<StoppedEventArgs> _stoppedHandler;
        private bool _disposed;

        public MicrophoneChannel(
            int deviceIndex,
            WaveInEvent capture,
            TimedWaveSink sink,
            Action<MicrophoneChannel, WaveInEventArgs> onData,
            Action<MicrophoneChannel, StoppedEventArgs> onStopped)
        {
            DeviceIndex = deviceIndex;
            Capture = capture;
            Sink = sink;
            Stopped = NewStoppedSource();
            _dataHandler = (_, args) => onData(this, args);
            _stoppedHandler = (_, args) => onStopped(this, args);
            Capture.DataAvailable += _dataHandler;
            Capture.RecordingStopped += _stoppedHandler;
        }

        public int DeviceIndex { get; }
        public WaveInEvent Capture { get; }
        public TimedWaveSink Sink { get; }
        public TaskCompletionSource<object?> Stopped { get; }
        public bool Started { get; private set; }
        public bool DetachRequested { get; set; }

        public void Start()
        {
            Capture.StartRecording();
            Started = true;
        }

        public void Dispose()
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            Capture.DataAvailable -= _dataHandler;
            Capture.RecordingStopped -= _stoppedHandler;
            Capture.Dispose();
            Sink.Dispose();
        }
    }

    private sealed class LoopbackChannel : IDisposable
    {
        private readonly EventHandler<WaveInEventArgs> _dataHandler;
        private readonly EventHandler<StoppedEventArgs> _stoppedHandler;
        private bool _disposed;

        public LoopbackChannel(
            string endpointId,
            string friendlyName,
            AudioEndpointRole role,
            MMDevice device,
            WasapiLoopbackCapture capture,
            TimedWaveSink sink,
            Action<LoopbackChannel, WaveInEventArgs> onData,
            Action<LoopbackChannel, StoppedEventArgs> onStopped)
        {
            EndpointId = endpointId;
            FriendlyName = friendlyName;
            Role = role;
            Device = device;
            Capture = capture;
            Sink = sink;
            Stopped = NewStoppedSource();
            _dataHandler = (_, args) => onData(this, args);
            _stoppedHandler = (_, args) => onStopped(this, args);
            Capture.DataAvailable += _dataHandler;
            Capture.RecordingStopped += _stoppedHandler;
        }

        public string EndpointId { get; }
        public string FriendlyName { get; }
        public AudioEndpointRole Role { get; }
        public MMDevice Device { get; }
        public WasapiLoopbackCapture Capture { get; }
        public TimedWaveSink Sink { get; }
        public TaskCompletionSource<object?> Stopped { get; }
        public bool Started { get; private set; }
        public bool DetachRequested { get; set; }

        public void Start()
        {
            Capture.StartRecording();
            Started = true;
        }

        public void Dispose()
        {
            if (_disposed)
            {
                return;
            }
            _disposed = true;
            Capture.DataAvailable -= _dataHandler;
            Capture.RecordingStopped -= _stoppedHandler;
            Capture.Dispose();
            Device.Dispose();
            Sink.Dispose();
        }
    }

    private sealed class DeviceNotificationClient : IMMNotificationClient
    {
        private readonly Action<DataFlow, Role, string> _onDefaultDeviceChanged;
        private readonly Action<string, DeviceState> _onDeviceStateChanged;
        private readonly Action<string> _onDeviceRemoved;
        private readonly Action<string> _onDeviceAdded;

        public DeviceNotificationClient(
            Action<DataFlow, Role, string> onDefaultDeviceChanged,
            Action<string, DeviceState> onDeviceStateChanged,
            Action<string> onDeviceRemoved,
            Action<string> onDeviceAdded)
        {
            _onDefaultDeviceChanged = onDefaultDeviceChanged;
            _onDeviceStateChanged = onDeviceStateChanged;
            _onDeviceRemoved = onDeviceRemoved;
            _onDeviceAdded = onDeviceAdded;
        }

        public void OnDeviceStateChanged(string deviceId, DeviceState newState)
            => _onDeviceStateChanged(deviceId, newState);

        public void OnDeviceAdded(string pwstrDeviceId)
            => _onDeviceAdded(pwstrDeviceId);

        public void OnDeviceRemoved(string deviceId)
            => _onDeviceRemoved(deviceId);

        public void OnDefaultDeviceChanged(DataFlow flow, Role role, string defaultDeviceId)
            => _onDefaultDeviceChanged(flow, role, defaultDeviceId);

        public void OnPropertyValueChanged(string pwstrDeviceId, PropertyKey key)
        {
        }
    }

    private sealed class TimedWaveSink : IDisposable
    {
        private readonly object _gate = new();
        private readonly WaveFileWriter _writer;
        private readonly WaveFormat _format;
        private readonly Stopwatch _clock;
        private readonly double _segmentStartSeconds;
        private readonly byte[] _zeroBuffer = new byte[64 * 1024];
        private long _dataBytes;
        private bool _disposed;

        public TimedWaveSink(string path, WaveFormat format, Stopwatch clock, double segmentStartSeconds = 0)
        {
            _format = format;
            _clock = clock;
            _segmentStartSeconds = Math.Max(0, segmentStartSeconds);
            _writer = new WaveFileWriter(path, format);
        }

        public void Write(byte[] buffer, int count)
        {
            if (count <= 0)
            {
                return;
            }

            lock (_gate)
            {
                ObjectDisposedException.ThrowIf(_disposed, this);

                var callbackEndSeconds = Math.Max(0, _clock.Elapsed.TotalSeconds - _segmentStartSeconds);
                var bufferSeconds = count / (double)_format.AverageBytesPerSecond;
                var callbackStartSeconds = Math.Max(0, callbackEndSeconds - bufferSeconds);
                var desiredStartBytes = AlignToBlock((long)(callbackStartSeconds * _format.AverageBytesPerSecond));
                var gapBytes = desiredStartBytes - _dataBytes;
                var toleranceBytes = AlignToBlock((long)(_format.AverageBytesPerSecond * GapToleranceMilliseconds / 1000.0));
                if (gapBytes > toleranceBytes)
                {
                    WriteSilence(gapBytes);
                }

                _writer.Write(buffer, 0, count);
                _writer.Flush();
                _dataBytes += count;
            }
        }

        public void Dispose()
        {
            lock (_gate)
            {
                if (_disposed)
                {
                    return;
                }

                _disposed = true;
                _writer.Dispose();
            }
        }

        private void WriteSilence(long bytes)
        {
            var remaining = AlignToBlock(bytes);
            while (remaining > 0)
            {
                var count = (int)Math.Min(remaining, _zeroBuffer.Length);
                count -= count % _format.BlockAlign;
                if (count <= 0)
                {
                    break;
                }

                _writer.Write(_zeroBuffer, 0, count);
                _dataBytes += count;
                remaining -= count;
            }
        }

        private long AlignToBlock(long bytes) => bytes - (bytes % _format.BlockAlign);
    }

    private sealed class DownmixToStereoSampleProvider : ISampleProvider
    {
        private readonly ISampleProvider _source;
        private float[] _sourceBuffer = Array.Empty<float>();

        public DownmixToStereoSampleProvider(ISampleProvider source)
        {
            _source = source;
            WaveFormat = WaveFormat.CreateIeeeFloatWaveFormat(source.WaveFormat.SampleRate, 2);
        }

        public WaveFormat WaveFormat { get; }

        public int Read(float[] buffer, int offset, int count)
        {
            var requestedFrames = count / 2;
            var sourceSamplesNeeded = requestedFrames * _source.WaveFormat.Channels;
            if (_sourceBuffer.Length < sourceSamplesNeeded)
            {
                _sourceBuffer = new float[sourceSamplesNeeded];
            }

            var sourceRead = _source.Read(_sourceBuffer, 0, sourceSamplesNeeded);
            var sourceFrames = sourceRead / _source.WaveFormat.Channels;
            for (var frame = 0; frame < sourceFrames; frame++)
            {
                double sum = 0;
                var sourceOffset = frame * _source.WaveFormat.Channels;
                for (var channel = 0; channel < _source.WaveFormat.Channels; channel++)
                {
                    sum += _sourceBuffer[sourceOffset + channel];
                }

                var mono = (float)(sum / _source.WaveFormat.Channels);
                buffer[offset + frame * 2] = mono;
                buffer[offset + frame * 2 + 1] = mono;
            }

            return sourceFrames * 2;
        }
    }
}
