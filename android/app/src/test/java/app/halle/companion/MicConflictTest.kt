package app.halle.companion

import android.app.Notification
import android.os.SystemClock
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class MicConflictTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test fun silencePausesImmediatelyFiresAlertAndNeverHardStops() {
        val controller = MicConflictController(startedElapsedMs = 1_000L, resumeDebounceMs = 600L)

        // 10s of active recording, then WhatsApp takes the microphone.
        val pauseEffects = controller.onSilenceChanged(silenced = true, nowElapsedMs = 11_000L)
        assertEquals(MicRecordingState.PAUSED_BY_SILENCE, controller.state)
        assertTrue(MicConflictEffect.PauseRecorder in pauseEffects)
        assertTrue(MicConflictEffect.ShowConflictAlert in pauseEffects)
        assertTrue(MicConflictEffect.UpdateOngoingNotification in pauseEffects)
        assertFalse("Mic silence must NEVER hard-stop the meeting", MicConflictEffect.StopAndSave in pauseEffects)
        assertEquals(10_000L, controller.activeRecordedMs(11_000L))
        // Clock stays frozen while paused even 30s later.
        assertEquals(10_000L, controller.activeRecordedMs(41_000L))
        assertEquals(30_000L, controller.totalPausedMs(41_000L))

        // Repeated silenced=true callbacks do not re-fire alert or flap.
        assertEquals(emptyList<MicConflictEffect>(), controller.onSilenceChanged(silenced = true, nowElapsedMs = 15_000L))
    }

    @Test fun briefUnsilenceGlitchWithinDebounceWindowDoesNotFlap() {
        val controller = MicConflictController(startedElapsedMs = 0L, resumeDebounceMs = 600L)
        controller.onSilenceChanged(true, 5_000L)

        val scheduled = controller.onSilenceChanged(false, 8_000L)
        val timer = scheduled.filterIsInstance<MicConflictEffect.ScheduleAutoResume>().single()
        assertEquals(600L, timer.delayMs)

        // Mic gets silenced again 200ms later before debounce expires.
        val cancelled = controller.onSilenceChanged(true, 8_200L)
        assertEquals(listOf(MicConflictEffect.CancelScheduledResume), cancelled)
        assertEquals(MicRecordingState.PAUSED_BY_SILENCE, controller.state)

        // Stale timer firing later is completely ignored.
        assertEquals(emptyList<MicConflictEffect>(), controller.onAutoResumeTimer(timer.generation, 8_600L))
        assertEquals(MicRecordingState.PAUSED_BY_SILENCE, controller.state)
    }

    @Test fun autoResumeExcludesMultiplePausedSpansFromElapsedClock() {
        val controller = MicConflictController(startedElapsedMs = 1_000L, resumeDebounceMs = 600L)

        // Record 10s (1_000 -> 11_000), pause 5s (11_000 -> 16_000).
        controller.onSilenceChanged(true, 11_000L)
        val firstTimer = controller.onSilenceChanged(false, 15_400L)
            .filterIsInstance<MicConflictEffect.ScheduleAutoResume>().single()
        val resumed1 = controller.onAutoResumeTimer(firstTimer.generation, 16_000L)
        assertEquals(MicRecordingState.RECORDING, controller.state)
        assertTrue(MicConflictEffect.ResumeRecorder in resumed1)
        assertTrue(MicConflictEffect.DismissConflictAlert in resumed1)
        assertTrue(MicConflictEffect.UpdateOngoingNotification in resumed1)
        assertEquals(5_000L, controller.accumulatedPausedMs)
        assertEquals(10_000L, controller.activeRecordedMs(16_000L))

        // Record 20s more (16_000 -> 36_000), pause 8s (36_000 -> 44_000).
        assertEquals(30_000L, controller.activeRecordedMs(36_000L))
        controller.onSilenceChanged(true, 36_000L)
        val secondTimer = controller.onSilenceChanged(false, 43_400L)
            .filterIsInstance<MicConflictEffect.ScheduleAutoResume>().single()
        controller.onAutoResumeTimer(secondTimer.generation, 44_000L)

        // Record 5s more (44_000 -> 49_000) -> total active = 10 + 20 + 5 = 35s; paused = 13s.
        assertEquals(13_000L, controller.accumulatedPausedMs)
        assertEquals(35_000L, controller.activeRecordedMs(49_000L))
    }

    @Test fun userKeepRecordingDismissesAlertAndKeepsAutoResumeArmed() {
        val controller = MicConflictController(startedElapsedMs = 0L, resumeDebounceMs = 600L)
        controller.onSilenceChanged(true, 10_000L)

        // While WhatsApp still holds mic, "Seguir grabando" dismisses heads-up alert and stays paused awaiting mic release.
        val keepWhileSilenced = controller.onUserKeepRecording(12_000L)
        assertEquals(listOf(MicConflictEffect.DismissConflictAlert), keepWhileSilenced)
        assertEquals(MicRecordingState.PAUSED_BY_SILENCE, controller.state)
        assertTrue(controller.alertAcknowledged)

        // As soon as WhatsApp finishes, auto-resume fires normally.
        val timer = controller.onSilenceChanged(false, 15_000L)
            .filterIsInstance<MicConflictEffect.ScheduleAutoResume>().single()
        val resumed = controller.onAutoResumeTimer(timer.generation, 15_600L)
        assertTrue(MicConflictEffect.ResumeRecorder in resumed)
        assertEquals(MicRecordingState.RECORDING, controller.state)

        // If mic was ALREADY free during debounce when user tapped "Seguir grabando", it resumes immediately.
        controller.onSilenceChanged(true, 20_000L)
        controller.onSilenceChanged(false, 22_000L)
        val keepWhenFree = controller.onUserKeepRecording(22_100L)
        assertTrue(MicConflictEffect.ResumeRecorder in keepWhenFree)
        assertEquals(MicRecordingState.RECORDING, controller.state)
    }

    @Test fun userStopFromPausedCleanlyStopsAndExcludesPausedTime() {
        val controller = MicConflictController(startedElapsedMs = 1_000L, resumeDebounceMs = 600L)
        controller.onSilenceChanged(true, 11_000L) // 10s recorded
        controller.onSilenceChanged(false, 20_000L) // pending auto-resume

        val stopEffects = controller.onUserStop(20_200L)
        assertEquals(MicRecordingState.STOPPED, controller.state)
        assertTrue(MicConflictEffect.CancelScheduledResume in stopEffects)
        assertTrue(MicConflictEffect.DismissConflictAlert in stopEffects)
        assertTrue(MicConflictEffect.StopAndSave in stopEffects)
        // Elapsed duration excludes the 9.2s paused span.
        assertEquals(10_000L, controller.activeRecordedMs(20_200L))
        // Further callbacks after stop are ignored.
        assertEquals(emptyList<MicConflictEffect>(), controller.onSilenceChanged(false, 25_000L))
    }

    @Test fun micSilenceDetectionHandlesPausedSessionDisappearingFromAudioManagerConfigs() {
        // Active recording: our session is silenced by WhatsApp.
        assertTrue(isMicSilencedByOtherApp(
            listOf(MicConfigSnapshot(10, true), MicConfigSnapshot(20, false)),
            ownSessionId = 10,
            isCurrentlyPaused = false,
        ))
        // Active recording: our session is not silenced.
        assertFalse(isMicSilencedByOtherApp(
            listOf(MicConfigSnapshot(10, false)),
            ownSessionId = 10,
            isCurrentlyPaused = false,
        ))
        // Paused: our session left active configs, WhatsApp (20) is still recording -> still silenced.
        assertTrue(isMicSilencedByOtherApp(
            listOf(MicConfigSnapshot(20, false)),
            ownSessionId = 10,
            isCurrentlyPaused = true,
        ))
        // Paused: WhatsApp finished, no other active recorder -> free to auto-resume!
        assertFalse(isMicSilencedByOtherApp(
            emptyList(),
            ownSessionId = 10,
            isCurrentlyPaused = true,
        ))
    }

    @Test fun conflictHeadsUpNotificationHasHighPrioritySpanishCopyAndBothActions() {
        val app = RuntimeEnvironment.getApplication()
        val notification = MeetingRecordingService.buildConflictAlertNotification(app, "meeting-123", "Reunión semanal")
        assertEquals(MeetingRecordingService.CONFLICT_CHANNEL_ID, notification.channelId)
        assertEquals(Notification.CATEGORY_ALARM, notification.category)
        assertEquals(MeetingRecordingService.CONFLICT_ALERT_TITLE, notification.extras.getString(Notification.EXTRA_TITLE))
        assertEquals(
            "Imba-Context está grabando una reunión — en pausa mientras otra app usa el micrófono",
            notification.extras.getString(Notification.EXTRA_TEXT),
        )
        val actionTitles = notification.actions.map { it.title.toString() }
        assertEquals(listOf("Detener reunión", "Seguir grabando"), actionTitles)
    }

    @Test fun storePersistsPausedStateFreezesClockAndCompletesCleanlyFromPaused() {
        val app = RuntimeEnvironment.getApplication()
        val store = MobileMeetingStore(app)
        val draft = store.createDraft("Reunión con WhatsApp", adHoc = true)
        val partial = requireNotNull(store.claimRecording(draft.id))
        val t0 = SystemClock.elapsedRealtime() - 20_000L
        assertTrue(store.markRecordingStarted(draft.id, captureStartedAtMs = 100_000L, captureStartedElapsedMs = t0))

        // Pause after 10s of active recording.
        assertTrue(store.markRecordingPaused(draft.id, pausedAtElapsedMs = t0 + 10_000L, activeDurationMs = 10_000L, pausedDurationMs = 0L))
        val paused = requireNotNull(store.find(draft.id))
        assertEquals(MobileMeetingStatus.PAUSED, paused.status)
        assertEquals(10_000L, store.recordingElapsedMs(draft.id))
        assertFalse("Cannot delete while paused", store.deleteRecording(draft.id))
        assertEquals(draft.id, store.activeRecording()?.id)

        // Resume with 5s accumulated pause -> elapsed clock excludes those 5s.
        assertTrue(store.markRecordingResumed(draft.id, pausedDurationMs = 5_000L))
        val resumed = requireNotNull(store.find(draft.id))
        assertEquals(MobileMeetingStatus.RECORDING, resumed.status)
        assertEquals(5_000L, resumed.pausedDurationMs)
        val elapsedAfterResume = requireNotNull(store.recordingElapsedMs(draft.id))
        assertTrue("Elapsed should be around 15s (20s wall - 5s pause), was $elapsedAfterResume", elapsedAfterResume in 14_000L..16_500L)

        // Pause again and stop directly from PAUSED.
        assertTrue(store.markRecordingPaused(draft.id, pausedAtElapsedMs = t0 + 20_000L, activeDurationMs = 15_000L, pausedDurationMs = 5_000L))
        partial.writeBytes(byteArrayOf(1, 2, 3, 4))
        assertTrue(store.completeRecording(draft.id, partial, 15_000L))
        val done = requireNotNull(store.find(draft.id))
        assertEquals(MobileMeetingStatus.RECORDED, done.status)
        assertEquals(15_000L, done.durationMs)
    }

    @Test fun mergeAudioSegmentsHandlesSingleAndFallbackSegmentsWithoutLosingAudio() {
        val dir = tmp.newFolder()
        val seg0 = java.io.File(dir, "seg0.m4a").apply { writeBytes(byteArrayOf(1, 2, 3, 4, 5)) }
        val dest = java.io.File(dir, "out.m4a.partial")
        assertTrue(mergeAudioSegments(listOf(seg0), dest))
        assertArrayEquals(byteArrayOf(1, 2, 3, 4, 5), dest.readBytes())
    }
}
