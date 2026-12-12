package app.halle.companion

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Handler
import android.os.Looper
import java.time.LocalDate
import java.time.ZoneId
import java.util.concurrent.Executors

/** Coalesces range reads, fences callbacks to the owner and keeps network I/O off the recording/snapshot worker. */
internal class OrbitaAgendaRefresh(
    private val context: Context, private val sessions: AccountSessions, private val login: OrbitaLogin,
    private val changed: () -> Unit,
) {
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor { Thread(it, "halle-orbita-calendar") }
    @Volatile private var closed = false
    @Volatile private var sequence = 0L
    @Volatile private var view: GoogleAgendaView? = null
    @Volatile var accountStatus = "loading"
        private set
    private var pending: AgendaWindow? = null
    private var pullAfterRead = false
    private var pulling = false
    private var pullAgain = false

    private fun online(): Boolean {
        val manager = context.getSystemService(ConnectivityManager::class.java) ?: return false
        return manager.getNetworkCapabilities(manager.activeNetwork)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true
    }

    private fun owns(window: AgendaWindow) = !closed && sessions.activeStamp() == window.stamp &&
        login.state().identity?.scope == window.scope && LinkedGoogleCalendars(context, window.scope).generation() == window.generation

    fun shown(owner: AccountSession): GoogleAgendaView? {
        val candidate = view ?: return null
        if (candidate.window.scope != owner.scope || !owns(candidate.window)) return null
        if (candidate.readAt > 0 && System.currentTimeMillis() - candidate.readAt !in 0..OrbitaGoogleAgenda.MAX_AGE_MS)
            return GoogleAgendaView(candidate.window, emptyList(), "unavailable", 0L)
        return candidate
    }

    /** Called on the main thread on resume/manual refresh or when navigating to a different range. */
    fun refresh(day: LocalDate, pullAccount: Boolean) {
        val stamp = sessions.activeStamp() ?: return
        val identity = login.state().identity ?: return
        val links = LinkedGoogleCalendars(context, identity.scope)
        val zone = ZoneId.systemDefault()
        val window = AgendaWindow(stamp, identity.scope, links.generation(), agendaRanges(day, LocalDate.now(zone), zone))
        // Start Imba-Context account sync immediately in parallel with Google Calendar reads so Mac-recorded
        // transcripts and finished cloud transcriptions land on Android in moments rather than waiting on Google.
        if (pullAccount) {
            if (online() && login.state().signedIn) pull(stamp) else accountStatus = "stale"
        }
        if (pending == window || (!pullAccount && pending == null && shown(identity)?.window == window)) return
        val request = ++sequence
        pending = window
        val prior = shown(identity)?.takeIf { it.window == window && it.readAt > 0 }
        view = prior?.copy(events = prior.events.map { it.copy(url = null) }, state = "stale")
            ?: GoogleAgendaView(window, emptyList(), "loading", 0L)
        worker.execute {
            if (closed || request != sequence) return@execute
            val reader = OrbitaGoogleAgenda(context, window)
            val cache = reader.cached(System.currentTimeMillis())
            if (cache != null) main.post {
                if (!closed && request == sequence && owns(window)) { view = cache; changed() }
            }
            val remote = online() && login.state().signedIn
            val result = if (remote) reader.read(identity, cache)
                else cache ?: GoogleAgendaView(window, emptyList(), "unavailable", 0L)
            main.post {
                if (closed || sequence != request) return@post
                pending = null
                if (sessions.activeStamp() != stamp || login.state().identity?.scope != identity.scope) return@post
                // The authoritative roster may have added or revoked an account during this read.
                if (!owns(window)) { refresh(day, pullAccount = false); return@post }
                view = result
                changed()
            }
        }
    }

    /** Lightweight foreground account sync without re-reading Google Calendar, for fast Mac/cloud transcript pickup. */
    fun pullAccountNow() {
        val stamp = sessions.activeStamp() ?: return
        if (!online() || !login.state().signedIn) return
        pull(stamp)
    }

    private fun pull(stamp: String) {
        if (pulling) { pullAgain = true; return }
        pulling = true
        accountStatus = "loading"
        AccountSync.run(context) { failure -> main.post {
            if (!closed && sessions.activeStamp() == stamp) {
                pulling = false
                accountStatus = if (failure == null) "ready" else "stale"
                if (pullAgain) { pullAgain = false; pull(stamp) }
                changed()
            }
        } }
    }

    /** Rendered rows never carry their URL into the WebView. Recheck access when the user actually opens one. */
    fun joinGoogle(id: String, identity: AccountSession, callback: (String?) -> Unit) {
        val current = shown(identity)
        val row = current?.events?.firstOrNull { it.key == id && it.url != null }
        if (current == null || row == null || !login.state().signedIn) { callback(null); return }
        worker.execute {
            val link = runCatching {
                check(owns(current.window) && online())
                val events = LinkedSchedule(context, identity).readForDisplay(row.start, maxOf(row.end, row.start.plusSeconds(1))).rows
                safeMeetingUrl(events.firstOrNull { it.key == id }?.url)
            }.getOrNull()
            main.post { if (owns(current.window)) callback(link) }
        }
    }

    fun close() { closed = true; sequence++; main.removeCallbacksAndMessages(null); worker.shutdownNow() }
}
