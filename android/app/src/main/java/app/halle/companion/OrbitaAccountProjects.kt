package app.halle.companion

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.Executor

/** Keeps registry rows in the Projects tab and credentials in native storage. */
internal class OrbitaAccountProjects(
    private val activity: Activity,
    private val io: Executor,
    private val deliver: (JSONObject) -> Unit,
    private val sessions: AccountSessions = AccountSessions(activity),
    private val refreshProjects: (Context, AccountSession, (Exception?) -> Unit) -> Unit =
        { context, session, done -> AccountSync.refreshProjects(context, session, done) },
) {
    private var view: Int? = null
    private var generation = 0L
    private var foreground = false
    private var current: Listing? = null
    private data class Listing(val stamp: String, val session: AccountSession, val rows: JSONArray,
                               val supported: Boolean, val sharedProjectsEnabled: Boolean = false,
                               val handle: String = UUID.randomUUID().toString())
    private val observer = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == null || key == "active") {
            activity.runOnUiThread { if (foreground && view != null) load(true) }
        }
    }
    private val purgeListener = SharedProjectCachePurger.Listener { scope, _ ->
        activity.runOnUiThread {
            if (foreground && view != null && sessions.current()?.scope == scope) {
                load(false, "Se revocó el acceso a un proyecto compartido y se limpiaron sus datos locales.")
            }
        }
    }

    init {
        sessions.observeActive(observer)
        SharedProjectCachePurger.addListener(purgeListener)
    }

    fun visibility(visible: Boolean) {
        foreground = visible
        if (!visible) { invalidate(); return }
        if (view != null) load(true)
    }

    fun close() {
        foreground = false
        invalidate()
        view = null
        sessions.unobserveActive(observer)
        SharedProjectCachePurger.removeListener(purgeListener)
    }
    fun leave() { invalidate(); view = null }

    fun open(number: Int) {
        require(number > 0)
        view = number
        if (foreground) load(true)
    }

    private fun emit(state: String, listing: Listing? = null, notice: String? = null) {
        val number = view ?: return
        val data = JSONObject().put("view", number).put("state", state)
        listing?.let {
            data.put("rows", it.rows).put("handle", it.handle).put("supported", it.supported)
                .put("sharedProjectsEnabled", it.sharedProjectsEnabled)
        }
        notice?.let { data.put("notice", it) }
        deliver(JSONObject().put("accountProjects", data))
    }

    private fun invalidate() {
        generation++
        current = null
        emit("loading")
    }

    private fun load(refresh: Boolean, notice: String? = null) {
        if (refresh) invalidate()
        val turn = ++generation
        val stamp = sessions.activeStamp()
        io.execute {
            val result = runCatching {
                val session = sessions.current()
                if (session == null || stamp == null) null else {
                    val calendar = AccountCalendar(activity, session)
                    val features = calendar.features()
                    val localPreview = LocalStore(activity, session.scope).localSharedProjectsPreview
                    Listing(
                        stamp = stamp,
                        session = session,
                        rows = calendar.projectSummary(),
                        supported = features.projectSync,
                        sharedProjectsEnabled = features.isSharedProjectsActive(localPreview),
                    )
                }
            }
            activity.runOnUiThread {
                if (!foreground || generation != turn || activity.isFinishing || activity.isDestroyed) return@runOnUiThread
                if (stamp != sessions.activeStamp()) { load(true); return@runOnUiThread }
                val list = result.getOrNull()
                current = list
                when {
                    result.isFailure -> emit("error")
                    list == null || list.session.expiresAt <= System.currentTimeMillis() -> emit("signedOut")
                    else -> {
                        emit("ready", list, notice)
                        if (refresh) refreshProjects(activity.applicationContext, list.session) { error ->
                            if (error is AccountHttpError && error.status == 403 &&
                                (error.purgeCaches || error.reason == "membership_revoked") &&
                                !error.projectId.isNullOrBlank()) {
                                io.execute {
                                    runCatching {
                                        SharedProjectCachePurger.purge(
                                            activity.applicationContext,
                                            list.session,
                                            error.projectId,
                                            error.revokedShareTokens,
                                        )
                                    }
                                    activity.runOnUiThread {
                                        if (foreground && generation == turn && stamp == sessions.activeStamp()) {
                                            load(false, "Se revocó el acceso al proyecto compartido y se limpiaron sus datos locales.")
                                        }
                                    }
                                }
                            } else {
                                activity.runOnUiThread {
                                    if (foreground && generation == turn && stamp == sessions.activeStamp()) {
                                        load(false, if (error == null) null else "No se pudo sincronizar. Se muestran los proyectos guardados en este teléfono.")
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    fun manage(p: JSONObject) {
        val listing = current ?: return
        if (!foreground || view != p.optInt("view") || p.optString("handle") != listing.handle) return
        if (listing.stamp != sessions.activeStamp() || listing.session.expiresAt <= System.currentTimeMillis()) {
            load(true); return
        }
        val intent = Intent(activity, AccountCalendarActivity::class.java)
            .putExtra(AccountCalendarActivity.EXTRA_PROJECTS, true)
            .putExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE, listing.session.scope)
            .putExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP, listing.stamp)
        when (p.optString("mode")) {
            "new" -> intent.putExtra(AccountCalendarActivity.EXTRA_NEW_PROJECT, true)
            "edit" -> {
                val id = p.optString("id")
                if (listing.rows.objects().none { it.optString("id") == id }) return
                intent.putExtra(AccountCalendarActivity.EXTRA_PROJECT_ID, id)
            }
            "manage" -> Unit
            else -> return
        }
        activity.startActivity(intent)
    }
}
