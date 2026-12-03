package app.halle.companion

import android.app.Activity
import android.app.AlertDialog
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
    private var projectDialog: AlertDialog? = null
    private var pickerGeneration = 0L
    private var current: Listing? = null
    private data class Listing(val stamp: String, val session: AccountSession, val rows: JSONArray,
                               val supported: Boolean, val handle: String = UUID.randomUUID().toString())
    private val observer = SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == null || key == "active") {
            activity.runOnUiThread {
                clearPicker()
                if (foreground && view != null) load(true)
            }
        }
    }

    init { sessions.observeActive(observer) }

    fun visibility(visible: Boolean) {
        foreground = visible
        if (!visible) { clearPicker(); invalidate(); return }
        if (view != null) load(true)
    }

    fun close() { foreground = false; clearPicker(); invalidate(); view = null; sessions.unobserveActive(observer) }
    fun leave() { invalidate(); view = null }

    fun open(number: Int) {
        require(number > 0)
        view = number
        if (foreground) load(true)
    }

    private fun emit(state: String, listing: Listing? = null, notice: String? = null) {
        val number = view ?: return
        val data = JSONObject().put("view", number).put("state", state)
        listing?.let { data.put("rows", it.rows).put("handle", it.handle).put("supported", it.supported) }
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
                    Listing(stamp, session, calendar.projectSummary(), calendar.features().projectSync)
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

    private fun clearPicker() {
        pickerGeneration++
        projectDialog?.dismiss()
        projectDialog = null
    }

    private fun note(message: String) = deliver(JSONObject().put("message", message))

    /** The device's private project label and the destination account project are independent choices. */
    fun chooseForRecording(id: String, meetings: MobileMeetingStore) {
        if (!foreground || BuildConfig.STAGING) return
        clearPicker()
        val picker = pickerGeneration
        val stamp = sessions.activeStamp()
        if (stamp == null) {
            note("Conecta tu cuenta de Hall-e en Ajustes para elegir un proyecto compartido.")
            return
        }
        io.execute {
            val loaded = runCatching {
                val owner = requireNotNull(sessions.current()) { "Vuelve a conectar tu cuenta en Ajustes." }
                check(meetings.find(id)?.let { it.trashedAtMs == null } == true) { "La grabación ya no está disponible." }
                val calendar = AccountCalendar(activity, owner)
                val rows = assignable(calendar)
                val chosen = calendar.personalTranscriptions.selectedProject(id)
                val shared = calendar.personalTranscriptions.previouslyAuthorized(id)
                RecordingChoice(calendar, rows, chosen, shared)
            }
            activity.runOnUiThread {
                if (!foreground || pickerGeneration != picker || stamp != sessions.activeStamp()) return@runOnUiThread
                val choice = loaded.getOrElse { note(it.message ?: "No se pudo leer la cuenta."); return@runOnUiThread }
                if (choice.calendar.session.expiresAt <= System.currentTimeMillis()) {
                    note("Vuelve a conectar tu cuenta en Ajustes."); return@runOnUiThread
                }
                if (choice.shared) {
                    activity.startActivity(Intent(activity, AccountCalendarActivity::class.java)
                        .putExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE, choice.calendar.session.scope)
                        .putExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP, stamp)
                        .putExtra(AccountCalendarActivity.EXTRA_ACCOUNT_MEETING_ID, personalMeetingID(id)))
                    return@runOnUiThread
                }
                val items = listOf("Sin proyecto de cuenta") + choice.rows.map { it.name }
                val selected = choice.chosen?.let { chosen -> choice.rows.indexOfFirst { it.id == chosen.id } + 1 } ?: 0
                projectDialog = AlertDialog.Builder(activity)
                    .setTitle("Proyecto al compartir la grabación")
                    .setSingleChoiceItems(items.toTypedArray(), selected) { dialog, index ->
                        dialog.dismiss()
                        val project = choice.rows.getOrNull(index - 1)
                        io.execute {
                            val saved = runCatching {
                                check(sessions.current() == choice.calendar.session && stamp == sessions.activeStamp()) { "La cuenta cambió." }
                                check(meetings.find(id)?.let { it.trashedAtMs == null } == true) { "La grabación ya no está disponible." }
                                val selectedProject = project?.let { previous ->
                                    requireNotNull(assignable(choice.calendar).find { it.id == previous.id }) { "El proyecto cambió. Elige de nuevo." }
                                }
                                choice.calendar.personalTranscriptions.selectProject(id, selectedProject)
                            }
                            activity.runOnUiThread {
                                if (foreground && picker == pickerGeneration && sessions.activeStamp() == stamp) {
                                    note(saved.exceptionOrNull()?.message ?: "Proyecto de cuenta guardado para esta grabación.")
                                }
                            }
                        }
                    }.setNegativeButton("Cancelar", null).show()
            }
        }
    }

    private data class RecordingChoice(val calendar: AccountCalendar, val rows: List<AccountProject>,
                                       val chosen: AccountProject?, val shared: Boolean)

    private fun assignable(calendar: AccountCalendar): List<AccountProject> =
        calendar.projectSummary().objects()
            .filterNot { it.optBoolean("archived") || it.optBoolean("pendingDelete") || it.has("problem") }
            .mapNotNull(AccountProject::read)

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
