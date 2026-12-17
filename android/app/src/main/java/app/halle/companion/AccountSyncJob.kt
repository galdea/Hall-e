package app.halle.companion

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import org.json.JSONObject
import java.io.IOException
import java.util.IdentityHashMap
import java.util.concurrent.Executors
import java.util.concurrent.Future

internal object AccountSync {
    private val executor = Executors.newSingleThreadExecutor()
    fun run(context: Context, done: (Exception?) -> Unit): Future<*> = executor.submit {
        val sessions = AccountSessions(context)
        try {
            val revocationError = runCatching { sessions.revokePending() }.exceptionOrNull() as? Exception
            val session = sessions.current()
            if (session != null) {
                try {
                    val calendar = AccountCalendar(context, session)
                    val request = live(sessions, session)
                    // Resolve project adoption before delivering meetings that may reference a newly shared name.
                    val features = try { calendar.refreshFeatures(request) } catch (error: Exception) {
                        if (error is AccountHttpError && error.status == 401) throw error
                        calendar.features()
                    }
                    SharedProjectRepository(calendar, LocalStore(context, session.scope), request)
                        .reconcileCachedProjects(features.sharedProjects, ::logDeferredProject)
                    val projectError = if (features.projectSync) try {
                        calendar.projectRegistry.sync(request); null
                    } catch (error: Exception) {
                        if (error is AccountHttpError && error.status == 401) throw error
                        error
                    } else null
                    fun requireLive() {
                        if (Thread.currentThread().isInterrupted || sessions.current() != session) throw IOException("Session changed")
                    }
                    // Held, not swallowed: a deferred calendar error must not also starve the direct pass below.
                    var syncError: Exception? = null
                    try {
                    calendar.sync(request, verifyReadback = { path, expected ->
                        AccountTransport.verifyPhoneText(session, path, expected, ::requireLive)
                    }, sendPhoto = { path, bytes, headers ->
                        requireLive()
                        // The photo's own media type, which the service checks against its bytes.
                        AccountTransport.sendPhoto(session.origin, path, session.token, bytes, "image/jpeg", headers)
                            .also { requireLive() }
                    }, fetchTranscript = { path ->
                        requireLive()
                        AccountTransport.requestText(session.origin, path, session.token).also { requireLive() }
                    })
                    } catch (error: Exception) {
                        if (error is AccountHttpError && error.status == 401) throw error
                        syncError = error
                    }
                    // After the calendar, never before it: a 25 MiB upload must not keep meetings from syncing.
                    var directError: Exception? = null
                    val directReady = try {
                        calendar.prepareDirectPhoneTranscripts(
                            active = { !Thread.currentThread().isInterrupted && sessions.current() == session },
                            onDeferred = { if (directError == null) directError = it }
                        )
                    } catch (error: AccountHttpError) {
                        if (error.status == 401) throw error
                        if (directError == null) directError = error
                        false
                    } catch (error: IOException) {
                        if (directError == null) directError = error
                        false
                    }
                    // This pass already published what it had, so newly recognized text needs a pass of its own.
                    if (directReady) {
                        AccountSyncJob.scheduleTransfer(context)
                        run(context) {}
                    }
                    // Read after the direct pass: a fallback it marked is what decides the reminder below.
                    if (calendar.phoneTranscripts.ids().any { calendar.requiresForegroundRecognition(it) }) {
                        // Runs recognition when Imba-Context is on screen; otherwise says once that reopening finishes it.
                        PhoneRecognition.wake(context)
                    }
                    PhoneTranscriptReminder.refresh(context, visible = PhoneRecognition.onScreen())
                    // The calendar's own failure still ends the pass, and still earns its backoff.
                    syncError?.let { throw it }
                    // Adopted only after this pass: the request guard compares the whole session, expiry included.
                    if (calendar.renewedUntil > 0L) runCatching { sessions.adoptExpiry(session, calendar.renewedUntil) }
                    if (projectError != null) throw projectError
                    // The calendar sync above already succeeded, so a deferred direct attempt is not a failed
                    // pass: raising it here would back the whole sync off over an opportunistic upload.
                    directError?.let {
                        runCatching {
                            android.util.Log.w("HallESync", "direct transcription deferred: " +
                                "${it::class.java.simpleName}: ${it.message ?: "unknown"}")
                        }
                    }
                    try {
                        calendar.refreshRecentContextSegments(request)
                    } catch (error: AccountHttpError) {
                        if (error.status == 401) throw error
                    } catch (_: Exception) {
                    }
                } catch (error: AccountHttpError) {
                    if (error.status == 401) sessions.logout(session, false)
                    if (error.status == 403 && (error.purgeCaches || error.reason == "membership_revoked") && !error.projectId.isNullOrBlank()) {
                        runCatching {
                            SharedProjectCachePurger.purge(context, session, error.projectId, error.revokedShareTokens)
                        }
                    }
                    throw error
                }
            }
            done(revocationError)
        } catch (error: Exception) { done(error) }
    }

    private fun logDeferredProject(error: Exception) {
        android.util.Log.w("HallESync", "Shared project refresh deferred: " + error.javaClass.simpleName)
    }

    /** Refreshes only this account's projects. Opening the Projects tab never starts an audio upload. */
    fun refreshProjects(context: Context, expectedSession: AccountSession, done: (Exception?) -> Unit): Future<*> = executor.submit {
        val sessions = AccountSessions(context)
        try {
            check(sessions.current() == expectedSession) { "La sesión cambió." }
            val calendar = AccountCalendar(context, expectedSession)
            val request = live(sessions, expectedSession)
            val features = calendar.refreshFeatures(request)
            SharedProjectRepository(calendar, LocalStore(context, expectedSession.scope), request)
                .reconcileCachedProjects(features.sharedProjects, ::logDeferredProject)
            if (features.projectSync) calendar.projectRegistry.sync(request)
            check(sessions.current() == expectedSession) { "La sesión cambió." }
            done(null)
        } catch (error: Exception) {
            if (error is AccountHttpError && error.status == 401) sessions.logout(expectedSession, false)
            if (error is AccountHttpError && error.status == 403 &&
                (error.purgeCaches || error.reason == "membership_revoked") && !error.projectId.isNullOrBlank()) {
                runCatching {
                    SharedProjectCachePurger.purge(context, expectedSession, error.projectId, error.revokedShareTokens)
                }
            }
            done(error)
        }
    }

    /**
     * Runs on the sync thread so no pull can rewrite the wiped calendar afterwards. On 202 the account's local cache
     * and stored session are removed without queuing a logout revocation; the service already revoked every session.
     */
    fun deleteAccount(context: Context, session: AccountSession, done: (Exception?) -> Unit): Future<*> = executor.submit {
        val sessions = AccountSessions(context)
        try {
            try {
                AccountCalendar(context, session).deleteAccount(live(sessions, session),
                    keepRecordings = { AccountRecordingMoves.add(context, session.scope) }) {
                    try {
                        try { LinkedGoogleCalendars(context, session.scope).clearOnDeletion() }
                        finally {
                            try { SharedSessionClient.removeOwnerPairing(context, session.scope) }
                            finally { LocalStore(context, session.scope).clearPersonalMetadata() }
                        }
                    } finally { sessions.logout(session, false) }
                }
            } catch (error: AccountHttpError) {
                if (error.status == 401) sessions.logout(session, false)
                throw error
            }
            done(null)
        } catch (error: Exception) { done(error) }
        // A recording still in progress is moved when its recorder stops (MeetingRecordingService).
        AccountRecordingMoves.resumeAsync(context)
    }

    private fun live(sessions: AccountSessions, session: AccountSession): (String, String, JSONObject?, ByteArray?) -> JSONObject {
        fun requireActive() {
            if (Thread.currentThread().isInterrupted || sessions.current() != session) throw IOException("Session changed")
        }
        return { path, method, body, bytes ->
            requireActive()
            try {
                AccountTransport.request(session.origin, path, method, session.token, body, bytes).also { requireActive() }
            } catch (error: Exception) {
                requireActive()
                throw error
            }
        }
    }
}

class AccountSyncJob : JobService() {
    private val running = IdentityHashMap<JobParameters, Future<*>>()
    override fun onStartJob(params: JobParameters): Boolean {
        // A one-shot upload and the periodic pull can overlap. A stopped run must never finish its replacement.
        running[params] = AccountSync.run(applicationContext) { error ->
            if (error == null) {
                runCatching { android.util.Log.i("HallESync", "AccountSyncJob completed") }
            } else {
                val detail = if (error is AccountHttpError) "HTTP ${error.status}${error.reason?.let { " ($it)" } ?: ""}"
                else "${error::class.java.simpleName}: ${error.message ?: "unknown"}"
                runCatching { android.util.Log.w("HallESync", "AccountSyncJob failed: $detail") }
            }
            mainExecutor.execute {
                if (running.remove(params) != null) {
                    if (AccountSessions(this).current() == null) periodic(this, false)
                    jobFinished(params, error != null && (error !is AccountHttpError || error.status != 401))
                }
            }
        }
        return true
    }
    override fun onStopJob(params: JobParameters): Boolean { running.remove(params)?.cancel(true); return true }
    companion object {
        private const val UPLOAD = 0x484143
        private const val PERIODIC = 0x484144
        private fun builder(context: Context, id: Int) = JobInfo.Builder(id, ComponentName(context, AccountSyncJob::class.java))
            .setPersisted(true).setRequiredNetworkType(JobInfo.NETWORK_TYPE_ANY)
        fun schedule(context: Context) {
            PhoneRecognition.wake(context)
            scheduleTransfer(context)
        }
        internal fun scheduleTransfer(context: Context) {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            if (scheduler.getPendingJob(UPLOAD) == null) scheduler.schedule(builder(context, UPLOAD)
                .setBackoffCriteria(30000L, JobInfo.BACKOFF_POLICY_EXPONENTIAL).build())
        }
        /** Commit callers' outbox first, wake a live transfer, and retain the persisted network retry across a restart. */
        fun kick(context: Context) {
            val app = context.applicationContext
            schedule(app)
            AccountSync.run(app) { /* JobScheduler owns retry and account state carries the last acknowledged checkpoint. */ }
        }
        fun periodic(context: Context, enabled: Boolean) {
            val scheduler = context.getSystemService(JobScheduler::class.java)
            if (!enabled) scheduler.cancel(PERIODIC)
            else if (scheduler.getPendingJob(PERIODIC) == null) scheduler.schedule(builder(context, PERIODIC)
                .setPeriodic(15 * 60 * 1000L).build())
        }
    }
}
