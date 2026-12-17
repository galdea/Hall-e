package app.halle.companion

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.net.Uri
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.widget.*
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.auth.api.identity.AuthorizationResult
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.LocalDate
import java.time.LocalDateTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors
import java.net.URI

open class AccountCalendarActivity : CalendarAccountAccessActivity() {
    override fun repaintCalendarAccounts() = render()
    internal open fun regularLoginOrigin() = sessions.loginOrigin()
    internal open fun requestAuthMethods(origin: String) = AccountTransport.request(origin, "/auth/methods")
    internal open fun authenticate(origin: String, path: String, body: JSONObject, linked: AccountSession?) =
        AccountTransport.request(origin, path, "POST", linked?.token, body)
    private lateinit var sessions: AccountSessions
    private lateinit var page: LinearLayout
    private lateinit var bar: LinearLayout
    private lateinit var scroll: ScrollView
    private val ui by lazy { OrbitaKit(this) }
    private var screen = ""
    private val auth = Executors.newSingleThreadExecutor()
    private val transcriptExport by lazy { PhoneTranscriptExport(this, sessions, auth, ::message) }
    /** Copiar / Descargar .md / Compartir…, over the shared [TranscriptMarkdown]. */
    private val transcriptActions by lazy { TranscriptMarkdownActions(this) { message(it) } }
    private val timer = Handler(Looper.getMainLooper())
    private var selected: String? = null
    private var selectedTranscript: String? = null
    private var transcriptPage = 0
    private var transcriptQuery = ""
    private var transcriptLimit = 30
    private val transcriptLibrary get() = intent.getBooleanExtra(EXTRA_TRANSCRIPTS, false)
    private val transcriptLoginChanged = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if (key == null || key == "active") runOnUiThread { render() }
    }
    private var day: LocalDate? = null
    private var requestedAccountMeeting: String? = null
    /** The imported recording a record-screen tap asked to read, alongside [requestedAccountMeeting]. */
    private var requestedTranscript: String? = null
    private var projectsOpen = false
    private var projectToOpen: String? = null
    private var promptNewProject = false
    private var promptNewMeeting = false
    private var dayWasSelected = false
    private var offerCalendarFor: String? = null
    private var legacyNotesStamp: String? = null
    private var status = ""
    private var syncing = false
    private var signing = false
    private var authGeneration = 0
    private var methodsOrigin: String? = null
    private var methods: LoginMethods? = null
    private var methodsFailed = false
    private var linkedAuthStatus = ""
    private var deleting = false
    private var sharing = false
    private var active = false
    private var calendarProtectionSession: AccountSession? = null
    private var calendarProtectionSnapshot: JSONObject? = null
    private var calendarProtectionUnavailable = false
    private var calendarProtectionLoading = false
    private var calendarProtectionProblem = false
    private var calendarProtectionManaging = false
    private var calendarProtectionGeneration = 0
    private val transcriptLoads = mutableMapOf<String, TranscriptLoad>()
    /** Photos are their own thread: a page of fifty thumbnails must not queue behind a sign-in. */
    private val gallery = Executors.newSingleThreadExecutor()
    private val meetingPhotoActions by lazy {
        MeetingPhotoActions(this, sessions, gallery, ::message,
            changed = { if (!isFinishing && !isDestroyed) changed() })
    }
    private val photoLoads = mutableMapOf<String, PhotoLoad>()
    /** Deleted from the account, hidden until the pull that drops the row arrives. */
    private val photosRemoved = mutableSetOf<String>()
    private var photoViewer: AlertDialog? = null
    private val repaintPhotos = Runnable { if (!isFinishing && !isDestroyed) render() }
    /** Where the open meeting's photo strip was left, so a sync tick does not scroll it back. */
    private var photoScroll = 0
    private var photoScrollFor: String? = null
    /** The account whose photos are in [photoLoads] and in the view cache right now. Starts unset
     *  (never equal to a scope or to signed-out) so the first render always sweeps what a previous
     *  run of the app left behind. */
    private var photoCacheScope: Any? = UNSET_PHOTO_SCOPE
    private var player: android.media.MediaPlayer? = null
    @Volatile private var playbackGeneration = 0
    private var consent: (() -> Unit)? = null
    private var micAskedBefore = false
    private var legacyPreviewDialog: AlertDialog? = null
    private val projectDialogs = mutableMapOf<AlertDialog, AccountSession>()
    private data class GmailPending(val helper: GmailProjectSuggestions, val email: String, val remember: Boolean,
        val name: String, val valid: () -> Boolean, val deliver: (List<GmailProjectSuggestions.Person>) -> Unit)
    private var gmailPending: GmailPending? = null
    private var afterCalendarLink: (() -> Unit)? = null
    override fun projectCalendarConnected() {
        val next = afterCalendarLink
        afterCalendarLink = null
        next?.invoke()
    }

    private fun gmailAccepted(pending: GmailPending, result: AuthorizationResult) {
        if (gmailPending !== pending) return
        if (!pending.valid()) { gmailPending = null; return }
        val token = runCatching { pending.helper.accept(pending.email, result, pending.remember) }.getOrNull()
        if (token == null) { gmailPending = null; message("No se pudo conectar Gmail."); return }
        auth.execute {
            val found = runCatching { pending.helper.search(pending.email, token, pending.name, pending.valid) }
            runOnUiThread {
                if (gmailPending !== pending) return@runOnUiThread
                gmailPending = null
                if (!pending.valid()) return@runOnUiThread
                found.onSuccess(pending.deliver).onFailure { message("No se pudieron buscar sugerencias en Gmail.") }
            }
        }
    }

    private fun startGmailSuggestions(cal: AccountCalendar, name: String, validDialog: () -> Boolean,
                                      deliver: (List<GmailProjectSuggestions.Person>) -> Unit) {
        if (gmailPending != null || !validDialog()) return
        val helper = GmailProjectSuggestions(this, cal.session.scope)
        val emails = helper.emails()
        if (emails.isEmpty()) {
            OrbitaDialogBuilder(this, ui).setTitle("Conecta tu cuenta de Google")
                .setMessage("Primero vincula tu calendario a Imba. Después podrás elegir si quieres usar Gmail para sugerir personas.")
                .setNegativeButton("Cancelar", null)
                .setPositiveButton("Conectar calendario") { _, _ ->
                    if (validDialog() && sessions.current() == cal.session) {
                        afterCalendarLink = {
                            if (validDialog() && sessions.current() == cal.session && helper.emails().isNotEmpty()) {
                                startGmailSuggestions(cal, name, validDialog, deliver)
                            }
                        }
                        connectCalendarForProject(cal.session)
                    }
                }.show()
            return
        }
        val stamp = sessions.activeStamp() ?: return
        val generation = helper.generation()
        val valid = { !isFinishing && !isDestroyed && validDialog() && sessions.activeStamp() == stamp &&
            sessions.current() == cal.session && helper.generation() == generation }
        fun choose(email: String) {
            if (!valid()) return
            val remember = CheckBox(this).apply {
                text = "Sugerir personas en los próximos proyectos"
                isChecked = true
                setTextColor(OrbitaColors.TEXT)
                minHeight = ui.dp(48)
            }
            OrbitaDialogBuilder(this, ui).setTitle("Buscar sugerencias en Gmail")
                .setMessage("En $email revisaremos el asunto, el remitente y los destinatarios de hasta 25 correos recientes. No leemos el contenido ni los adjuntos.")
                .setView(remember).setNegativeButton("Cancelar", null)
                .setPositiveButton("Continuar") { _, _ ->
                    if (!valid() || gmailPending != null) return@setPositiveButton
                    val pending = GmailPending(helper, email, remember.isChecked, name, valid, deliver)
                    gmailPending = pending
                    runCatching { Identity.getAuthorizationClient(this).authorize(helper.request(email)) }
                        .onSuccess { task -> task.addOnSuccessListener { result ->
                            if (gmailPending !== pending) return@addOnSuccessListener
                            if (!valid()) { gmailPending = null; return@addOnSuccessListener }
                            if (result.hasResolution()) runCatching {
                                startIntentSenderForResult(requireNotNull(result.pendingIntent).intentSender, GMAIL_CONSENT, null, 0, 0, 0)
                            }.onFailure { gmailPending = null; message("No se pudo conectar Gmail.") }
                            else gmailAccepted(pending, result)
                        }.addOnFailureListener {
                            if (gmailPending === pending) { gmailPending = null; if (valid()) message("No se pudo conectar Gmail.") }
                        } }.onFailure { gmailPending = null; message("No se pudo conectar Gmail.") }
                }.apply {
                    if (helper.remembered(email)) setNeutralButton("Desactivar") { _, _ ->
                        if (valid()) { helper.forget(email); deliver(emptyList()) }
                    }
                }.show()
        }
        if (emails.size == 1) choose(emails.single())
        else OrbitaDialogBuilder(this, ui).setTitle("Elegir cuenta de Gmail")
            .setItems(emails.toTypedArray()) { _, index -> choose(emails[index]) }
            .setNegativeButton("Cancelar", null).show()
    }

    private fun rememberedGmailSuggestions(cal: AccountCalendar, name: String, validDialog: () -> Boolean,
                                            deliver: (List<GmailProjectSuggestions.Person>) -> Unit) {
        val helper = GmailProjectSuggestions(this, cal.session.scope)
        val emails = helper.emails().filter(helper::remembered)
        if (emails.isEmpty() || !validDialog()) return
        val stamp = sessions.activeStamp() ?: return
        val generation = helper.generation()
        val valid = { !isFinishing && !isDestroyed && validDialog() && sessions.activeStamp() == stamp &&
            sessions.current() == cal.session && helper.generation() == generation }
        auth.execute {
            val results = mutableListOf<GmailProjectSuggestions.Person>()
            for (email in emails) {
                if (!valid() || !helper.remembered(email)) break
                runCatching {
                    val token = helper.silentToken(email) ?: return@runCatching
                    if (valid() && helper.remembered(email)) results += helper.search(email, token, name) { valid() && helper.remembered(email) }
                }
            }
            runOnUiThread { if (valid() && emails.all(helper::remembered)) deliver(results) }
        }
    }
    private fun AlertDialog.Builder.showFor(cal: AccountCalendar) {
        if (sessions.current() != cal.session) return
        val dialog = create()
        projectDialogs[dialog] = cal.session
        dialog.setOnDismissListener { projectDialogs.remove(dialog) }
        dialog.show()
    }
    private val tick = object : Runnable {
        override fun run() {
            if (!active) return
            val session = sessions.current()
            if (transcriptLibrary && session == null) { render(); return }
            if (session != null && sessions.browserPending() == null) sync()
            val fast = session != null && runCatching { AccountCalendar(this@AccountCalendarActivity, session).hasPendingCloudTranscription() }.getOrDefault(false)
            timer.postDelayed(this, if (fast) 5000 else 12000)
        }
    }

    override fun onCreate(state: Bundle?) {
        // Grafito adaptable: OrbitaTheme (values/ claro, values-night/ oscuro) and the matching native palette.
        setTheme(R.style.OrbitaTheme)
        OrbitaColors.adopt(this)
        super.onCreate(state)
        window.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        sessions = accountSessions()
        transcriptExport.restore(state)
        transcriptActions.restore(state)
        meetingPhotoActions.restore(state)
        selected = state?.getString("meeting")
        selectedTranscript = state?.getString("transcript")
        transcriptPage = state?.getInt("transcriptPage") ?: 0
        transcriptQuery = state?.getString("transcriptQuery").orEmpty()
        transcriptLimit = state?.getInt("transcriptLimit", 30) ?: 30
        offerCalendarFor = state?.getString("offerCalendarFor")
        legacyNotesStamp = state?.getString("legacyNotesStamp")
        requestedAccountMeeting = if (state == null) intent.getStringExtra(EXTRA_ACCOUNT_MEETING_ID)?.takeIf {
            intent.hasExtra(EXTRA_PROJECT_SCOPE) && intent.hasExtra(EXTRA_PROJECT_STAMP)
        } else state.getString(EXTRA_ACCOUNT_MEETING_ID)
        requestedTranscript = if (state == null) intent.getStringExtra(EXTRA_TRANSCRIPT_RECORDING)?.takeIf {
            requestedAccountMeeting != null
        } else state.getString(EXTRA_TRANSCRIPT_RECORDING)
        projectsOpen = state?.getBoolean(EXTRA_PROJECTS) ?: intent.getBooleanExtra(EXTRA_PROJECTS, false)
        projectToOpen = if (state == null) intent.getStringExtra(EXTRA_PROJECT_ID) else state.getString(EXTRA_PROJECT_ID)
        promptNewProject = state?.getBoolean(EXTRA_NEW_PROJECT) ?: intent.getBooleanExtra(EXTRA_NEW_PROJECT, false)
        val dayString = if (state == null) intent.getStringExtra(EXTRA_DAY) else state.getString("day")
        day = dayString?.let { runCatching { LocalDate.parse(it) }.getOrNull() }
        promptNewMeeting = state?.getBoolean(EXTRA_NEW_MEETING) ?: intent.getBooleanExtra(EXTRA_NEW_MEETING, false)
        dayWasSelected = state?.getBoolean(EXTRA_SELECTED_DAY) ?: intent.getBooleanExtra(EXTRA_SELECTED_DAY, false)
        AccountSyncJob.periodic(this, sessions.current() != null)
        buildFrame()
        if (transcriptLibrary) {
            sessions.observeActive(transcriptLoginChanged)
            if (android.os.Build.VERSION.SDK_INT >= 33) {
                onBackInvokedDispatcher.registerOnBackInvokedCallback(android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT) {
                    if (selectedTranscript == null) finish() else closeTranscript()
                }
            }
        }
    }
    override fun onResume() {
        super.onResume(); active = true; PhoneRecognition.enter(this); forgetFailedMethods(); spendBrowserReturn(); render()
        if (intent.getBooleanExtra(EXTRA_MANAGE_ACCOUNT, false) && offerCalendarFor == null) {
            sessions.current()?.let { refreshCalendarProtection(it, force = true) }
        }
        timer.post(tick)
    }
    override fun onPause() { photoViewer?.dismiss(); photoViewer = null
        legacyPreviewDialog?.dismiss(); PhoneRecognition.leave(this); playbackGeneration++; player?.release(); player = null; active = false; timer.removeCallbacks(tick); timer.removeCallbacks(repaintPhotos); super.onPause() }
    override fun onDestroy() {
        if (transcriptLibrary) sessions.unobserveActive(transcriptLoginChanged)
        auth.shutdownNow(); gallery.shutdownNow(); super.onDestroy()
    }
    override fun onSaveInstanceState(out: Bundle) {
        super.onSaveInstanceState(out)
        transcriptExport.save(out)
        transcriptActions.save(out)
        meetingPhotoActions.save(out)
        out.putBoolean(EXTRA_NEW_MEETING, promptNewMeeting)
        out.putString("meeting", selected)
        out.putString("transcript", selectedTranscript)
        out.putInt("transcriptPage", transcriptPage)
        out.putString("transcriptQuery", transcriptQuery)
        out.putInt("transcriptLimit", transcriptLimit)
        out.putString("offerCalendarFor", offerCalendarFor)
        out.putString("legacyNotesStamp", legacyNotesStamp)
        out.putString(EXTRA_ACCOUNT_MEETING_ID, requestedAccountMeeting)
        out.putString(EXTRA_TRANSCRIPT_RECORDING, requestedTranscript)
        out.putBoolean(EXTRA_PROJECTS, projectsOpen)
        out.putString(EXTRA_PROJECT_ID, projectToOpen)
        out.putBoolean(EXTRA_NEW_PROJECT, promptNewProject)
        out.putString("day", day?.toString())
        out.putBoolean(EXTRA_SELECTED_DAY, dayWasSelected)
    }

    /** Fixed top bar over a scrolling page; the root takes the system-bar and cutout insets (edge-to-edge). */
    private fun buildFrame() {
        bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL
            setPadding(ui.dp(12), ui.dp(6), ui.dp(16), ui.dp(4))
            setBackgroundColor(OrbitaColors.BG)
        }
        page = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; setPadding(ui.dp(24), ui.dp(4), ui.dp(24), ui.dp(40)) }
        scroll = ScrollView(this).apply {
            isFillViewport = true; overScrollMode = View.OVER_SCROLL_IF_CONTENT_SCROLLS
            addView(page)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f)
        }
        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(OrbitaColors.BG)
            addView(bar); addView(scroll)
            setOnApplyWindowInsetsListener { view, insets ->
                val bars = insets.getInsets(android.view.WindowInsets.Type.systemBars() or
                    android.view.WindowInsets.Type.displayCutout())
                view.setPadding(bars.left, bars.top, bars.right, bars.bottom); insets
            }
        }
        setContentView(root)
        applyOrbitaWindow()
    }

    /** Top bar: back to Orbita (or to the agenda from a meeting) and the mint chest lens. */
    private fun topBar(inMeeting: Boolean) {
        bar.removeAllViews()
        bar.addView(if (inMeeting && transcriptLibrary) ui.button(OrbitaButton.TEXT, "← Transcripciones", "Volver a las transcripciones") { closeTranscript() }
            else if (inMeeting) ui.button(OrbitaButton.TEXT, "← Agenda", "Volver a la agenda") { selected = null; render() }
            else ui.button(OrbitaButton.TEXT, "← Volver", "Volver a Imba Context") { finish() })
        bar.addView(View(this).apply { layoutParams = LinearLayout.LayoutParams(0, 1, 1f) })
        bar.addView(ui.chestLens())
    }

    /** Keeps the scroll position while the same screen re-renders (sync runs every few seconds). */
    private fun settle(key: String, previousScroll: Int) {
        val keep = key == screen
        screen = key
        scroll.post { scroll.scrollTo(0, if (keep) previousScroll else 0) }
    }

    private fun add(view: View, into: LinearLayout = page) { into.addView(view) }
    private fun action(kind: OrbitaButton, label: String, into: LinearLayout = page, description: String? = null, block: () -> Unit) {
        into.addView(ui.button(kind, label, description) { safely(block) })
    }
    private fun safely(block: () -> Unit) {
        try { block() } catch (_: IllegalArgumentException) { message("Revisa la dirección del servidor, el título y las fechas.") }
        catch (_: IllegalStateException) { message("No se pudo guardar este cambio. Revisa el espacio disponible y los cambios pendientes.") }
    }
    private fun message(value: String) { Toast.makeText(this, value, Toast.LENGTH_LONG).show() }
    private fun input(hintText: String, value: String = "") = ui.input(hintText, value)
    private fun dialog(danger: Boolean = false): AlertDialog.Builder = OrbitaDialogBuilder(this, ui, danger)

    private fun usesStagingMailbox(origin: String): Boolean = BuildConfig.STAGING && BuildConfig.ACCOUNT_ORIGIN.isNotEmpty() &&
        runCatching { accountOrigin(origin) }.getOrNull() == BuildConfig.ACCOUNT_ORIGIN

    private fun loginOrigin() = if (BuildConfig.STAGING) runCatching { accountOrigin(sessions.lastOrigin) }.getOrNull()
        else regularLoginOrigin()

    /** Null while the probe is in flight and after it failed; [methodsFailed] tells those two apart. */
    private fun availableMethods(origin: String): LoginMethods? {
        if (methodsOrigin == origin) return methods
        methodsOrigin = origin
        methods = null
        methodsFailed = false
        auth.execute {
            val available = try {
                val reply = requestAuthMethods(origin)
                // A service that predates Microsoft sign-in simply omits the field.
                LoginMethods(email = reply.getBoolean("email"), google = reply.getBoolean("google"),
                    microsoft = reply.optBoolean("microsoft"))
            } catch (e: AccountHttpError) {
                if (e.status == 404) LoginMethods(true, true) else null
            } catch (_: java.io.IOException) {
                LoginMethods(true, true)
            } catch (_: org.json.JSONException) {
                null
            }
            runOnUiThread {
                if (isDestroyed || isFinishing || methodsOrigin != origin) return@runOnUiThread
                // A service that could not answer is not a service without sign-in: never cache that as "no methods".
                methodsFailed = available == null
                methods = available?.let {
                    val browser = !usesStagingMailbox(origin)
                    it.copy(google = it.google && browser, microsoft = it.microsoft && browser)
                }
                render()
            }
        }
        return null
    }

    /** Drops a failed probe so the next render asks again; an in-flight or successful one is left alone. */
    private fun forgetFailedMethods() {
        if (!methodsFailed) return
        methodsFailed = false
        methodsOrigin = null
        methods = null
    }

    private fun render() {
        if (isFinishing || isDestroyed) return
        val session = sessions.current()
        if (calendarProtectionSession != session) {
            calendarProtectionSession = session
            calendarProtectionSnapshot = null
            calendarProtectionUnavailable = false
            calendarProtectionLoading = false
            calendarProtectionProblem = false
            calendarProtectionManaging = false
            calendarProtectionGeneration++
        }
        projectDialogs.filterValues { it != session }.keys.toList().forEach { it.dismiss() }
        // Signing out, or signing in as somebody else without leaving the screen: one account's
        // photographed notes are never left in the cache while another account is on screen.
        if (photoCacheScope === UNSET_PHOTO_SCOPE || photoCacheScope != session?.scope) {
            photoCacheScope = session?.scope
            photoLoads.clear()
            photosRemoved.clear()
            photoScrollFor = null
            photoViewer?.dismiss()
            sweepPhotoViews(session?.scope)
        }
        val previousScroll = scroll.scrollY
        page.removeAllViews()
        if (transcriptLibrary && (session == null || intent.getStringExtra(EXTRA_PROJECT_SCOPE) != session.scope ||
                intent.getStringExtra(EXTRA_PROJECT_STAMP) == null || intent.getStringExtra(EXTRA_PROJECT_STAMP) != sessions.activeStamp())) {
            transcriptLoads.clear()
            finish()
            return
        }
        if (session == null) {
            detachCalendarAccounts()
            selected = null
            topBar(false)
            add(ui.eyebrow("Cuentas"))
            add(ui.title("Entra a Imba Context"))
            if (status.isNotBlank()) add(ui.message(status))
            sessions.stored()?.let { expired ->
                add(ui.muted("La sesión de Imba Context de este teléfono caducó. Puedes cerrarla o volver a entrar."))
                signOutButton(expired)
            }
            googlePending()
            val origin = loginOrigin()
            if (origin == null) {
                add(ui.muted("Actualiza Imba Context para iniciar sesión. Los datos que ya guardaste permanecen en este teléfono.", 15f))
            } else {
                val available = availableMethods(origin)
                add(ui.muted("Usa la misma cuenta de Imba Context que en tu computador.", 15f))
                add(ui.muted("Puedes ver tus proyectos, reuniones y transcripciones. En el piloto, la sincronización deja el audio en este teléfono.", 14f))
                if (available == null && methodsFailed) {
                    add(ui.muted("No pudimos comprobar las formas de iniciar sesión. Revisa tu conexión."))
                    action(OrbitaButton.SECONDARY, "Reintentar") { forgetFailedMethods(); render() }
                } else if (available == null) add(ui.muted("Comprobando las formas de iniciar sesión…"))
                else {
                    // The provider's own account picker comes first: no address to type, no code to
                    // copy. The email code keeps its place behind a quiet link.
                    val offered = available.offered()
                    for (method in offered) {
                        val label = if (method == AuthMethod.EMAIL) available.emailLabel() else method.signInLabel
                        action(if (method == AuthMethod.EMAIL && available.hasProvider()) OrbitaButton.TEXT
                            else OrbitaButton.PRIMARY, label) { beginAuth(method, null) }
                    }
                    if (offered.isEmpty()) add(ui.muted("El inicio de sesión no está disponible por ahora. Vuelve más tarde."))
                }
            }
            if (BuildConfig.STAGING) {
                action(OrbitaButton.TEXT, "Cambiar servidor de cuenta…") {
                    val server = input("Servidor de cuenta HTTPS", sessions.lastOrigin)
                    dialog().setTitle("Servidor de cuenta").setView(ui.fields(ui.field("Dirección HTTPS", server)))
                        .setNegativeButton("Cancelar", null).setPositiveButton("Guardar") { _, _ -> safely {
                            sessions.lastOrigin = accountOrigin(server.text.toString()); render()
                        } }.show()
                }
            }
            settle("signin", previousScroll)
            return
        }
        val onboarding = offerCalendarFor != null && offerCalendarFor == sessions.activeStamp()
        if (onboarding || intent.getBooleanExtra(EXTRA_MANAGE_ACCOUNT, false)) {
            bindCalendarAccounts(session)
            if (isFinishing) return
            topBar(false)
            add(ui.title(if (onboarding) "Conecta tus calendarios" else "Cuentas"))
            add(ui.heading("Cuenta de Imba Context"))
            add(ui.muted(session.email ?: "Sesión iniciada en Imba Context"))
            if (linkedAuthStatus.isNotBlank()) add(ui.message(linkedAuthStatus))
            if (BuildConfig.STAGING) add(ui.muted(session.origin))
            googlePending()
            addCalendarAccounts(page, onboarding)
            if (onboarding) {
                action(OrbitaButton.PRIMARY, "Continuar a Imba Context") {
                    if (changingCalendarAccess || sessions.current() != session) return@action
                    offerCalendarFor = null
                    if (intent.getBooleanExtra(EXTRA_MANAGE_ACCOUNT, false)) finish() else render()
                }
                page.getChildAt(page.childCount - 1).isEnabled = !changingCalendarAccess
                settle("setup:" + session.scope, previousScroll)
                return
            }
            calendarProtectionSection(session)
            localCalendarProtectionSection(session)
            if (!usesStagingMailbox(session.origin)) {
                val supported = availableMethods(session.origin)
                val choices = supported?.offered().orEmpty()
                if (choices.isNotEmpty()) {
                    action(OrbitaButton.TEXT, "Vincular otro método de inicio…") {
                        dialog().setTitle("Vincular a esta cuenta de Imba Context")
                            .setItems(choices.map { it.linkLabel }.toTypedArray()) { _, i ->
                                if (sessions.current() == session) beginAuth(choices[i], session)
                            }.show()
                    }
                }
            }
            if (LocalStore(this, session.scope).canImportLegacyMetadata()) {
                action(OrbitaButton.SECONDARY, "Recuperar notas y etiquetas anteriores de este teléfono…") {
                    val account = session.email ?: "la cuenta abierta en Imba Context"
                    dialog().setTitle("¿Recuperar tus notas y etiquetas locales?")
                        .setMessage("Si tú las guardaste antes de usar cuentas en este teléfono, puedes copiarlas a $account. Android te pedirá confirmar el desbloqueo. Las copias originales se conservarán.")
                        .setNegativeButton("Cancelar", null)
                        .setPositiveButton("Continuar") { _, _ ->
                            if (sessions.current() != session) return@setPositiveButton
                            val keyguard = getSystemService(android.app.KeyguardManager::class.java)
                            @Suppress("DEPRECATION")
                            val challenge = keyguard?.createConfirmDeviceCredentialIntent("Recuperar notas de Imba Context", "Confirma el desbloqueo del teléfono.")
                            if (challenge == null) message("Configura un bloqueo de pantalla en Android para recuperar estas notas.")
                            else {
                                legacyNotesStamp = sessions.activeStamp()
                                runCatching { startActivityForResult(challenge, IMPORT_LEGACY_NOTES) }.onFailure {
                                    legacyNotesStamp = null
                                    message("Android no pudo confirmar el desbloqueo. Vuelve a intentarlo.")
                                }
                            }
                        }.show()
                }
            }
            signOutButton(session)
            val cal = AccountCalendar(this, session)
            if (cal.features().accountDeletion) action(OrbitaButton.DANGER_QUIET, "Eliminar cuenta…") { confirmAccountDeletion(cal) }
            settle("accounts:" + session.scope, previousScroll)
            return
        }
        val cal = AccountCalendar(this, session)
        if (intent.getStringExtra(EXTRA_PROJECT_SCOPE)?.let { it != session.scope } == true ||
            intent.getStringExtra(EXTRA_PROJECT_STAMP)?.let { it != sessions.activeStamp() } == true) {
            selected = null
            requestedAccountMeeting = null
            requestedTranscript = null
            projectToOpen = null
            promptNewMeeting = false
            promptNewProject = false
        }
        if (transcriptLibrary) {
            showTranscripts(cal, previousScroll)
            return
        }
        if (projectsOpen) {
            topBar(false)
            showAccountProjects(cal)
            settle("projects:" + session.scope, previousScroll)
            return
        }
        cal.media.recoverInterrupted()
        val rows = cal.visible()
        val wantedMeeting = selected ?: requestedAccountMeeting
        val meeting = rows.firstOrNull { it.getString("id") == wantedMeeting }
        if (meeting != null) {
            selected = meeting.getString("id")
            requestedAccountMeeting = null
            topBar(true)
            if (status.isNotBlank()) add(ui.message(status).apply { layoutParams = ui.params(top = 8) })
            googlePending()
            showMeeting(cal, meeting)
            settle("meeting:" + meeting.getString("id"), previousScroll)
            return
        }
        selected = null
        topBar(false)
        add(ui.eyebrow("Agenda privada"))
        add(ui.title("Tu agenda"))
        (if (BuildConfig.STAGING) session.origin else session.email)?.let {
            add(ui.text(it, 12f, OrbitaColors.MUTED, ui.mono, 18f))
        }
        if (status.isNotBlank()) add(ui.message(status).apply { layoutParams = ui.params(top = 12) })
        googlePending()
        action(OrbitaButton.PRIMARY, "+ Nueva reunión") { edit(cal, null) }
        action(OrbitaButton.SECONDARY, "Sincronizar ahora") { sync() }
        if (cal.features().isSharedProjectsActive(LocalStore(this, cal.session.scope).localSharedProjectsPreview)) {
            action(OrbitaButton.SECONDARY, "Revisar invitaciones de proyecto") { pendingProjectInvitationsDialog(cal) }
            action(OrbitaButton.SECONDARY, "Proyectos compartidos conmigo") { sharedProjectsWithMeDialog(cal) }
        }
        val problems = cal.mutationIds().mapNotNull { id -> cal.pending(id)?.takeIf { it.has("problem") }?.let { id to it } }
        if (problems.isNotEmpty()) {
            add(ui.heading("Cambios por revisar"))
            for ((id, pending) in problems) {
                val card = ui.card()
                add(ui.text(pending.getString("title").ifBlank { "Reunión sin título" }, 16f, face = ui.medium, lineSp = 22f), card)
                add(ui.muted(if (pending.optString("problem") == "schedule_conflict") "Ese horario ya está ocupado." else "Este cambio necesita tu atención."), card)
                action(OrbitaButton.SECONDARY, "Resolver cambio", card, "Resolver cambio de " + pending.getString("title")) { resolve(cal, id) }
                add(card)
            }
        }
        if (promptNewMeeting) {
            promptNewMeeting = false
            edit(cal, null)
        }
        val chosenDay = day
        val today = LocalDate.now()
        val displayed = if (chosenDay == null) rows else {
            val zone = ZoneId.systemDefault()
            val begin = chosenDay.atStartOfDay(zone).toInstant()
            val end = chosenDay.plusDays(1).atStartOfDay(zone).toInstant()
            rows.filter { Instant.parse(it.getString("startAt")) < end && Instant.parse(it.getString("endAt")) > begin }
        }
        add(LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL
            layoutParams = ui.params(top = 24)
            addView(ui.heading(chosenDay?.let { AgendaCopy.dayLabel(it, today) } ?: "Todas las fechas").apply {
                layoutParams = LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            })
            addView(ui.button(OrbitaButton.TEXT, if (chosenDay == null) "Elegir fecha" else "Cambiar fecha") { safely {
                val date = day ?: LocalDate.now()
                android.app.DatePickerDialog(this@AccountCalendarActivity, { _, y, month, d ->
                    day = LocalDate.of(y, month + 1, d)
                    dayWasSelected = true
                    render()
                },
                    date.year, date.monthValue-1, date.dayOfMonth).apply { setOnShowListener { ui.styleDialog(this) } }.show()
            } }.apply { layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT) })
        })
        if (chosenDay != null) action(OrbitaButton.TEXT, "Ver todas las fechas") {
            day = null
            dayWasSelected = false
            render()
        }
        add(View(this).apply {
            setBackgroundColor(OrbitaColors.LINE)
            layoutParams = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, maxOf(1, ui.dp(1))).apply { topMargin = ui.dp(8) }
        })
        if (dayWasSelected && chosenDay != null) {
            action(OrbitaButton.SECONDARY, "Nuevo evento de Google") {
                startActivity(GoogleEventActivity.intent(this, chosenDay))
            }
        }
        val zone = ZoneId.systemDefault()
        for (row in displayed) {
            val start = Instant.parse(row.getString("startAt")).atZone(zone)
            val title = row.optString("title").ifBlank { "Reunión eliminada" }
            val project = AccountProject.read(row.optJSONObject("project"))?.name ?: "Sin proyecto"
            add(ui.row(AgendaCopy.rowDate(start), AgendaCopy.rowTime(start), title, project, null,
                "$title, ${AgendaCopy.dayLabel(start.toLocalDate(), today)}, ${AgendaCopy.rowTime(start)}, $project") { safely {
                selected = row.getString("id"); render()
            } })
        }
        if (displayed.isEmpty()) add(ui.muted("No hay reuniones en estas fechas. Tu agenda tiene espacio.", 13f)
            .apply { setPadding(0, ui.dp(18), 0, ui.dp(18)) })
        val orphans = cal.orphanedRecordings()
        if (orphans.isNotEmpty()) {
            add(ui.heading("Grabaciones de reuniones eliminadas"))
            add(ui.muted("Estas copias siguen en tu teléfono."))
            for (orphan in orphans) {
                val card = ui.card()
                add(ui.text(orphan.title, 16f, face = ui.medium, lineSp = 22f), card)
                add(ui.muted(AgendaCopy.phoneStatus(orphan.status)), card)
                cal.media.completedAudio(orphan.id)?.let { file ->
                    action(OrbitaButton.SECONDARY, "Escuchar copia del teléfono", card, "Escuchar copia del teléfono de " + orphan.title) {
                        playLocalFile(cal, file)
                    }
                }
                action(OrbitaButton.DANGER_QUIET, "Eliminar copia del teléfono…", card, "Eliminar copia del teléfono de " + orphan.title) {
                    dialog(danger = true).setTitle("¿Eliminar la copia del teléfono?")
                        .setMessage("Esta reunión se eliminó de tu cuenta. Al eliminarla se borra el archivo de audio de este teléfono.")
                        .setNegativeButton("Cancelar", null)
                        .setPositiveButton("Eliminar") { _, _ -> cal.deleteOrphanedRecording(orphan.id); render() }
                        .showFor(cal)
                }
                add(card)
            }
        }
        add(ui.heading("Cuenta"))
        action(OrbitaButton.SECONDARY, "Proyectos de la cuenta") { projectsOpen = true; render() }
        action(OrbitaButton.SECONDARY, "Copiar una reunión local…") { importMeeting(cal) }
        if (!BuildConfig.STAGING) action(OrbitaButton.SECONDARY, "Importar una grabación anterior de este teléfono…") {
            importPhoneRecording(cal)
        }
        action(OrbitaButton.TEXT, "Cuentas") { startActivity(accountsIntent(this)) }
        settle("list", previousScroll)
    }

    private fun signOutButton(session: AccountSession) {
        action(OrbitaButton.SECONDARY, "Cerrar sesión de Imba Context") {
            val recording = MobileMeetingStore(this, session.scope).activeRecording()
                ?: MobileMeetingStore(this, personalOwnerScope = session.scope).activeRecording()
            val detail = "Las reuniones, grabaciones y cambios pendientes se conservan para esta cuenta. " +
                "Vuelve a entrar con la misma cuenta para acceder a sus calendarios."
            dialog().setTitle("¿Cerrar sesión de Imba Context en este teléfono?")
                .setMessage(if (recording == null) detail else "La grabación en curso se guardará al cerrar sesión. " + detail)
                .setNegativeButton("Cancelar", null)
                .setPositiveButton("Cerrar sesión") { _, _ -> safely {
                    val cleared = sessions.logout(session, true)
                    if (cleared) {
                        val cacheCleared = runCatching { LinkedGoogleCalendars(this, session.scope).clearAgenda() }.isSuccess
                        authGeneration++
                        signing = false
                        player?.release()
                        player = null
                        recording?.let { MeetingRecordingService.requestStop(this, it.id, "user") }
                        AccountSyncJob.periodic(this, false)
                        selected = null
                        status = if (cacheCleared) "Sesión de Imba Context cerrada en este teléfono."
                            else "Sesión cerrada. No se pudo borrar toda la agenda guardada en este teléfono."
                    }
                    // Always schedule sync after explicit sign-out so any queued server-side revocation runs even after a racing 401.
                    AccountSyncJob.schedule(this)
                    render()
                } }.show()
        }
    }

    /** Small entry to the account service's own, server-managed calendar protection settings. */
    private fun calendarText(es: String, en: String) = if (Locale.getDefault().language == "es") es else en

    /** Local fallback for calendars that Android already syncs. Unlike cloud protection this only
     *  runs while this phone's Imba app is awake, and it never creates or declines invitations. */
    private fun localCalendarProtectionSection(session: AccountSession) {
        if (sessions.current() != session) return
        val bridge = LocalCalendarProtection(this, session.scope)
        bridge.cloudActive = calendarProtectionSnapshot?.optString("mode")?.let { it != "off" } ?: bridge.cloudActive
        if (calendarProtectionUnavailable) bridge.cloudActive = false
        if (bridge.cloudActive) {
            if (bridge.enabled) auth.execute { runCatching { bridge.disableAndRemoveOwned() } }
            return
        }
        val card = ui.card()
        add(ui.heading(calendarText("Protección en este teléfono", "Protection on this phone")), card)
        add(ui.muted(calendarText(
            "Crea bloques privados «Ocupado» en calendarios que ya estén sincronizados con Android. Solo funciona en un dispositivo cuando Imba se abre; Outlook debe estar sincronizado en los ajustes del teléfono. No envía ni rechaza invitaciones.",
            "Adds private ‘Busy’ blocks to calendars already synced with Android. It runs on one device when Imba is opened; Outlook must be syncing in Android settings. It never sends or declines invitations.")), card)
        val chosen = bridge.selectedIds
        val active = bridge.enabled && chosen.size >= 2
        add(ui.muted(if (active) calendarText("Activa en este teléfono · ${chosen.size} calendarios", "On on this phone · ${chosen.size} calendars")
            else calendarText("Desactivada", "Off")), card)
        action(OrbitaButton.SECONDARY, calendarText("Elegir calendarios", "Choose calendars"), card) {
            if (sessions.current() != session) return@action
            if (!bridge.hasReadWritePermission()) {
                requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR, Manifest.permission.WRITE_CALENDAR), LOCAL_CALENDAR_PERMISSION)
            } else showLocalCalendarChooser(session)
        }
        action(if (active) OrbitaButton.TEXT else OrbitaButton.PRIMARY,
            if (active) calendarText("Desactivar y quitar mis bloques", "Turn off and remove my blocks") else calendarText("Activar en este teléfono", "Turn on for this phone"), card) {
            if (sessions.current() != session) return@action
            if (active) {
                bridge.disableAndRemoveOwned()
                render()
            } else if (!bridge.hasReadWritePermission()) {
                requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR, Manifest.permission.WRITE_CALENDAR), LOCAL_CALENDAR_PERMISSION)
            } else if (chosen.size < 2) showLocalCalendarChooser(session)
            else {
                bridge.enabled = true
                auth.execute { runCatching { bridge.synchronize() } }
                render()
            }
        }
        add(card)
    }

    private fun showLocalCalendarChooser(session: AccountSession) {
        val bridge = LocalCalendarProtection(this, session.scope)
        val options = runCatching { bridge.choices() }.getOrElse {
            message(calendarText("No se pudo leer la lista de calendarios.", "Could not read the calendar list.")); return
        }
        if (options.size < 2) {
            message(calendarText("Android necesita al menos dos calendarios Google u Outlook con permiso de escritura. Primero actívalos en Ajustes del teléfono.",
                "Android needs at least two writable Google or Outlook calendars. Turn them on in the phone settings first.")); return
        }
        val selected = bridge.selectedIds.toMutableSet()
        val labels = options.map { "${it.provider} · ${it.name} (${it.account})" }.toTypedArray()
        val checked = BooleanArray(options.size) { options[it].id in selected }
        AlertDialog.Builder(this).setTitle(calendarText("Calendarios para proteger", "Calendars to protect"))
            .setMultiChoiceItems(labels, checked) { _, index, value -> if (value) selected.add(options[index].id) else selected.remove(options[index].id) }
            .setNegativeButton(calendarText("Cancelar", "Cancel"), null)
            .setPositiveButton(calendarText("Guardar", "Save")) { _, _ ->
                if (sessions.current() != session) return@setPositiveButton
                if (selected.size < 2) message(calendarText("Elige al menos dos calendarios.", "Choose at least two calendars."))
                else runCatching { bridge.saveSelection(selected) }.onSuccess { render() }
                    .onFailure { message(calendarText("No se pudieron guardar esos calendarios.", "Could not save those calendars.")) }
            }.show()
    }

    private fun calendarProtectionSection(session: AccountSession) {
        if (calendarProtectionUnavailable || calendarProtectionSession != session) return
        refreshCalendarProtection(session)
        val snapshot = calendarProtectionSnapshot
        if (snapshot == null && !calendarProtectionProblem) return
        val card = ui.card()
        add(ui.heading(calendarText("Proteger mi horario", "Protect my time")), card)
        add(ui.muted(calendarText("Coordina las horas ocupadas aunque Imba esté cerrada.", "Keep busy times aligned while Imba is closed.")), card)
        when {
            calendarProtectionProblem && snapshot == null -> add(ui.muted(calendarText("No se pudo comprobar ahora.", "Could not check right now.")), card)
            snapshot != null -> {
                val mode = snapshot.optString("mode", "off")
                val line = when {
                    snapshot.optBoolean("failed") -> calendarText("La sincronización necesita atención.", "Sync needs attention.")
                    snapshot.optBoolean("pending") -> calendarText("Sincronización en curso.", "Sync in progress.")
                    snapshot.optInt("attention") > 0 -> calendarText("Hay elementos que necesitan atención.", "Some items need attention.")
                    mode != "off" -> calendarText("Protección activa.", "Protection is on.")
                    else -> calendarText("Protección desactivada.", "Protection is off.")
                }
                add(ui.muted(line), card)
            }
        }
        if (calendarProtectionProblem && snapshot != null) {
            add(ui.muted(calendarText("No se pudo actualizar el estado.", "Could not refresh the status.")), card)
        }
        action(OrbitaButton.SECONDARY, if (calendarProtectionManaging) calendarText("Abriendo…", "Opening…") else calendarText("Administrar protección", "Manage protection"),
            card, calendarText("Administrar la protección del horario", "Manage calendar protection")) {
            openCalendarProtectionSettings(session)
        }
        if (calendarProtectionProblem) action(OrbitaButton.TEXT, calendarText("Reintentar", "Try again"), card) {
            refreshCalendarProtection(session, force = true)
        }
        card.isEnabled = !calendarProtectionManaging
        add(card)
    }

    private fun refreshCalendarProtection(session: AccountSession, force: Boolean = false) {
        if (sessions.current() != session || calendarProtectionUnavailable || calendarProtectionLoading) return
        if (!force && calendarProtectionSession == session &&
            (calendarProtectionSnapshot != null || calendarProtectionProblem)) return
        calendarProtectionSession = session
        calendarProtectionLoading = true
        calendarProtectionProblem = false
        val generation = ++calendarProtectionGeneration
        auth.execute {
            val result = runCatching {
                if (sessions.current() != session) throw IllegalStateException("Session changed")
                AccountTransport.request(session.origin, "/calendar-sync", "GET", session.token)
            }
            runOnUiThread {
                if (isFinishing || isDestroyed || generation != calendarProtectionGeneration || sessions.current() != session) return@runOnUiThread
                calendarProtectionLoading = false
                result.onSuccess { response ->
                    if (!validCalendarProtectionSnapshot(response)) {
                        calendarProtectionProblem = true
                        calendarProtectionSnapshot = null
                    } else {
                        calendarProtectionSnapshot = response
                        calendarProtectionProblem = false
                        val bridge = LocalCalendarProtection(this@AccountCalendarActivity, session.scope)
                        bridge.cloudActive = response.optString("mode", "off") != "off"
                        if (bridge.cloudActive && bridge.enabled) auth.execute { runCatching { bridge.disableAndRemoveOwned() } }
                    }
                }.onFailure { error ->
                    if (error is AccountHttpError && error.status == 404) {
                        calendarProtectionUnavailable = true
                        calendarProtectionSnapshot = null
                        calendarProtectionProblem = false
                        LocalCalendarProtection(this@AccountCalendarActivity, session.scope).cloudActive = false
                    } else {
                        if (error is AccountHttpError && error.status == 401) sessions.logout(session, false)
                        calendarProtectionProblem = true
                    }
                }
                render()
            }
        }
    }

    private fun validCalendarProtectionSnapshot(value: JSONObject): Boolean {
        if (value.optString("mode") !in setOf("off", "notify", "decline", "remove")) return false
        return value.has("pending") && value.has("failed") && value.has("attention") &&
            (value.isNull("lastSync") || value.opt("lastSync") is Number)
    }

    private fun openCalendarProtectionSettings(session: AccountSession) {
        if (calendarProtectionManaging || sessions.current() != session) return
        calendarProtectionManaging = true
        render()
        auth.execute {
            val result = runCatching {
                if (sessions.current() != session) throw IllegalStateException("Session changed")
                val response = AccountTransport.request(session.origin, "/calendar-sync/manage", "POST", session.token, JSONObject())
                validateCalendarProtectionManageUrl(session.origin, response.getString("url"))
            }
            runOnUiThread {
                if (isFinishing || isDestroyed) return@runOnUiThread
                calendarProtectionManaging = false
                if (sessions.current() != session) { render(); return@runOnUiThread }
                result.onSuccess { url ->
                    runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url))) }
                        .onFailure { message(calendarText("No se pudo abrir el navegador.", "Could not open the browser.")) }
                }.onFailure { error ->
                    if (error is AccountHttpError && error.status == 401) sessions.logout(session, false)
                    message(calendarText("No se pudo abrir la configuración. Inténtalo de nuevo.", "Could not open settings. Try again."))
                }
                render()
            }
        }
    }

    /** Reject redirects, alternate origins and query based tokens before launching an external browser. */
    private fun validateCalendarProtectionManageUrl(configuredOrigin: String, raw: String): String {
        require(raw.length in 1..8192)
        val returned = URI(raw)
        val expected = URI(accountOrigin(configuredOrigin))
        require(returned.scheme.equals("https", true) && returned.host != null && returned.userInfo == null &&
            returned.rawPath == "/calendar-sync/manage" && returned.rawQuery == null &&
            returned.rawFragment?.matches(Regex("[a-f0-9]{64}")) == true)
        fun origin(uri: URI) = URI("https", null, uri.host.lowercase(Locale.ROOT),
            if (uri.port == 443) -1 else uri.port, null, null, null).toASCIIString()
        require(origin(returned) == origin(expected))
        return returned.toASCIIString()
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == GMAIL_CONSENT) {
            val pending = gmailPending ?: return
            if (resultCode != RESULT_OK || data == null || !pending.valid()) { gmailPending = null; return }
            runCatching { Identity.getAuthorizationClient(this).getAuthorizationResultFromIntent(data) }
                .onSuccess { gmailAccepted(pending, it) }.onFailure { gmailPending = null; if (pending.valid()) message("No se pudo conectar Gmail.") }
            return
        }
        if (transcriptExport.result(requestCode, resultCode, data)) return
        if (transcriptActions.result(requestCode, resultCode, data)) return
        if (meetingPhotoActions.result(requestCode, resultCode, data)) return
        if (requestCode != IMPORT_LEGACY_NOTES) return
        val stamp = legacyNotesStamp
        legacyNotesStamp = null
        val session = sessions.current() ?: return
        if (resultCode != RESULT_OK || stamp == null || sessions.activeStamp() != stamp) return
        safely {
            LocalStore(this, session.scope).importLegacyMetadata()
            message("Notas y etiquetas recuperadas para esta cuenta.")
            render()
        }
    }

    /**
     * A provider sign-in that is waiting for its confirmation code. A verified return link brings
     * the code back on its own ([spendBrowserReturn]); this card is what a phone without that
     * verification — or a browser the user never came back from — still has.
     */
    private fun googlePending() {
        val pending = sessions.browserPending() ?: return
        val provider = providerName(pending.optNullableString("provider"))
        val card = ui.card()
        add(ui.text("Falta confirmar $provider", 16f, face = ui.medium, lineSp = 22f), card)
        val help = if (BuildConfig.DEBUG) "Vuelve a esta pantalla con los ocho dígitos que muestra el navegador."
            else "Si Imba Context no se abrió solo al terminar, ingresa el código que muestra el navegador."
        add(ui.muted(help), card)
        action(OrbitaButton.PRIMARY, if (BuildConfig.DEBUG) "Ingresar código" else "¿No volviste a Imba Context? Ingresa el código", card) { finishBrowserLogin(null) }
        action(OrbitaButton.TEXT, "Cancelar inicio con $provider", card) { sessions.browserPending(null); render() }
        add(card)
    }

    /**
     * Spends a confirmation code that a verified return link left beside the attempt. Once: the code
     * is removed before it is sent, so a screen that comes back cannot replay it, and a failure
     * leaves the typed-code card as the way through.
     */
    private fun spendBrowserReturn() {
        if (isFinishing || isDestroyed || signing) return
        val pending = sessions.browserPending() ?: return
        val code = pending.optNullableString("returnedCode")?.takeIf { it.matches(Regex("[0-9]{8}")) } ?: return
        pending.remove("returnedCode")
        sessions.browserPending(pending)
        finishBrowserLogin(code)
    }

    /**
     * Turns a date-time field into a tap target: the system date picker, then the time picker, write
     * `uuuu-MM-dd HH:mm` back. [moved] receives the previous and new value (for keeping a meeting's length).
     */
    private fun pickDateTime(field: EditText, moved: (LocalDateTime?, LocalDateTime) -> Unit = { _, _ -> }) {
        val pattern = DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm")
        field.isFocusable = false
        field.isCursorVisible = false
        field.isLongClickable = false
        field.setOnClickListener {
            val before = runCatching { LocalDateTime.parse(field.text.toString(), pattern) }.getOrNull()
            val seed = before ?: LocalDateTime.now().withSecond(0).withNano(0)
            android.app.DatePickerDialog(this, { _, year, month, dayOfMonth ->
                android.app.TimePickerDialog(this, { _, hour, minute ->
                    val after = LocalDateTime.of(year, month + 1, dayOfMonth, hour, minute)
                    field.error = null
                    field.setText(after.format(pattern))
                    moved(before, after)
                    // The field this writes back reads `HH:mm`, so the picker is 24-hour too,
                    // whatever the phone's clock format says.
                }, seed.hour, seed.minute, true).show()
            }, seed.year, seed.monthValue - 1, seed.dayOfMonth).show()
        }
    }
    /**
     * A picker field cannot take focus, so Android never opens its error popup: only the icon
     * would show. Say the reason out loud as well.
     */
    private fun pickerError(field: EditText, reason: String) {
        field.error = reason
        message(reason)
    }
    private fun local(raw: String): String = Instant.parse(raw).atZone(ZoneId.systemDefault())
        .format(DateTimeFormatter.ofPattern("yyyy-MM-dd HH:mm"))
    @Deprecated("Activity system back navigation")
    override fun onBackPressed() {
        if (transcriptLibrary && selectedTranscript != null) closeTranscript() else super.onBackPressed()
    }

    private fun closeTranscript() {
        selected = null
        selectedTranscript = null
        transcriptPage = 0
        transcriptLoads.clear()
        render()
    }

    private fun showTranscripts(cal: AccountCalendar, previousScroll: Int) {
        // A tap on the record screen's own card opens that transcript straight away, without the library in between.
        if (selected == null && requestedAccountMeeting != null && requestedTranscript != null) {
            selected = requestedAccountMeeting
            selectedTranscript = requestedTranscript
            transcriptPage = 0
        }
        requestedAccountMeeting = null
        requestedTranscript = null
        val meetings = cal.visible().filterNot { it.optBoolean("deleted") }.sortedByDescending { it.optString("startAt") }
        fun recordings(meeting: JSONObject) = meeting.optJSONArray("recordings")?.objects().orEmpty()
            .filter { inlineTranscript(it) != null || hasRemoteTranscript(it) }
        val meeting = meetings.firstOrNull { it.getString("id") == selected }
        val recording = meeting?.let { recordings(it).firstOrNull { row -> row.getString("id") == selectedTranscript } }
        if (meeting != null && recording != null) {
            topBar(true)
            add(ui.eyebrow("Transcripción de mi cuenta"))
            add(ui.title(meeting.getString("title")))
            val start = Instant.parse(meeting.getString("startAt")).atZone(ZoneId.systemDefault())
            add(ui.muted(AgendaCopy.dayLabel(start.toLocalDate(), LocalDate.now()) + " · " + AgendaCopy.rowTime(start)))
            val inline = inlineTranscript(recording)
            // The actions act on the whole transcript, never on the 16 k page
            // the reader happens to be looking at, and sit above it so they are
            // reachable without scrolling a long meeting to its end.
            fun show(text: String) {
                transcriptShareActions(page, cal, meeting, recording.getString("id"), text, recording)
                showTranscriptPage(text)
            }
            if (inline != null) show(inline)
            else showRemoteTranscript(cal, meeting.getString("id"), recording, page) { show(it) }
            settle("transcript:" + recording.getString("id") + ":" + transcriptPage, previousScroll)
            return
        }
        selected = null
        selectedTranscript = null
        topBar(false)
        add(ui.title("Transcripciones de mi cuenta"))
        cal.session.email?.let { add(ui.muted(it)) }
        if (status.isNotBlank()) add(ui.message(status))
        action(OrbitaButton.TEXT, "Actualizar") { sync() }
        action(OrbitaButton.SECONDARY, transcriptQuery.ifBlank { "Buscar reunión o proyecto" }) {
            val field = input("Reunión o proyecto", transcriptQuery)
            dialog().setTitle("Buscar transcripciones").setView(ui.fields(ui.field("Reunión o proyecto", field)))
                .setNegativeButton("Cancelar", null).setNeutralButton("Mostrar todas") { _, _ ->
                    transcriptQuery = ""; transcriptLimit = 30; render()
                }.setPositiveButton("Buscar") { _, _ ->
                    transcriptQuery = field.text.toString().trim(); transcriptLimit = 30; render()
                }.showFor(cal)
        }
        fun foldForSearch(value: String) = java.text.Normalizer
            .normalize(value, java.text.Normalizer.Form.NFD)
            .filterNot { it.category == CharCategory.NON_SPACING_MARK }
            .lowercase()
        val needle = foldForSearch(transcriptQuery)
        var total = 0
        for (item in meetings) {
            val title = item.getString("title")
            val project = AccountProject.read(item.optJSONObject("project"))?.name.orEmpty()
            if (needle.isNotEmpty() && !foldForSearch(title).contains(needle) && !foldForSearch(project).contains(needle)) continue
            val transcripts = recordings(item)
            for ((index, row) in transcripts.withIndex()) {
                if (++total > transcriptLimit) continue
                val start = Instant.parse(item.getString("startAt")).atZone(ZoneId.systemDefault())
                val subtitle = listOf(start.year.toString(), project).filter(String::isNotEmpty).joinToString(" · ")
                val variant = if (transcripts.size > 1) "Transcripción ${index + 1}" else null
                add(ui.row(AgendaCopy.rowDate(start), AgendaCopy.rowTime(start), title, subtitle, variant,
                    listOfNotNull(title, variant, AgendaCopy.dayLabel(start.toLocalDate(), LocalDate.now()), project).joinToString(", ")) {
                    selected = item.getString("id"); selectedTranscript = row.getString("id"); transcriptPage = 0; render()
                })
            }
        }
        if (total > transcriptLimit) action(OrbitaButton.SECONDARY, "Mostrar más") { transcriptLimit += 30; render() }
        if (total == 0) add(ui.muted(if (transcriptQuery.isBlank()) "Todavía no hay transcripciones sincronizadas en esta cuenta."
            else "Ninguna transcripción coincide con la búsqueda."))
        settle("transcript-library:" + transcriptQuery, previousScroll)
    }

    private fun showMeeting(cal: AccountCalendar, m: JSONObject) {
        val id = m.getString("id")
        val zone = ZoneId.systemDefault()
        val start = Instant.parse(m.getString("startAt")).atZone(zone)
        val end = Instant.parse(m.getString("endAt")).atZone(zone)
        add(ui.eyebrow(AgendaCopy.dayLabel(start.toLocalDate(), LocalDate.now())))
        add(ui.title(m.optString("title").ifBlank { "Reunión eliminada" }, 30f))
        val assignedProject = AccountProject.read(m.optJSONObject("project"))
        add(ui.muted(assignedProject?.name ?: "Sin proyecto", 15f))
        add(ui.text(AgendaCopy.timeRange(start, end), 13f, OrbitaColors.MUTED, ui.mono, 20f))
        if (assignedProject != null && cal.features().isSharedProjectsActive(LocalStore(this, cal.session.scope).localSharedProjectsPreview)) {
            sharedMeetingVisibilityCard(cal, assignedProject.id.toString(), id)
        }
        safeMeetingUrl(m.optNullableString("meetingUrl"))?.let { url ->
            // Opening the link only opens the link. Recording stays the explicit "Grabar esta reunión" below.
            action(OrbitaButton.SECONDARY, "Abrir enlace de reunión") { openAccountMeetingLink(url) }
        }
        val pending = cal.pending(id)
        if (pending != null) {
            val card = ui.card()
            add(ui.text(when {
                pending.optString("problem") == "schedule_conflict" -> "Ese horario ya está ocupado."
                pending.has("problem") -> "Este cambio necesita tu atención."
                pending.optBoolean("scheduleBlocked") -> getString(R.string.schedule_check_unavailable)
                else -> "Cambio pendiente de confirmación en tu cuenta."
            },
                14f, lineSp = 21f).apply { accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }, card)
            if (pending.has("problem")) action(OrbitaButton.SECONDARY, "Revisar conflicto", card) { resolve(cal, id) }
            // A queued change with nothing wrong had no way out: no edit (it would race the one in
            // flight) and no discard. Discarding is the one thing that is always safe to offer.
            else {
                val copy = discardPendingCopy(known = cal.cached().any { it.getString("id") == id },
                    deleting = pending.optBoolean("deleted"))
                action(OrbitaButton.DANGER_QUIET, copy.action, card) {
                    if (sessions.current() != cal.session || sendingNow(cal, id)) return@action
                    dialog(danger = true).setTitle(copy.title).setMessage(copy.detail)
                        .setNegativeButton("Cancelar", null)
                        .setPositiveButton("Descartar") { _, _ -> safely {
                            // Checked again here: the send can start while the dialog is open.
                            if (sessions.current() != cal.session || sendingNow(cal, id)) return@safely
                            cal.discard(id)
                            selected = null
                            changed()
                        } }.showFor(cal)
                }
            }
            add(card)
        }
        if (!m.optBoolean("deleted")) action(OrbitaButton.PRIMARY, "Grabar esta reunión") { startMeetingRecording(cal, m) }
        val googleManaged = m.optJSONObject("googleBooking") != null
        if (googleManaged) add(ui.muted("Para cambiar la hora o cancelar, abre el calendario de Google de la cuenta organizadora."))
        if (pending == null && !googleManaged) action(OrbitaButton.SECONDARY, "Editar reunión") { edit(cal, m) }
        val remote = (m.optJSONArray("recordings") ?: JSONArray()).objects()
        if (!m.optBoolean("deleted") && usesStagingMailbox(cal.session.origin)) {
            action(OrbitaButton.SECONDARY, "Enviar tono de prueba") {
                if (sessions.current()?.token == cal.session.token) {
                    try {
                        val bytes = assets.open("phone-tone.mp4").use { it.readBytes() }
                        val sampleId = cal.media.installStagingTone(id, bytes)
                        if (remote.none { it.optString("id") == sampleId } && cal.upload(sampleId) == null) {
                            cal.enqueueAudio(id, sampleId, DEFAULT_CLOUD_TRANSCRIPTION_PROVIDER)
                        }
                        changed()
                    } catch (_: java.io.IOException) {
                        message("No se pudo guardar el tono de prueba.")
                    }
                }
            }
        }
        if (pending == null && !googleManaged) action(OrbitaButton.DANGER_QUIET, "Eliminar de la cuenta…") {
            dialog(danger = true).setTitle("¿Eliminar esta reunión?")
                .setMessage("Se elimina de tu cuenta junto con sus grabaciones y transcripciones compartidas." +
                    if (remote.any { it.optString("source") !in setOf("local-import", "mac-archive") && (inlineTranscript(it) != null || hasRemoteTranscript(it)) && it.isNull("deliveredAt") })
                        " Hay una transcripción que la Mac todavía no confirmó haber guardado." else "")
                .setNegativeButton("Cancelar", null).setPositiveButton("Eliminar") { _, _ ->
                    if (sessions.current() == cal.session) safely {
                        cal.stage(id, m.getString("title"), Instant.parse(m.getString("startAt")),
                            Instant.parse(m.getString("endAt")), m.getInt("revision"), true)
                        changed()
                    }
                }.showFor(cal)
        }
        meetingPhotos(cal, m)
        val drafts = cal.recordings(id)
        if (remote.isNotEmpty() || drafts.isNotEmpty()) add(ui.heading("Grabaciones"))
        for (r in remote) {
            val card = ui.card()
            add(ui.eyebrow("En tu cuenta").apply { layoutParams = ui.params(bottom = 4) }, card)
            val raw = r.getString("status")
            add(ui.status(AgendaCopy.recordingStatus(raw) + (AgendaCopy.recordingDetail(r.optNullableString("detail"))?.let { " · $it" } ?: ""),
                if (isDiscardableRecording(r)) OrbitaColors.DANGER_TEXT else OrbitaColors.MINT), card)
            val inline = inlineTranscript(r)
            val hasTranscript = inline != null || hasRemoteTranscript(r)
            val audioCleaned = r.optNullableString("audioDeletedAt") != null ||
                drafts.any { it.id.equals(r.optString("id"), true) && it.audioAutoDeletedAtMs != null }
            if (hasTranscript && audioCleaned) {
                add(ui.muted(AUDIO_AUTO_DELETED_COPY_ES), card)
            }
            if (r.optBoolean("audioAvailable")) {
                action(OrbitaButton.SECONDARY, "Escuchar audio de mi cuenta", card) { playAccountAudio(cal, id, r) }
            }
            if (inline != null) {
                transcriptShareActions(card, cal, m, r.getString("id"), inline, r)
                add(transcript(inline), card)
            } else if (hasRemoteTranscript(r)) {
                showRemoteTranscript(cal, id, r, card) { text ->
                    transcriptShareActions(card, cal, m, r.getString("id"), text, r)
                    add(transcript(text), card)
                }
            }
            if (isDiscardableRecording(r) && cal.features().recordingRequeue && r.optBoolean("audioAvailable", true)) {
                action(OrbitaButton.SECONDARY, "Reintentar transcripción", card) {
                    requeueRecording(cal, id, r.getString("id"))
                }
            }
            if (cal.features().recordingDelete && r.optString("source") !in setOf("local-import", "mac-archive")) {
                val recording = r.getString("id")
                val deadline = cal.recordingDeletes.deadline(id, recording)
                if (deadline != null) {
                    if (deadline > System.currentTimeMillis()) action(OrbitaButton.SECONDARY, "Deshacer eliminación", card) {
                        if (sessions.current() == cal.session) safely { cal.recordingDeletes.undo(id, recording); render() }
                    } else add(ui.muted("Eliminación pendiente de sincronización."), card)
                } else action(OrbitaButton.DANGER_QUIET, "Eliminar grabación…", card) {
                    val warning = if ((inline != null || hasRemoteTranscript(r)) && r.isNull("deliveredAt"))
                        " La Mac todavía no confirmó que guardó la transcripción." else ""
                    dialog(danger = true).setTitle("¿Eliminar la grabación de la cuenta?")
                        .setMessage("Se eliminarán el audio y la transcripción de la cuenta y la copia vinculada a esta cuenta en el teléfono. " +
                            "Si la Mac ya importó la transcripción, te preguntará si quieres conservarla. Puedes deshacer durante 10 segundos." + warning)
                        .setNegativeButton("Cancelar", null)
                        .setPositiveButton("Eliminar") { _, _ ->
                            if (sessions.current() == cal.session) safely {
                                cal.recordingDeletes.stage(id, recording)
                                AccountSyncJob.schedule(this)
                                render()
                                timer.postDelayed({ if (sessions.current() == cal.session && active) changed() }, AccountRecordingDeletes.UNDO_MS)
                            }
                        }.showFor(cal)
                }
            } else if (isDiscardableRecording(r)) action(OrbitaButton.DANGER_QUIET, "Descartar grabación…", card) {
                dialog(danger = true).setTitle("¿Descartar esta grabación de tu cuenta?")
                    .setMessage("El servicio se detuvo en esta grabación. Al descartarla se borran su audio y cualquier borrador " +
                        "de transcripción de tu cuenta, en todos tus dispositivos. La copia guardada en este teléfono no se elimina.")
                    .setNegativeButton("Cancelar", null)
                    .setPositiveButton("Descartar") { _, _ -> discardRecording(cal, id, r.getString("id")) }
                    .showFor(cal)
            }
            add(card)
        }
        for (draft in drafts) {
            val card = ui.card()
            val queue = cal.upload(draft.id)
            val localJob = cal.phoneTranscripts.statusText(draft.id)
            val shared = remote.any { it.getString("id") == draft.id }
            // A published phone transcript is listed under its derived import id, never under the recording's own.
            val sharedImport = shared || remote.any { it.getString("id").equals(PhoneTranscriptQueue.importID(draft.id), true) }
            val audioAutoDeleted = draft.audioAutoDeletedAtMs != null
            val phoneLine = when {
                audioAutoDeleted -> AUDIO_AUTO_DELETED_COPY_ES
                else -> localJob ?: AgendaCopy.phoneRecordingLine(draft.status, queue, usesStagingMailbox(cal.session.origin), shared, audioAutoDeleted = false)
            }
            add(ui.eyebrow("En este teléfono").apply { layoutParams = ui.params(bottom = 4) }, card)
            add(ui.status(phoneLine, when {
                isRecordingInProgress(draft.status) -> OrbitaColors.RECORDING
                !audioAutoDeleted && cal.phoneTranscripts.canRetry(draft.id) -> OrbitaColors.DANGER_TEXT
                !audioAutoDeleted && queue?.has("problem") == true -> OrbitaColors.DANGER_TEXT
                else -> OrbitaColors.MINT
            }), card)
            draft.error?.let { add(ui.body(it, 14f), card) }
            val audio = cal.media.completedAudio(draft.id)
            val offered = accountRecordingActions(draft.status, playable = audio != null, queued = queue != null || localJob != null,
                uploadProblem = queue?.has("problem") == true, uploaded = shared)
            if (cal.phoneTranscripts.canRetry(draft.id)) action(OrbitaButton.SECONDARY, "Reintentar transcripción", card) {
                if (sessions.current() == cal.session) {
                    cal.phoneTranscripts.retry(draft.id)
                    AccountSyncJob.kick(applicationContext)
                    render()
                }
            }
            if (draft.status == MobileMeetingStatus.INTERRUPTED && audio == null && !audioAutoDeleted) {
                add(ui.muted("No se guardó un archivo de audio terminado, así que esta grabación no se puede reproducir ni subir."), card)
            }
            for (offer in offered) when (offer) {
                PhoneRecordingAction.PLAY -> audio?.let { file ->
                    action(OrbitaButton.SECONDARY, "Escuchar copia del teléfono", card) { playLocalFile(cal, file) }
                }
                PhoneRecordingAction.RETRY_UPLOAD -> action(OrbitaButton.SECONDARY, "Reintentar subida", card) {
                    cal.retryUpload(draft.id); changed()
                }
                PhoneRecordingAction.CANCEL_UPLOAD -> action(OrbitaButton.TEXT, "Cancelar subida", card) {
                    cal.discardUpload(draft.id); changed()
                }
                PhoneRecordingAction.RESUME -> action(OrbitaButton.PRIMARY, "Reanudar grabación", card) {
                    MeetingRecordingService.resume(this, draft.id); timer.postDelayed({ render() }, 350)
                }
                PhoneRecordingAction.STOP -> action(OrbitaButton.DANGER, "Detener reunión", card) {
                    MeetingRecordingService.requestStop(this, draft.id, "user"); timer.postDelayed({ render() }, 650)
                }
                PhoneRecordingAction.SEND -> {
                    // A one-off request is still available after automatic transcription was disabled.
                    val autoProvider = automaticAccountProvider(cal)
                        ?: ON_DEVICE_TRANSCRIPTION.takeIf { cal.features().transcriptArchive }
                    if (autoProvider != null) {
                        action(OrbitaButton.PRIMARY, "Transcribir en mi cuenta", card) {
                            if (sessions.current() == cal.session) {
                                cal.enqueueAudio(id, draft.id, autoProvider, cal.personalTranscriptions.recognitionLocale())
                                AccountSyncJob.kick(applicationContext)
                                render()
                            }
                        }
                    }
                }
                PhoneRecordingAction.DELETE -> action(OrbitaButton.DANGER_QUIET, "Eliminar copia del teléfono…", card) {
                    dialog(danger = true).setTitle("¿Eliminar la copia del teléfono?")
                        .setMessage(AgendaCopy.deletePhoneCopyMessage(queued = queue != null, uploaded = sharedImport))
                        .setNegativeButton("Cancelar", null)
                        .setPositiveButton("Eliminar") { _, _ -> safely {
                            if (sessions.current()?.token != cal.session.token) return@safely
                            player?.release(); player = null
                            if (!cal.deleteLocalRecording(draft.id)) message("No se pudo eliminar la copia del teléfono. Revisa el espacio disponible.")
                            changed()
                        } }
                        .showFor(cal)
                }
                PhoneRecordingAction.SHARE_AUDIO, PhoneRecordingAction.SHARE_PARTIAL_FILE -> Unit
            }
            add(card)
        }
    }

    /**
     * Photographed paper notes, kept with the meeting they belong to.
     *
     * Most of this account's meetings are hand-written on paper before they are anything else: a
     * whiteboard, a signed page, a sketch of a layout. The strip is the phone's copy of what the
     * account holds, plus whatever is still queued, so a photo taken in a basement with no signal
     * is visible from the moment it is taken and not only once it has been uploaded.
     */
    private fun meetingPhotos(cal: AccountCalendar, m: JSONObject) {
        if (!cal.features().meetingPhotos || m.optBoolean("deleted")) return
        val id = m.getString("id")
        val scope = cal.session.scope
        val stored = (m.optJSONArray("photos") ?: JSONArray()).objects()
            .filter { photoKey(scope, it.getString("id")) !in photosRemoved }
        val queued = cal.photos.pending(id)
        // Only this meeting's thumbnails stay in memory; leaving one releases its bitmaps.
        photoLoads.keys.retainAll((stored.map { it.getString("id") } + queued.map { it.getString("photo") })
            .map { photoKey(scope, it) }.toSet())
        add(ui.heading("Fotos"))
        if (stored.isEmpty() && queued.isEmpty()) {
            add(ui.muted("Fotografía las notas en papel de esta reunión y quedan guardadas junto a ella."))
        } else {
            val strip = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL }
            stored.forEach { strip.addView(photoThumb(cal, id, it.getString("id"), null)) }
            queued.forEach { strip.addView(photoThumb(cal, id, it.getString("photo"), it)) }
            if (photoScrollFor != id) { photoScrollFor = id; photoScroll = 0 }
            add(HorizontalScrollView(this).apply {
                isHorizontalScrollBarEnabled = false
                addView(strip)
                layoutParams = ui.params(top = 8, bottom = 4)
                // The page is rebuilt on every sync tick: the strip goes back where it was left.
                post { scrollTo(photoScroll, 0) }
                setOnScrollChangeListener { _, x, _, _, _ -> if (photoScrollFor == id) photoScroll = x }
            })
            queued.firstOrNull { it.has("problem") }?.let { stuck ->
                add(ui.status(photoProblemText(stuck.optNullableString("problem")), OrbitaColors.DANGER_TEXT))
            }
        }
        val room = cal.photoRoom(id)
        if (room <= 0) {
            add(ui.muted("Esta reunión ya tiene el máximo de $PHOTOS_PER_MEETING fotos."))
            return
        }
        action(OrbitaButton.SECONDARY, "Añadir fotos", description = "Elige fotos de este teléfono para esta reunión") {
            if (sessions.current() == cal.session) meetingPhotoActions.choose(cal, id, room)
        }
        action(OrbitaButton.SECONDARY, "Tomar foto", description = "Abre la cámara y adjunta la foto a esta reunión") {
            if (sessions.current() == cal.session) meetingPhotoActions.capture(cal, id)
        }
    }

    /** One square in the strip: the photo, or what is keeping it from being shown. */
    private fun photoThumb(cal: AccountCalendar, meetingId: String, photoId: String, queued: JSONObject?): View {
        val side = ui.dp(104)
        val key = photoKey(cal.session.scope, photoId)
        val state = photoLoads[key] ?: PhotoLoad.Loading.also { photoLoads[key] = it; loadPhoto(cal, meetingId, photoId, queued != null, key) }
        val holder = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(side, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                rightMargin = ui.dp(8)
            }
        }
        val frame = ImageView(this).apply {
            layoutParams = LinearLayout.LayoutParams(side, side)
            background = ui.rounded(OrbitaColors.PANEL, 10, OrbitaColors.LINE)
            scaleType = ImageView.ScaleType.CENTER_CROP
            clipToOutline = true
            outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(view: View, outline: android.graphics.Outline) =
                    outline.setRoundRect(0, 0, view.width, view.height, ui.dp(10).toFloat())
            }
        }
        when (state) {
            PhotoLoad.Loading -> frame.contentDescription = "Cargando foto"
            is PhotoLoad.Failed -> {
                frame.contentDescription = state.reason
                frame.setOnClickListener { photoLoads.remove(key); render() }
            }
            is PhotoLoad.Loaded -> {
                frame.setImageBitmap(state.thumb)
                frame.contentDescription = if (queued != null) "Foto pendiente de subir" else "Foto de la reunión"
                frame.setOnClickListener { openPhoto(cal, meetingId, photoId, queued != null) }
            }
        }
        holder.addView(frame)
        val caption = when {
            state is PhotoLoad.Failed -> state.reason
            queued == null -> null
            queued.has("problem") -> "No se pudo subir"
            else -> "Pendiente"
        }
        if (caption != null) holder.addView(ui.text(caption, 11f,
            if (queued?.has("problem") == true || state is PhotoLoad.Failed) OrbitaColors.DANGER_TEXT else OrbitaColors.MUTED,
            lineSp = 15f).apply { layoutParams = ui.params(top = 4) })
        return holder
    }

    /**
     * Reads one photo and decodes a thumbnail off the main thread. A photo already in the account is
     * kept in this app's cache so the strip is not re-downloaded on every sync; one still queued is
     * read from the outbox and seeded into that cache, so it does not disappear the moment it uploads.
     */
    private fun loadPhoto(cal: AccountCalendar, meetingId: String, photoId: String, queued: Boolean, key: String) {
        val session = cal.session
        val side = ui.dp(104) * 2
        gallery.execute {
            val result = runCatching {
                val cache = photoViewCache(session.scope)
                var bytes = cache.read(photoId)
                if (bytes == null && queued) {
                    bytes = cal.photos.bytes(photoId)
                    bytes?.let { runCatching { cache.write(photoId, it) } }
                }
                if (bytes == null) {
                    bytes = AccountTransport.readPhoto(session, photoPath(meetingId, photoId), PHOTO_MAX_BYTES) {
                        sessions.current()?.token == session.token
                    }
                    runCatching { cache.write(photoId, bytes) }
                }
                decodeThumbnail(bytes, side) ?: throw java.io.IOException("Photo could not be decoded")
            }
            runOnUiThread {
                if (isFinishing || isDestroyed) return@runOnUiThread
                if (sessions.current() != session) { photoLoads.remove(key); return@runOnUiThread }
                result.onSuccess { photoLoads[key] = PhotoLoad.Loaded(it) }.onFailure { error ->
                    if (error is AccountHttpError && error.status == 401) sessions.logout(session, false)
                    photoLoads[key] = PhotoLoad.Failed(when {
                        error is AccountHttpError && (error.status == 404 || error.status == 410) -> "Esta foto ya no está"
                        error is AccountHttpError -> "No se pudo cargar"
                        else -> "Sin conexión"
                    })
                }
                // Fifty photos arrive one after another: one repaint for the lot, not one each.
                timer.removeCallbacks(repaintPhotos)
                timer.postDelayed(repaintPhotos, 80)
            }
        }
    }

    /** The photo at the size of this screen, over everything else, with what can be done to it. */
    private fun openPhoto(cal: AccountCalendar, meetingId: String, photoId: String, queued: Boolean) {
        val session = cal.session
        if (sessions.current() != session || photoViewer != null) return
        val metrics = resources.displayMetrics
        val side = maxOf(metrics.widthPixels, metrics.heightPixels)
        gallery.execute {
            val result = runCatching {
                val bytes = photoViewCache(session.scope).read(photoId)
                    ?: cal.photos.bytes(photoId)
                    ?: AccountTransport.readPhoto(session, photoPath(meetingId, photoId), PHOTO_MAX_BYTES) {
                        sessions.current()?.token == session.token
                    }
                decodeThumbnail(bytes, side) ?: throw java.io.IOException("Photo could not be decoded")
            }
            runOnUiThread {
                if (isFinishing || isDestroyed || sessions.current() != session || photoViewer != null) return@runOnUiThread
                result.onSuccess { full -> showPhoto(cal, meetingId, photoId, queued, full) }
                    .onFailure { message("No se pudo abrir esta foto.") }
            }
        }
    }

    private fun showPhoto(cal: AccountCalendar, meetingId: String, photoId: String, queued: Boolean, full: Bitmap) {
        val image = ImageView(this).apply {
            setImageBitmap(full)
            adjustViewBounds = true
            contentDescription = "Foto de la reunión a pantalla completa"
            scaleType = ImageView.ScaleType.FIT_CENTER
            layoutParams = ui.params(top = 8, bottom = 8)
        }
        val dialog = dialog().setView(image)
            .setNegativeButton("Cerrar", null)
            .setPositiveButton("Eliminar foto…") { _, _ -> confirmPhotoDelete(cal, meetingId, photoId, queued) }
            .create()
        photoViewer = dialog
        projectDialogs[dialog] = cal.session
        dialog.setOnDismissListener { projectDialogs.remove(dialog); if (photoViewer === dialog) photoViewer = null }
        // A dialog has its own window: the activity's screenshot block is not inherited by it.
        dialog.window?.addFlags(WindowManager.LayoutParams.FLAG_SECURE)
        if (sessions.current() != cal.session) { projectDialogs.remove(dialog); photoViewer = null; return }
        dialog.show()
        // Full screen: a photographed page of notes is unreadable at the size of a normal dialog.
        dialog.window?.setLayout(WindowManager.LayoutParams.MATCH_PARENT, WindowManager.LayoutParams.MATCH_PARENT)
    }

    private fun confirmPhotoDelete(cal: AccountCalendar, meetingId: String, photoId: String, queued: Boolean) {
        if (sessions.current() != cal.session) return
        dialog(danger = true).setTitle("¿Eliminar esta foto?")
            .setMessage(if (queued) "Esta foto todavía no se ha subido. Se borra de este teléfono y no llegará a tu cuenta."
                else "Se borra de tu cuenta y de todos tus dispositivos. No se puede deshacer.")
            .setNegativeButton("Cancelar", null)
            .setPositiveButton("Eliminar") { _, _ ->
                if (queued) safely {
                    if (sessions.current() != cal.session) return@safely
                    // It may have finished uploading while the dialog was open: then it is the
                    // account's copy that has to go, which is what the user was promised.
                    if (!cal.photos.discard(meetingId, photoId)) deletePhoto(cal, meetingId, photoId)
                    else { forgetPhoto(cal.session.scope, photoId); render() }
                } else deletePhoto(cal, meetingId, photoId)
            }.showFor(cal)
    }

    private fun deletePhoto(cal: AccountCalendar, meetingId: String, photoId: String) {
        val scope = cal.session.scope
        shareRequest(cal, "No se pudo eliminar la foto", done = {
            // The row is still in the snapshot until the next pull; hide it rather than show a gap.
            photosRemoved += photoKey(scope, photoId)
            forgetPhoto(scope, photoId)
            message("Foto eliminada.")
            changed()
        }) { it(photoPath(meetingId, photoId), "DELETE", null, null) }
    }

    private fun forgetPhoto(scope: String, photoId: String) {
        photoLoads.remove(photoKey(scope, photoId))
        gallery.execute { runCatching { photoViewCache(scope).delete(photoId) } }
    }

    private fun photoKey(scope: String, photoId: String) = scope + "/" + photoId.lowercase(java.util.Locale.ROOT)

    /**
     * Where downloaded photos are kept between syncs. In the cache directory, which Android may
     * reclaim and which [sweepPhotoViews] empties for every account but the one signed in.
     */
    private fun photoViewCache(scope: String) =
        AccountPhotoFiles(java.io.File(java.io.File(cacheDir, "photo-views"), scope.also { require(it.matches(Regex("[0-9a-f]{64}"))) }))

    /** Drops the cached photos of accounts this phone is no longer signed in to. */
    private fun sweepPhotoViews(keep: String?) {
        gallery.execute {
            runCatching {
                java.io.File(cacheDir, "photo-views").listFiles()?.forEach { folder ->
                    if (folder.name != keep) {
                        folder.listFiles()?.forEach { it.delete() }
                        folder.delete()
                    }
                }
            }
        }
    }

    /**
     * True, and says so, while this meeting's queued change is on its way to the account.
     *
     * Discarding it in that moment would leave the change on the account and nothing on the phone
     * to show for it, so the owner is asked to wait the second it takes rather than being told a
     * change was discarded when it was not.
     */
    private fun sendingNow(cal: AccountCalendar, meetingId: String): Boolean {
        if (!cal.isSending(meetingId)) return false
        message("Se está enviando; inténtalo en un momento.")
        return true
    }

    private fun transcript(text: String) = ui.text(text, 15f, lineSp = 23f).apply {
        layoutParams = ui.params(top = 10, bottom = 4)
        setTextIsSelectable(true)
    }

    /**
     * Prominent 1-tap "Compartir .md" (attaching the `.md` file with full meeting context),
     * plus secondary Copy / Save .md and optional public share link (`/s/<token>`).
     *
     * The Markdown is built when a button is pressed, not while the page is laid out.
     */
    private fun transcriptShareActions(into: LinearLayout, cal: AccountCalendar, meeting: JSONObject,
                                       recordingId: String, text: String, recording: JSONObject? = null) {
        if (text.isBlank()) return
        val zone = ZoneId.systemDefault()
        val start = runCatching { Instant.parse(meeting.getString("startAt")).atZone(zone) }.getOrNull()
        val end = runCatching { Instant.parse(meeting.getString("endAt")).atZone(zone) }.getOrNull()
        val title = meeting.optString("title").ifBlank { "Reunión" }
        val project = AccountProject.read(meeting.optJSONObject("project"))?.name
        val meetingId = meeting.getString("id")
        val participants = extractStringList(meeting, "participants")
            .ifEmpty { extractStringList(meeting, "attendees") }
        val summary = recording?.optNullableString("summary") ?: meeting.optNullableString("summary")
        val actionItems = extractStringList(recording, "actionItems")
            .ifEmpty { extractStringList(meeting, "actionItems") }
        fun markdown(): String {
            val localStore = runCatching { LocalStore(this, cal.session.scope) }.getOrNull()
            val localNote = listOf("mobile:$meetingId", "mobile:$recordingId")
                .firstNotNullOfOrNull { key -> localStore?.noteFor(key)?.trim()?.ifEmpty { null } }
            val remoteNote = meeting.optNullableString("notes")
            val combinedNotes = listOfNotNull(remoteNote, localNote).distinct().joinToString("\n\n").ifEmpty { null }
            return TranscriptMarkdown.document(
                title = title,
                startAt = start,
                durationMinutes = if (start != null && end != null)
                    java.time.Duration.between(start, end).toMinutes().takeIf { it > 0 } else null,
                project = project,
                participants = participants,
                notes = combinedNotes,
                summary = summary,
                actionItems = actionItems,
                body = text)
        }
        val name = TranscriptMarkdown.fileName(title, start)
        action(OrbitaButton.PRIMARY, "Compartir .md", into,
            "Adjunta y comparte la reunión completa como archivo .md") {
            transcriptActions.share(markdown(), name, TranscriptMarkdown.subject(title))
        }
        action(OrbitaButton.SECONDARY, "Copiar transcripción", into,
            "Copia la transcripción como Markdown, lista para pegar") { transcriptActions.copy(markdown()) }
        action(OrbitaButton.SECONDARY, "Guardar .md", into,
            "Guarda la transcripción como un archivo .md") { transcriptActions.download(markdown(), name) }
        if (cal.features().shareLinks) shareLinkActions(into, cal, meetingId, recordingId, title)
    }

    /**
     * The cloud counterpart of the three local actions: one public, read-only page for this
     * transcript. The service shows its URL once, so the phone keeps the copy it was given and
     * "Copiar enlace" can be used again; turning the link off is the only way to take it back.
     */
    private fun shareLinkActions(into: LinearLayout, cal: AccountCalendar, meetingId: String,
                                 recordingId: String, title: String) {
        val stored = cal.shareLinks.activeLink(meetingId, recordingId)
        if (stored == null) {
            action(OrbitaButton.SECONDARY, "Compartir enlace", into,
                "Crea y comparte un enlace público de solo lectura") {
                if (sessions.current() != cal.session || sharing) return@action
                shareRequest(cal, "No se pudo comprobar el enlace", done = { plan ->
                    when (plan) {
                        is ShareLinkPlan.Reuse -> transcriptActions.shareLink(plan.url, TranscriptMarkdown.subject(title))
                        is ShareLinkPlan.ReplaceRemote -> dialog().setTitle("Ya existe un enlace activo")
                            .setMessage("Esta transcripción ya tiene un enlace público creado en otro dispositivo. Por seguridad no se puede volver a mostrar. ¿Quieres desactivarlo y crear uno nuevo?")
                            .setNegativeButton("Cancelar", null)
                            .setPositiveButton("Desactivar y crear nuevo") { _, _ ->
                                replaceAndCreateShareLink(cal, meetingId, recordingId, title, plan.activeShareIds)
                            }.showFor(cal)
                        is ShareLinkPlan.CreateNew -> dialog().setTitle("¿Crear un enlace público?")
                            .setMessage("Cualquiera con el enlace podrá leer esta transcripción sin iniciar sesión. " +
                                "Caduca en ${AccountShareLinks.DEFAULT_DAYS} días y puedes desactivarlo cuando quieras, " +
                                "pero un enlace ya enviado no se puede recuperar.")
                            .setNegativeButton("Cancelar", null)
                            .setPositiveButton("Crear y compartir") { _, _ -> createShareLink(cal, meetingId, recordingId, title) }
                            .showFor(cal)
                    }
                }) { cal.shareLinks.resolvePlan(meetingId, recordingId, request = it) }
            }
            return
        }
        val url = stored.getString("url")
        val until = stored.optLong("expiresAt", 0L).takeIf { it > 0 }
            ?.let { runCatching { local(Instant.ofEpochMilli(it).toString()) }.getOrNull() }
        add(ui.muted(if (until == null) "Enlace público activo." else "Enlace público activo hasta $until."), into)
        action(OrbitaButton.SECONDARY, "Compartir enlace", into,
            "Envía el enlace público con otra app") { transcriptActions.shareLink(url, TranscriptMarkdown.subject(title)) }
        action(OrbitaButton.DANGER_QUIET, "Desactivar enlace…", into,
            "Deja de dar acceso público a esta transcripción") {
            if (sessions.current() != cal.session || sharing) return@action
            dialog(danger = true).setTitle("¿Desactivar el enlace público?")
                .setMessage("Quien tenga el enlace dejará de poder abrir esta transcripción. " +
                    "Las copias que ya hayan descargado no se pueden recuperar.")
                .setNegativeButton("Cancelar", null)
                .setPositiveButton("Desactivar") { _, _ -> revokeShareLink(cal, meetingId, recordingId) }
                .showFor(cal)
        }
    }

    private fun createShareLink(cal: AccountCalendar, meetingId: String, recordingId: String, title: String) {
        shareRequest(cal, "No se pudo crear el enlace", done = { stored ->
            transcriptActions.shareLink(stored.getString("url"), TranscriptMarkdown.subject(title))
        }) { cal.shareLinks.create(meetingId, recordingId, ZoneId.systemDefault().id, request = it) }
    }

    private fun replaceAndCreateShareLink(cal: AccountCalendar, meetingId: String, recordingId: String,
                                          title: String, activeShareIds: List<String>) {
        shareRequest(cal, "No se pudo crear el enlace", done = { stored ->
            transcriptActions.shareLink(stored.getString("url"), TranscriptMarkdown.subject(title))
        }) { cal.shareLinks.replaceRemoteAndCreate(meetingId, recordingId, ZoneId.systemDefault().id, activeShareIds, request = it) }
    }

    private fun revokeShareLink(cal: AccountCalendar, meetingId: String, recordingId: String) {
        shareRequest(cal, "No se pudo desactivar el enlace", done = { message("Enlace desactivado.") }) {
            cal.shareLinks.revoke(meetingId, recordingId, request = it)
        }
    }

    /** One request about a share link, off the main thread, against the session that asked for it. */
    private fun <T> shareRequest(cal: AccountCalendar, failure: String, done: (T) -> Unit,
                                 call: ((String, String, JSONObject?, ByteArray?) -> JSONObject) -> T) {
        val session = cal.session
        if (sessions.current() != session || sharing) return
        sharing = true
        render()
        auth.execute {
            val result = runCatching {
                call { path, method, body, bytes ->
                    if (sessions.current()?.token != session.token) throw java.io.IOException("Session changed")
                    AccountTransport.request(session.origin, path, method, session.token, body, bytes)
                }
            }
            runOnUiThread {
                sharing = false
                if (isFinishing || isDestroyed) return@runOnUiThread
                if (sessions.current() != session) { render(); return@runOnUiThread }
                result.onSuccess { done(it) }.onFailure { error ->
                    if (error is AccountHttpError && error.status == 401) sessions.logout(session, false)
                    message(if (error is AccountHttpError) "$failure (HTTP ${error.status})."
                        else "$failure. Revisa la conexión e inténtalo de nuevo.")
                }
                render()
            }
        }
    }

    /** Keep Android's selectable text layout bounded even for multi-megabyte archive transcripts. */
    private fun showTranscriptPage(text: String) {
        val pageSize = 16_000
        val lastPage = (text.length - 1).coerceAtLeast(0) / pageSize
        transcriptPage = transcriptPage.coerceIn(0, lastPage)
        fun boundary(n: Int): Int {
            val i = (n * pageSize).coerceAtMost(text.length)
            return if (i in 1 until text.length && text[i].isLowSurrogate()) i - 1 else i
        }
        if (lastPage > 0) {
            add(ui.muted("Página ${transcriptPage + 1} de ${lastPage + 1}"))
            if (transcriptPage > 0) action(OrbitaButton.TEXT, "Página anterior") { transcriptPage--; render() }
        }
        add(transcript(text.substring(boundary(transcriptPage), boundary(transcriptPage + 1))))
        if (transcriptPage < lastPage) action(OrbitaButton.SECONDARY, "Página siguiente") { transcriptPage++; render() }
    }

    private fun showRemoteTranscript(cal: AccountCalendar, meetingId: String, recording: JSONObject, into: LinearLayout,
                                     display: (String) -> Unit = { add(transcript(it), into) }) {
        val recordingId = recording.getString("id")
        val key = cal.session.scope + "/" + recordingId.lowercase(java.util.Locale.ROOT) + "/" + recording.optNullableString("sha256").orEmpty()
        val state = transcriptLoads[key]
        if (state is TranscriptLoad.Loaded) { display(state.text); return }
        cal.cachedTranscript(recording)?.let {
            if (transcriptLibrary) { transcriptLoads.clear(); transcriptLoads[key] = TranscriptLoad.Loaded(it) }
            display(it)
            return
        }
        when (state) {
            null, TranscriptLoad.Loading -> {
                if (state == null) loadTranscript(cal, meetingId, recordingId, key)
                add(ui.muted("Cargando transcripción…").apply { accessibilityLiveRegion = View.ACCESSIBILITY_LIVE_REGION_POLITE }, into)
            }
            TranscriptLoad.Missing -> add(ui.muted("Esta grabación no tiene transcripción guardada."), into)
            is TranscriptLoad.Failed -> {
                add(ui.status(state.reason, OrbitaColors.DANGER_TEXT), into)
                action(OrbitaButton.TEXT, "Reintentar transcripción", into) { transcriptLoads.remove(key); render() }
            }
            is TranscriptLoad.Loaded -> Unit
        }
    }

    private fun loadTranscript(cal: AccountCalendar, meetingId: String, recordingId: String, key: String) {
        val session = cal.session
        transcriptLoads[key] = TranscriptLoad.Loading
        auth.execute {
            val result = runCatching {
                cal.loadTranscript(meetingId, recordingId) { path ->
                    if (sessions.current()?.token != session.token) throw java.io.IOException("Session changed")
                    AccountTransport.requestText(session.origin, path, session.token)
                }
            }
            runOnUiThread {
                if (isFinishing || isDestroyed) return@runOnUiThread
                if (sessions.current() != session) { transcriptLoads.remove(key); render(); return@runOnUiThread }
                result.onSuccess { text ->
                    transcriptLoads[key] = text?.let(TranscriptLoad::Loaded) ?: TranscriptLoad.Missing
                }.onFailure { error ->
                    if (error is AccountHttpError && error.status == 401) sessions.logout(session, false)
                    transcriptLoads[key] = TranscriptLoad.Failed(if (error is AccountHttpError)
                        "No se pudo cargar la transcripción (HTTP ${error.status})." else "No se pudo cargar la transcripción. Revisa la conexión.")
                }
                render()
            }
        }
    }

    private fun confirmAccountDeletion(cal: AccountCalendar) {
        val typed = input("Escribe $ACCOUNT_DELETION_CONFIRMATION").apply {
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_FLAG_CAP_CHARACTERS
        }
        if (sessions.current() != cal.session) return
        val dialog = dialog(danger = true).setTitle("¿Eliminar esta cuenta de Imba Context?")
            .setMessage("Se borran para siempre las reuniones, transcripciones y audios de la cuenta en el servicio, " +
                "y se cierra la sesión en todos tus dispositivos. No se puede deshacer. Las grabaciones de este teléfono " +
                "pasan a tu biblioteca personal.\n\nEscribe $ACCOUNT_DELETION_CONFIRMATION para confirmar.")
            .setView(ui.fields(ui.field("Confirmación", typed))).setNegativeButton("Cancelar", null)
            .setPositiveButton("Eliminar cuenta") { _, _ ->
                if (isAccountDeletionConfirmed(typed.text.toString())) deleteAccount(cal)
                else message("Escribe $ACCOUNT_DELETION_CONFIRMATION para eliminar la cuenta.")
            }.create()
        projectDialogs[dialog] = cal.session
        dialog.setOnDismissListener { projectDialogs.remove(dialog) }
        dialog.setOnShowListener {
            ui.styleDialog(dialog, danger = true)
            val confirm = dialog.getButton(AlertDialog.BUTTON_POSITIVE)
            confirm.isEnabled = false
            typed.addTextChangedListener(object : android.text.TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
                override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
                override fun afterTextChanged(s: android.text.Editable?) {
                    confirm.isEnabled = isAccountDeletionConfirmed(s?.toString().orEmpty())
                }
            })
        }
        dialog.show()
    }

    private fun deleteAccount(cal: AccountCalendar) {
        val session = cal.session
        if (deleting || sessions.current()?.token != session.token) return
        deleting = true
        status = "Eliminando cuenta…"
        render()
        AccountSync.deleteAccount(applicationContext, session) { error -> runOnUiThread {
            deleting = false
            val deleted = error == null || error is LocalWipeIncomplete
            if (deleted) {
                player?.release(); player = null
                (cal.media.activeRecording() ?: MobileMeetingStore(this, personalOwnerScope = session.scope).activeRecording())
                    ?.let { MeetingRecordingService.requestStop(this, it.id, "user") }
                AccountSyncJob.periodic(this, false)
                transcriptLoads.keys.removeAll { it.startsWith(session.scope + "/") }
                selected = null
            }
            status = when {
                error == null -> "Cuenta eliminada. Las grabaciones de este teléfono pasan a tu biblioteca personal."
                error is LocalWipeIncomplete -> "Cuenta eliminada. Algunos datos guardados en este teléfono no se pudieron borrar."
                error is AccountHttpError && error.reason == "deletion_disabled" ->
                    "Este servidor no permite eliminar cuentas. No se cambió nada."
                error is AccountHttpError && error.status == 401 -> "La sesión expiró. Vuelve a entrar para continuar."
                error is AccountHttpError -> "No se pudo eliminar la cuenta (HTTP ${error.status}). No se cambió nada."
                else -> "No se pudo eliminar la cuenta. Revisa la conexión; no se cambió nada."
            }
            message(status)
            if (!isFinishing && !isDestroyed) render()
        } }
    }

    private fun playLocalFile(cal: AccountCalendar, file: java.io.File) {
        playbackGeneration++
        playAudio(cal) { setDataSource(file.absolutePath) }
    }

    private fun playAccountAudio(cal: AccountCalendar, meetingId: String, row: JSONObject) {
        if (sessions.current() != cal.session) return
        val ticket = ++playbackGeneration
        val stamp = sessions.activeStamp()
        message("Cargando audio de tu cuenta…")
        auth.execute {
            // The name is unlinked immediately; logout, failure or process death cannot leave an audible cache file.
            val result = runCatching {
                val file = java.io.File.createTempFile("imba-context-audio-", ".tmp", cacheDir)
                val handle = java.io.RandomAccessFile(file, "rw")
                try {
                    check(file.delete())
                    val output = java.nio.channels.Channels.newOutputStream(handle.channel)
                    AccountTransport.readAudio(cal.session, meetingId, row.getString("id"), row.getString("audioSha256"), output) {
                        ticket == playbackGeneration && sessions.activeStamp() == stamp
                    }
                    handle.seek(0)
                    handle
                } catch (error: Exception) { handle.close(); file.delete(); throw error }
            }
            runOnUiThread {
                result.onSuccess { handle -> handle.use {
                    if (ticket == playbackGeneration && active && selected == meetingId && sessions.current() == cal.session)
                        playAudio(cal) { setDataSource(it.fd) }
                } }.onFailure { error ->
                    if (ticket == playbackGeneration && active && sessions.current() == cal.session) {
                        message(if (error is AccountHttpError && error.status == 410) "El audio ya no está en tu cuenta."
                            else "No se pudo cargar el audio. Comprueba la conexión y vuelve a intentarlo.")
                    }
                }
            }
        }
    }

    private fun playAudio(cal: AccountCalendar, source: android.media.MediaPlayer.() -> Unit) {
        if (sessions.current()?.token != cal.session.token) return
        player?.release()
        val audio = android.media.MediaPlayer()
        player = audio
        runCatching {
            audio.source()
            audio.setOnPreparedListener { if (active && player === it && sessions.current() == cal.session) it.start() }
            audio.setOnCompletionListener { it.release(); if (player === it) player = null }
            audio.setOnErrorListener { failed, _, _ ->
                failed.release(); if (player === failed) player = null
                message("No se pudo reproducir la grabación."); true
            }
            audio.prepareAsync()
        }.onFailure { audio.release(); player = null; message("No se pudo reproducir la grabación.") }
    }

    private fun requeueRecording(cal: AccountCalendar, meetingId: String, recordingId: String) {
        val session = cal.session
        auth.execute {
            val result = runCatching {
                cal.requeueRemoteRecording(meetingId, recordingId) { path, method, body, bytes ->
                    if (sessions.current()?.token != session.token) throw java.io.IOException("Session changed")
                    AccountTransport.request(session.origin, path, method, session.token, body, bytes)
                }
            }
            runOnUiThread {
                if (isFinishing || isDestroyed) return@runOnUiThread
                result.onSuccess { updated ->
                    message(if (updated != null) "Transcripción puesta en cola nuevamente." else "Esta grabación ya está en proceso.")
                }.onFailure { error ->
                    if (error is AccountHttpError && error.status == 401) sessions.logout(session, false)
                    message(if (error is AccountHttpError) "No se pudo reintentar la transcripción (HTTP ${error.status})."
                        else "No se pudo reintentar la transcripción. Revisa la conexión e inténtalo de nuevo.")
                }
                render(); sync()
            }
        }
    }

    private fun discardRecording(cal: AccountCalendar, meetingId: String, recordingId: String) {
        val session = cal.session
        auth.execute {
            val result = runCatching {
                cal.discardRemoteRecording(meetingId, recordingId) { path, method, body, bytes ->
                    if (sessions.current()?.token != session.token) throw java.io.IOException("Session changed")
                    AccountTransport.request(session.origin, path, method, session.token, body, bytes)
                }
            }
            runOnUiThread {
                if (isFinishing || isDestroyed) return@runOnUiThread
                result.onSuccess { discarded ->
                    message(if (discarded) "Grabación descartada." else "Esta grabación aún se está procesando y no se puede descartar.")
                }.onFailure { error ->
                    if (error is AccountHttpError && error.status == 401) sessions.logout(session, false)
                    message(if (error is AccountHttpError) "No se pudo descartar la grabación (HTTP ${error.status})."
                        else "No se pudo descartar la grabación. Revisa la conexión e inténtalo de nuevo.")
                }
                render(); sync()
            }
        }
    }

    private fun changed() {
        // Projects retry here and in the signed-in periodic sync. Editing a name does not wake the audio outbox.
        if (!projectsOpen) AccountSyncJob.schedule(this)
        render(); sync()
    }
    private fun sync() {
        if (syncing) return
        syncing = true
        val expected = sessions.current()
        val finished: (Exception?) -> Unit = { error -> runOnUiThread {
            syncing = false
            if (sessions.current() != expected && !(error is AccountHttpError && error.status == 401)) { render(); return@runOnUiThread }
            if (!active) return@runOnUiThread
            status = when (error) {
                null -> if (sessions.current() != null) AgendaCopy.syncedAt(java.time.LocalTime.now()) else ""
                is AccountHttpError -> if (error.status == 401) { player?.release(); player = null; "La sesión expiró. Vuelve a entrar para continuar." } else "Sincronización en pausa (HTTP ${error.status}). Los cambios se quedan en este teléfono."
                is ScheduleCheckUnavailable -> "Sincronizado, salvo una reunión: no se pudo verificar su horario en tus calendarios. Ábrela para revisarla."
                // Only a real connectivity failure may say "connection"; a service that cannot be
                // reached with the network up is a different thing to go and look at.
                else -> if (isOfflineFailure(error)) "Sincronización en pausa. Los cambios en cola se reintentan cuando haya conexión."
                    else "No se pudo contactar el servicio de Imba Context. Los cambios se quedan en este teléfono y se reintentan solos."
            }
            render()
        } }
        if (projectsOpen && expected != null) AccountSync.refreshProjects(applicationContext, expected, finished)
        else AccountSync.run(applicationContext, finished)
    }
    private fun showAccountProjects(cal: AccountCalendar) {
        add(ui.title("Proyectos de la cuenta"))
        add(ui.muted(cal.session.origin))
        if (status.isNotBlank()) add(ui.message(status))
        if (!cal.features().projectSync) {
            add(ui.muted("Los cambios quedan en este teléfono hasta que el servidor confirme que admite proyectos."))
        }
        action(OrbitaButton.PRIMARY, "Nuevo proyecto de la cuenta") { projectNameDialog(cal) }
        action(OrbitaButton.SECONDARY, "Copiar un proyecto de este teléfono…") {
            val names = (LocalStore(this).projects() + MobileMeetingStore(this).list().mapNotNull { it.projectName }).distinct().sorted()
            if (names.isEmpty()) message("No hay proyectos locales para copiar.")
            else dialog().setTitle("Elige un nombre para copiar a la cuenta").setItems(names.toTypedArray()) { _, i ->
                projectNameDialog(cal, initialName = names[i])
            }.setNegativeButton("Cancelar", null).showFor(cal)
        }
        action(OrbitaButton.SECONDARY, "Sincronizar ahora") { sync() }
        if (cal.features().isSharedProjectsActive(LocalStore(this, cal.session.scope).localSharedProjectsPreview)) {
            action(OrbitaButton.SECONDARY, "Aceptar invitación a proyecto…") { acceptInvitationDialog(cal) }
        }
        val rows = cal.projectSummary().objects()
        if (rows.isEmpty()) add(ui.muted("Aún no hay proyectos de esta cuenta en el teléfono."))
        for (row in rows) {
            val card = ui.card()
            add(ui.text(row.getString("name"), 16f, face = ui.medium, lineSp = 22f), card)
            if (row.optBoolean("archived")) add(ui.muted("Archivado"), card)
            if (row.has("problem")) {
                add(ui.muted(when (row.getString("problem")) {
                    "archived_project" -> "Ya hay un proyecto archivado con ese nombre. Puedes restaurarlo o elegir otro nombre."
                    "name_taken" -> "Otro proyecto de la cuenta ya tiene ese nombre."
                    "project_in_use" -> "Todavía hay reuniones vinculadas. Reasígnalas antes de eliminar el proyecto."
                    "revision_conflict", "not_found" -> "El proyecto cambió en otro dispositivo."
                    else -> "El servidor rechazó este cambio."
                }), card)
                action(OrbitaButton.SECONDARY, "Descartar mi cambio pendiente", card) {
                    if (sessions.current() == cal.session) {
                        cal.projectRegistry.discardConflict(UUID.fromString(row.getString("id"))); changed()
                    }
                }
            } else if (row.optBoolean("pending")) {
                add(ui.muted(if (row.optBoolean("pendingDelete")) "Eliminación pendiente" else "Pendiente de sincronizar"), card)
            } else action(OrbitaButton.TEXT, "Administrar", card, "Administrar " + row.getString("name")) { manageProject(cal, row) }
            val local = LocalStore(this, cal.session.scope)
            val pendingInvites = local.projectSetupPendingInvites(row.getString("id"))
            val uncertainInvites = local.projectSetupUncertainInvites(row.getString("id"))
            val inviteName = local.projectSetupInviteName(row.getString("id"))
            if (pendingInvites.isNotEmpty() && inviteName != null && cal.features().sharedProjects) {
                add(ui.muted("Invitaciones pendientes: " + pendingInvites.sorted().joinToString(", ")), card)
                if (uncertainInvites.isNotEmpty()) add(ui.muted("Revisa en Equipo antes de volver a invitar: " + uncertainInvites.sorted().joinToString(", ")), card)
                if ((pendingInvites - uncertainInvites).isNotEmpty()) {
                    action(OrbitaButton.SECONDARY, "Reintentar invitaciones pendientes", card) {
                        sendFirstInvitations(cal, UUID.fromString(row.getString("id")), inviteName)
                    }
                }
            }
            add(card)
        }
        if (promptNewProject) { promptNewProject = false; projectNameDialog(cal) }
        projectToOpen?.let { target ->
            val row = rows.firstOrNull { it.getString("id") == target }
            if (row != null) {
                projectToOpen = null
                if (!row.optBoolean("pending")) manageProject(cal, row)
            }
        }
    }

    private fun projectNameDialog(cal: AccountCalendar, row: JSONObject? = null, initialName: String = "") {
        val dialogStamp = sessions.activeStamp() ?: return
        val selectedPeople = linkedSetOf<String>()
        val dialogOpen = AtomicBoolean(true)
        val gmailGeneration = AtomicInteger()
        val builder = projectNameForm(this, ui, row?.getString("name"), initialName, cal.cached(), selectedPeople,
            canInvite = cal.features().projectSync && cal.features().sharedProjects,
            isCurrent = { dialogOpen.get() && sessions.activeStamp() == dialogStamp && sessions.current() == cal.session },
            save = { name, selected ->
                runCatching {
                    if (row == null) {
                        val projectId = cal.createRegistryProject(name).toString()
                        if (selected.isNotEmpty()) {
                            val local = LocalStore(this, cal.session.scope)
                            local.saveProjectSetupPeople(projectId, local.projectSetupPeople(projectId) + selected)
                        }
                    } else cal.projectRegistry.edit(UUID.fromString(row.getString("id")), row.getInt("revision"), name = name)
                    changed()
                }.onFailure { message(it.message ?: "No se pudo guardar el proyecto.") }
            },
            invite = invite@{ name, selected ->
                val stamp = sessions.activeStamp() ?: return@invite
                if (sessions.current() != cal.session || selected.isEmpty()) {
                    message("Selecciona al menos una persona."); return@invite
                }
                runCatching {
                    val clean = AccountProjectRegistry.validName(name)
                    val projectId = cal.projectRegistry.createDistinct(clean)
                    val local = LocalStore(this, cal.session.scope)
                    local.saveProjectSetupPeople(projectId.toString(), selected)
                    local.saveProjectSetupPendingInvites(projectId.toString(), clean, selected)
                    sendFirstInvitations(cal, projectId, clean, stamp)
                    render()
                }.onFailure { message(it.message ?: "No se pudo crear el proyecto.") }
            }, ownerEmail = cal.session.email, linkedEmails = LinkedGoogleCalendars(this, cal.session.scope).emails().toSet(),
            gmailSearch = { name, deliver ->
                val generation = gmailGeneration.incrementAndGet()
                startGmailSuggestions(cal, name, { dialogOpen.get() && gmailGeneration.get() == generation }, deliver)
            },
            gmailRememberedSearch = { name, deliver ->
                val generation = gmailGeneration.incrementAndGet()
                rememberedGmailSuggestions(cal, name, { dialogOpen.get() && gmailGeneration.get() == generation }, deliver)
            })
        if (sessions.current() != cal.session) return
        val dialog = builder.create()
        projectDialogs[dialog] = cal.session
        dialog.setOnDismissListener {
            dialogOpen.set(false)
            afterCalendarLink = null
            projectDialogs.remove(dialog)
        }
        dialog.show()
    }

    private fun sendFirstInvitations(cal: AccountCalendar, id: UUID, name: String, stamp: String? = sessions.activeStamp()) {
        if (stamp == null || sessions.current() != cal.session) return
        val local = LocalStore(this, cal.session.scope)
        val request = { path: String, method: String, body: JSONObject?, bytes: ByteArray? ->
            check(sessions.activeStamp() == stamp && sessions.current() == cal.session) { "La sesión cambió." }
            AccountTransport.request(cal.session.origin, path, method, cal.session.token, body, bytes).also {
                check(sessions.activeStamp() == stamp && sessions.current() == cal.session) { "La sesión cambió." }
            }
        }
        auth.execute {
            val outcome = runCatching {
                ProjectFirstInvitations(cal.projectRegistry, cal.session.userId, request,
                    pending = { local.projectSetupPendingInvites(id.toString()) },
                    complete = { email ->
                        check(sessions.withCurrent(stamp, cal.session) {
                            local.completeProjectSetupInvite(id.toString(), email); true
                        }) { "La sesión cambió." }
                    }, revision = { local.projectSetupInviteRevision(id.toString()) },
                    acknowledgeRevision = { revision ->
                        check(sessions.withCurrent(stamp, cal.session) {
                            local.saveProjectSetupInviteRevision(id.toString(), revision); true
                        }) { "La sesión cambió." }
                    }, uncertain = { local.projectSetupUncertainInvites(id.toString()) },
                    markUncertain = { email ->
                        check(sessions.withCurrent(stamp, cal.session) {
                            local.markProjectSetupInviteUncertain(id.toString(), email); true
                        }) { "La sesión cambió." }
                    }).run(id, name)
            }
            runOnUiThread {
                if (isFinishing || isDestroyed || sessions.activeStamp() != stamp || sessions.current() != cal.session) return@runOnUiThread
                val left = local.projectSetupPendingInvites(id.toString())
                val failure = outcome.exceptionOrNull()
                if (outcome.isSuccess && left.isEmpty()) message("Proyecto creado. Invitaciones listas.")
                else if (failure is AccountHttpError && failure.reason == "name_taken")
                    message("Ya existe otro proyecto con ese nombre. No se enviaron invitaciones; crea otro proyecto con un nombre distinto.")
                else if (local.projectSetupUncertainInvites(id.toString()).isNotEmpty())
                    message("Hay invitaciones por revisar en Equipo; no se volverán a enviar automáticamente.")
                else message("Quedan invitaciones pendientes. Revisa el proyecto y toca Reintentar.")
                render()
            }
        }
    }

    private fun manageProject(cal: AccountCalendar, row: JSONObject) {
        val id = UUID.fromString(row.getString("id"))
        val revision = row.getInt("revision")
        val archived = row.getBoolean("archived")
        val archiveLabel = if (archived) "Restaurar" else "Archivar"
        val sharedEnabled = cal.features().isSharedProjectsActive(LocalStore(this, cal.session.scope).localSharedProjectsPreview)
        val options = buildList {
            if (sharedEnabled) add("Equipo, invitaciones y contexto…")
            add("Cambiar nombre")
            add(archiveLabel)
            add("Eliminar proyecto vacío…")
        }
        dialog().setTitle(row.getString("name")).setItems(options.toTypedArray()) { _, rawChoice ->
            if (sessions.current() != cal.session) return@setItems
            val choice = if (sharedEnabled) rawChoice - 1 else rawChoice
            when (choice) {
                -1 -> openSharedProjectDialog(cal, id.toString(), row.getString("name"))
                0 -> projectNameDialog(cal, row)
                1 -> safely { cal.projectRegistry.edit(id, revision, archived = !archived); changed() }
                2 -> dialog(true).setTitle("¿Eliminar este proyecto de la cuenta?")
                    .setMessage("Se quitará de todos tus dispositivos si no tiene reuniones vinculadas. Los proyectos locales se conservan.")
                    .setNegativeButton("Cancelar", null).setPositiveButton("Eliminar") { _, _ ->
                        if (sessions.current() == cal.session) safely { cal.projectRegistry.edit(id, revision, delete = true); changed() }
                    }.showFor(cal)
            }
        }.setNegativeButton("Cerrar", null).showFor(cal)
    }

    private fun sharedMeetingVisibilityCard(cal: AccountCalendar, projectId: String, meetingId: String) {
        val repo = boundSharedProjectRepository(this, sessions, cal.session, sessions.activeStamp())
        val cached = repo.cachedMeetingVisibility(projectId, meetingId)
        val card = ui.card()
        add(ui.eyebrow("Proyecto compartido").apply { layoutParams = ui.params(bottom = 4) }, card)
        val audienceLabel = (cached?.audienceNature ?: CalendarAudienceNature.UNKNOWN).labelEs
        val isPrivateOverride = cached?.isPrivateOverride == true
        add(ui.muted("Señal de calendario: $audienceLabel", 14f), card)
        val buttonLabel = if (isPrivateOverride) "Mantener privada (excepción): Activa" else "Mantener privada (excepción)"
        action(if (isPrivateOverride) OrbitaButton.PRIMARY else OrbitaButton.SECONDARY, buttonLabel, card) {
            val nextMode = if (isPrivateOverride) MeetingVisibilityMode.PROJECT_SHARED else MeetingVisibilityMode.PRIVATE_OVERRIDE
            auth.execute {
                val res = runCatching { repo.setMeetingVisibility(projectId, meetingId, nextMode) }
                runOnUiThread {
                    if (isFinishing || isDestroyed || sessions.current() != cal.session) return@runOnUiThread
                    res.onSuccess {
                        message(if (it.isPrivateOverride) "Reunión marcada como privada (excepción)." else "Visibilidad actualizada.")
                        render()
                    }.onFailure { err ->
                        if (err is AccountHttpError && (err.purgeCaches || err.reason == "membership_revoked")) {
                            message("Se revocó tu acceso a este proyecto compartido.")
                        } else {
                            message(err.message ?: "No se pudo actualizar la visibilidad.")
                        }
                        render()
                    }
                }
            }
        }
        if (cached == null) {
            action(OrbitaButton.TEXT, "Actualizar visibilidad y señal", card) {
                auth.execute {
                    val res = runCatching { repo.getMeetingVisibility(projectId, meetingId) }
                    runOnUiThread {
                        if (!isFinishing && !isDestroyed && sessions.current() == cal.session) {
                            res.onFailure { err ->
                                if (err is AccountHttpError && (err.purgeCaches || err.reason == "membership_revoked")) {
                                    message("Se revocó tu acceso a este proyecto compartido.")
                                }
                            }
                            render()
                        }
                    }
                }
            }
        }
        add(card)
    }

    private fun acceptInvitationDialog(cal: AccountCalendar) {
        val tokenInput = input("Código o token de invitación")
        dialog().setTitle("Aceptar invitación").setView(ui.fields(ui.field("Token de invitación", tokenInput)))
            .setNegativeButton("Cancelar", null)
            .setPositiveButton("Aceptar") { _, _ ->
                val token = tokenInput.text.toString().trim()
                if (token.isEmpty()) { message("Ingresa un token válido."); return@setPositiveButton }
                val repo = boundSharedProjectRepository(this, sessions, cal.session, sessions.activeStamp())
                auth.execute {
                    val res = runCatching {
                        val accepted = repo.acceptInvitation(token)
                        val joinedId = accepted.optNullableString("projectId")
                        val joinedName = if (accepted.optString("status") != "pending_approval" && joinedId != null) {
                            runCatching { repo.membershipsOfMine().firstOrNull { it.projectId == joinedId }?.projectName }.getOrNull()
                        } else null
                        accepted to joinedName
                    }
                    runOnUiThread {
                        if (isFinishing || isDestroyed || sessions.current() != cal.session) return@runOnUiThread
                        res.onSuccess { (accepted, joinedName) ->
                            val pendingApproval = accepted.optString("status") == "pending_approval"
                            message(if (pendingApproval) "Solicitud enviada. El dueño debe aprobarla."
                                else "Te uniste a ${joinedName ?: "el proyecto"}.")
                            sync()
                            if (!pendingApproval) sharedProjectsWithMeDialog(cal, focusProjectId = accepted.optNullableString("projectId"))
                        }.onFailure { message(it.message ?: "No se pudo aceptar la invitación.") }
                    }
                }
            }.showFor(cal)
    }

    private fun pendingProjectInvitationsDialog(cal: AccountCalendar) {
        val repo = boundSharedProjectRepository(this, sessions, cal.session, sessions.activeStamp())
        auth.execute {
            val result = runCatching { repo.pendingInvitations() }
            runOnUiThread {
                if (isFinishing || isDestroyed || sessions.current() != cal.session) return@runOnUiThread
                result.onSuccess { invitations ->
                    if (invitations.isEmpty()) {
                        dialog().setTitle("Invitaciones de proyecto").setMessage("No hay invitaciones pendientes para esta cuenta.")
                            .setNeutralButton("Ingresar código o enlace…") { _, _ -> acceptInvitationDialog(cal) }
                            .setPositiveButton("Cerrar", null).showFor(cal)
                    } else {
                        val labels = invitations.map { item ->
                            "${item.displayTitle}\n${if (item.sharesMeetings) "El equipo ya compartió reuniones de este proyecto." else "El equipo todavía no ha compartido reuniones."}" +
                                if (item.requiresApproval) "\nEl dueño debe aprobar tu solicitud." else ""
                        }.toTypedArray()
                        dialog().setTitle("Invitaciones de proyecto").setItems(labels) { _, index ->
                            val selected = invitations[index]
                            dialog().setTitle("¿Unirte a ${selected.projectName}?")
                                .setMessage("Tu rol será ${selected.role}. ${if (selected.sharesMeetings) "Ya hay reuniones compartidas." else "Todavía no hay reuniones compartidas."} ${if (selected.requiresApproval) "El dueño deberá aprobar tu solicitud." else "Al aceptar, verás solo los datos que el dueño haya compartido contigo."}")
                                .setNegativeButton("Ahora no", null)
                                .setPositiveButton("Aceptar invitación") { _, _ ->
                                    auth.execute {
                                        val accepted = runCatching { repo.acceptPendingInvitation(selected.invitationId) }
                                        runOnUiThread {
                                            if (isFinishing || isDestroyed || sessions.current() != cal.session) return@runOnUiThread
                                            accepted.onSuccess {
                                                val pendingApproval = it.optString("status") == "pending_approval"
                                                message(if (pendingApproval) "Solicitud enviada. El dueño debe aprobarla." else "Te uniste a ${selected.projectName}.")
                                                if (!pendingApproval) sharedProjectsWithMeDialog(cal, focusProjectId = selected.projectId)
                                            }.onFailure { error -> message(error.message ?: "No se pudo aceptar la invitación.") }
                                        }
                                    }
                                }.showFor(cal)
                        }.setNeutralButton("Ingresar código o enlace…") { _, _ -> acceptInvitationDialog(cal) }
                            .setNegativeButton("Cerrar", null).showFor(cal)
                    }
                }.onFailure { error -> message(error.message ?: "No se pudieron cargar las invitaciones.") }
            }
        }
    }

    private fun sharedProjectsWithMeDialog(cal: AccountCalendar, focusProjectId: String? = null) {
        val repo = boundSharedProjectRepository(this, sessions, cal.session, sessions.activeStamp())
        auth.execute {
            val result = runCatching { repo.membershipsOfMine() }
            runOnUiThread {
                if (isFinishing || isDestroyed || sessions.current() != cal.session) return@runOnUiThread
                result.onSuccess { memberships ->
                    val focused = focusProjectId?.let { id -> memberships.firstOrNull { it.projectId == id && it.status == "active" } }
                    if (focused != null) {
                        openIncomingSharedMeetings(cal, repo, focused)
                        return@onSuccess
                    }
                    if (memberships.isEmpty()) {
                        dialog().setTitle("Proyectos compartidos conmigo").setMessage("Los proyectos que aceptes aparecerán aquí.")
                            .setPositiveButton("Cerrar", null).showFor(cal)
                    } else {
                        val labels = memberships.map { row ->
                            "${row.displayTitle}\n${if (row.status == "active") "Abierto para ti · ${row.role}" else "Esperando aprobación del dueño"}"
                        }.toTypedArray()
                        dialog().setTitle("Proyectos compartidos conmigo").setItems(labels) { _, index ->
                            val selected = memberships[index]
                            if (selected.status != "active") {
                                dialog().setTitle(selected.projectName).setMessage("El dueño aún debe aprobar tu acceso.")
                                    .setPositiveButton("Cerrar", null).showFor(cal)
                            } else openIncomingSharedMeetings(cal, repo, selected)
                        }.setNegativeButton("Cerrar", null).showFor(cal)
                    }
                }.onFailure { error -> message(error.message ?: "No se pudieron cargar tus proyectos compartidos.") }
            }
        }
    }

    private fun openIncomingSharedMeetings(cal: AccountCalendar, repo: SharedProjectRepository, project: IncomingProjectMembership) {
        auth.execute {
            val result = runCatching { repo.sharedMeetings(project.projectId, project.ownerUserId) }
            runOnUiThread {
                if (isFinishing || isDestroyed || sessions.current() != cal.session) return@runOnUiThread
                result.onSuccess { meetings ->
                    if (meetings.isEmpty()) {
                        dialog().setTitle(project.projectName).setMessage("Todavía no hay reuniones compartidas contigo.")
                            .setPositiveButton("Cerrar", null).showFor(cal)
                    } else {
                        dialog().setTitle(project.projectName).setItems(meetings.map { it.displayTitle }.toTypedArray()) { _, index ->
                            val chosen = meetings[index]
                            auth.execute {
                                val detail = runCatching { repo.sharedMeeting(project.projectId, project.ownerUserId, chosen.meetingId) }
                                runOnUiThread {
                                    if (isFinishing || isDestroyed || sessions.current() != cal.session) return@runOnUiThread
                                    detail.onSuccess { item ->
                                        val content = buildString {
                                            item.summaryMd?.takeIf { it.isNotBlank() }?.let { append(it).append("\n\n") }
                                            append(item.transcriptText)
                                        }
                                        dialog().setTitle(item.title).setMessage(content.ifBlank { "No hay transcripción disponible." })
                                            .setPositiveButton("Cerrar", null).showFor(cal)
                                    }.onFailure { error -> message(error.message ?: "Esta reunión ya no está disponible.") }
                                }
                            }
                        }.setNegativeButton("Cerrar", null).showFor(cal)
                    }
                }.onFailure { error -> message(error.message ?: "No se pudieron cargar las reuniones compartidas.") }
            }
        }
    }

    private fun openSharedProjectDialog(cal: AccountCalendar, projectId: String, projectName: String) {
        val repo = boundSharedProjectRepository(this, sessions, cal.session, sessions.activeStamp())
        auth.execute {
            val memberships: SharedProjectMembershipsResponse?
            val autoShare: SharedProjectAutoShare?
            val bundle: SharedProjectBundle?
            try {
                memberships = runCatching { repo.listMemberships(projectId) }
                    .getOrElse { sharedProjectCachedFallback(it) { repo.cachedMemberships(projectId) } }
                autoShare = runCatching { repo.getAutoShare(projectId) }
                    .getOrElse { sharedProjectCachedFallback(it) { repo.cachedAutoShare(projectId) } }
                bundle = runCatching { repo.getBundle(projectId) }
                    .getOrElse { sharedProjectCachedFallback(it) { repo.cachedBundle(projectId) } }
            } catch (err: java.io.IOException) {
                runOnUiThread {
                    if (!isFinishing && !isDestroyed && sessions.current() == cal.session) {
                        message("No se pudo abrir este proyecto compartido.")
                        render()
                    }
                }
                return@execute
            }
            runOnUiThread {
                if (isFinishing || isDestroyed || sessions.current() != cal.session) return@runOnUiThread
                val autoLabel = if (autoShare?.autoShareProjectMeetings == true) "Desactivar auto-compartir" else "Activar auto-compartir"
                val itemsSummary = buildString {
                    append("Contexto: ")
                    append("${bundle?.stakeholderInterviews?.size ?: 0} Entrevista · ")
                    append("${bundle?.technicalDecisions?.size ?: 0} Decisión · ")
                    append("${bundle?.technicalEvidence?.size ?: 0} Evidencia técnica · GitHub")
                }
                val actions = mutableListOf<Pair<String, () -> Unit>>()
                if (memberships?.canContribute == true) actions += autoLabel to {
                    auth.execute {
                        val next = !(autoShare?.autoShareProjectMeetings ?: false)
                        val res = runCatching { repo.setAutoShare(projectId, next) }
                        runOnUiThread {
                            if (!isFinishing && !isDestroyed && sessions.current() == cal.session) {
                                res.onSuccess { message(if (next) "Auto-compartir activado." else "Auto-compartir desactivado.") }
                                    .onFailure { message(it.message ?: "No se pudo actualizar auto-compartir.") }
                            }
                        }
                    }
                }
                if (memberships?.canInvite == true) actions += "Invitar miembro (rol y alcance)…" to {
                    inviteSharedMemberDialog(cal, repo, projectId, memberships)
                }
                if (memberships?.role == SharedProjectRole.OWNER) actions += "Transferir propiedad…" to {
                    transferSharedOwnerDialog(cal, repo, projectId, memberships)
                }
                if (memberships != null && memberships.role != SharedProjectRole.OWNER) actions += "Salir del proyecto…" to {
                    leaveSharedProjectDialog(cal, repo, projectId, memberships)
                }
                val panel = dialog().setTitle(projectName)
                if (actions.isEmpty()) panel.setMessage(itemsSummary)
                else panel.setItems((actions.map { it.first } + itemsSummary).toTypedArray()) { _, index ->
                    actions.getOrNull(index)?.second?.invoke()
                }
                panel.setNegativeButton("Cerrar", null).showFor(cal)
            }
        }
    }

    private fun inviteSharedMemberDialog(cal: AccountCalendar, repo: SharedProjectRepository, projectId: String,
                                         memberships: SharedProjectMembershipsResponse) {
        val emailInput = input("correo@ejemplo.com")
        val roles = SharedProjectRole.INVITABLE
        val scopes = HistoricalScope.entries
        var selectedRole = SharedProjectRole.MEMBER
        var selectedScope = HistoricalScope.FROM_JOIN
        val fields = ui.fields(ui.field("Correo", emailInput))
        val local = LocalStore(this, cal.session.scope)
        val alreadyInvited = memberships.memberships.filter { it.status in setOf("active", "pending_approval") }
            .mapNotNull { it.memberEmail } + memberships.pendingInvitationEmails
        val suggested = (local.projectSetupPeople(projectId) - local.projectSetupInvited(projectId) -
            alreadyInvited.map { it.trim().lowercase() }.toSet()).sorted()
        if (suggested.isNotEmpty()) {
            add(ui.muted("Personas sugeridas. Antes de enviar verás el correo, el rol y el acceso para confirmarlos."), fields)
            for (person in suggested) {
                lateinit var invite: Button
                invite = ui.button(OrbitaButton.SECONDARY, "Invitar a $person…", "Revisar invitación para $person") {
                    if (sessions.current() != cal.session || !invite.isEnabled) return@button
                    invite.isEnabled = false
                    confirmSharedInvitation(cal, repo, projectId, person, SharedProjectRole.MEMBER, HistoricalScope.FROM_JOIN) { success ->
                        if (success) {
                            runCatching { local.markProjectSetupInvited(projectId, person) }
                                .onFailure { message("Invitación creada, pero no se pudo guardar su estado en este teléfono.") }
                            invite.visibility = View.GONE
                        } else invite.isEnabled = true
                    }
                }
                fields.addView(invite)
            }
        }
        dialog().setTitle("Invitar al proyecto")
            .setView(fields)
            .setNegativeButton("Cancelar", null)
            .setNeutralButton("Cambiar rol/alcance") { _, _ ->
                dialog().setTitle("Rol de invitación").setItems(roles.map { it.labelEs }.toTypedArray()) { _, rIdx ->
                    selectedRole = roles[rIdx]
                    dialog().setTitle("Alcance histórico").setItems(scopes.map { it.labelEs }.toTypedArray()) { _, sIdx ->
                        selectedScope = scopes[sIdx]
                        val email = emailInput.text.toString().trim()
                        if (email.isNotEmpty()) confirmSharedInvitation(cal, repo, projectId, email, selectedRole, selectedScope)
                        else message("Ingresa un correo.")
                    }.showFor(cal)
                }.showFor(cal)
            }
            .setPositiveButton("Revisar invitación") { _, _ ->
                val email = emailInput.text.toString().trim()
                if (email.isEmpty()) { message("Ingresa un correo."); return@setPositiveButton }
                confirmSharedInvitation(cal, repo, projectId, email, selectedRole, selectedScope)
            }.showFor(cal)
    }

    /**
     * Nothing is sent from a single tap: every invitation path ends here, on a summary of who receives it,
     * with which role and which part of the project, and an explicit "Enviar invitación". Cancelling (or
     * dismissing) sends nothing and reports `false` so a suggestion button can be used again.
     */
    private fun confirmSharedInvitation(
        cal: AccountCalendar,
        repo: SharedProjectRepository,
        projectId: String,
        email: String,
        role: SharedProjectRole,
        scope: HistoricalScope,
        completion: (Boolean) -> Unit = {},
    ) {
        if (sessions.current() != cal.session) { completion(false); return }
        var sending = false
        val confirm = dialog().setTitle("¿Enviar invitación?")
            .setMessage("Para: $email\nRol: ${role.labelEs}\nAcceso: ${scope.labelEs}\n\nRecibirá una invitación para unirse a este proyecto.")
            .setNegativeButton("Cancelar", null)
            .setPositiveButton("Enviar invitación") { _, _ ->
                if (sessions.current() != cal.session) return@setPositiveButton
                sending = true
                submitSharedInvitation(cal, repo, projectId, email, role, scope, completion)
            }
            .create()
        // Same bookkeeping as showFor, plus giving a suggestion back its button when nothing was sent.
        projectDialogs[confirm] = cal.session
        confirm.setOnDismissListener { projectDialogs.remove(confirm); if (!sending) completion(false) }
        confirm.show()
    }

    private fun submitSharedInvitation(
        cal: AccountCalendar,
        repo: SharedProjectRepository,
        projectId: String,
        email: String,
        role: SharedProjectRole,
        scope: HistoricalScope,
        completion: (Boolean) -> Unit = {},
    ) {
        auth.execute {
            val res = runCatching {
                repo.createInvitation(SharedProjectInvitationRequest(projectId, email, role, scope))
            }
            runOnUiThread {
                if (isFinishing || isDestroyed || sessions.current() != cal.session) { completion(false); return@runOnUiThread }
                res.onSuccess { invitation ->
                    completion(true)
                    if (invitation.token.isBlank()) {
                        message("Invitación creada. La persona puede revisarla en Proyectos con el correo indicado.")
                    } else {
                        val code = ui.text(invitation.token, 15f).apply { setTextIsSelectable(true) }
                        dialog().setTitle("Invitación creada para $email")
                            .setView(ui.fields(ui.muted("La invitación aparecerá en Proyectos al entrar con ese correo. También puedes compartir este código."), code))
                            .setPositiveButton("Cerrar", null).showFor(cal)
                    }
                }.onFailure { message(it.message ?: "No se pudo crear la invitación."); completion(false) }
            }
        }
    }

    private fun transferSharedOwnerDialog(
        cal: AccountCalendar,
        repo: SharedProjectRepository,
        projectId: String,
        memberships: SharedProjectMembershipsResponse?,
    ) {
        val candidates = memberships?.otherActiveMembers.orEmpty()
        if (candidates.isEmpty()) { message("No hay otros miembros activos para transferir la propiedad."); return }
        dialog().setTitle("Transferir propiedad")
            .setItems(candidates.map { it.memberEmail ?: it.memberUserId }.toTypedArray()) { _, idx ->
                val target = candidates[idx]
                auth.execute {
                    val res = runCatching { repo.transferOwnership(projectId, target.memberUserId) }
                    runOnUiThread {
                        if (!isFinishing && !isDestroyed) {
                            res.onSuccess { message("Propiedad transferida."); render() }
                                .onFailure { message(it.message ?: "No se pudo transferir la propiedad.") }
                        }
                    }
                }
            }.setNegativeButton("Cancelar", null).showFor(cal)
    }

    private fun leaveSharedProjectDialog(
        cal: AccountCalendar,
        repo: SharedProjectRepository,
        projectId: String,
        memberships: SharedProjectMembershipsResponse?,
    ) {
        val lastAdmin = memberships?.isLastAdminWithOtherMembers(cal.session.userId) == true
        val warning = buildString {
            if (lastAdmin) {
                append("Aviso: eres el último administrador. Transfiere la propiedad o asigna otro administrador antes de salir.\n\n")
            }
            append("Las exportaciones y archivos .md descargados fuera de la app no se pueden revocar al salir.")
        }
        dialog(danger = true).setTitle("¿Salir del proyecto compartido?")
            .setMessage(warning)
            .setNegativeButton("Cancelar", null)
            .setPositiveButton("Salir") { _, _ ->
                if (lastAdmin) {
                    message("Transfiere la propiedad o asigna otro administrador antes de salir.")
                    return@setPositiveButton
                }
                auth.execute {
                    val res = runCatching { repo.leaveProject(projectId) }
                    runOnUiThread {
                        if (!isFinishing && !isDestroyed) {
                            res.onSuccess { message("Saliste del proyecto compartido."); render() }
                                .onFailure { err ->
                                    val msg = if ((err as? AccountHttpError)?.reason == "last_admin_required") {
                                        "Eres el último administrador. Transfiere la propiedad o asigna otro administrador antes de salir."
                                    } else err.message ?: "No se pudo salir del proyecto."
                                    message(msg)
                                }
                        }
                    }
                }
            }.showFor(cal)
    }

    private fun chooseProject(cal: AccountCalendar, current: AccountProject?, choose: (AccountProject?) -> Unit) {
        val options = (cal.projects() + listOfNotNull(current)).distinctBy { it.id }
        val duplicates = options.groupBy { it.name.lowercase(java.util.Locale.ROOT) }
        val labels = options.map { p ->
            if (duplicates.getValue(p.name.lowercase(java.util.Locale.ROOT)).size > 1) "${p.name} · ${p.id.toString().take(8)}"
            else p.name
        } + listOf("Sin proyecto", "+ Nuevo proyecto")
        dialog().setTitle("Elige un proyecto de la cuenta").setItems(labels.toTypedArray()) { _, i ->
            when {
                i < options.size -> choose(options[i])
                i == options.size -> choose(null)
                else -> {
                    val name = input("Nombre del proyecto").apply { filters = arrayOf(android.text.InputFilter.LengthFilter(120)) }
                    dialog().setTitle("Nuevo proyecto").setView(ui.fields(ui.field("Nombre del proyecto", name)))
                        .setNegativeButton("Cancelar", null)
                        .setPositiveButton("Usar proyecto") { _, _ ->
                            val value = name.text.toString().trim()
                            val project = runCatching { AccountProject(UUID.randomUUID(), value) }.getOrNull()
                            if (project == null) message("Usa un nombre de 1 a 120 caracteres, sin caracteres de control.")
                            else choose(project)
                        }.showFor(cal)
                }
            }
        }.setNegativeButton("Cancelar", null).showFor(cal)
    }
    private fun edit(cal: AccountCalendar, m: JSONObject?, replacingConflict: String? = null) {
        val zone = ZoneId.systemDefault()
        val now = (day?.atTime(java.time.LocalTime.now(zone))?.atZone(zone)?.toInstant() ?: Instant.now())
            .truncatedTo(java.time.temporal.ChronoUnit.MINUTES)
        val title = input("Título de la reunión", m?.getString("title").orEmpty()).apply {
            filters = arrayOf(android.text.InputFilter.LengthFilter(512))
        }
        val link = input("https://…", m?.optNullableString("meetingUrl").orEmpty()).apply {
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_VARIATION_URI
        }
        val start = input("Elige fecha y hora", local(m?.getString("startAt") ?: now.toString()))
        val end = input("Elige fecha y hora", local(m?.getString("endAt") ?: now.plusSeconds(1800).toString()))
        // Fecha y hora se eligen con los selectores del sistema; el texto sigue siendo uuuu-MM-dd HH:mm para guardar.
        pickDateTime(end)
        pickDateTime(start) { before, after ->
            val shown = runCatching { LocalDateTime.parse(end.text.toString(), DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm")) }.getOrNull()
            if (before != null && shown != null) {
                val length = java.time.Duration.between(before, shown)
                if (!length.isNegative && !length.isZero) end.setText(after.plus(length).format(DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm")))
            }
        }
        val initial = AccountProject.read(m?.optJSONObject("project"))
        var chosen = initial
        var selection: ProjectChange? = null
        lateinit var project: Button
        project = ui.button(OrbitaButton.SECONDARY, "Proyecto · " + (chosen?.name ?: "Sin proyecto")) {
            chooseProject(cal, chosen) { next ->
                chosen = next
                selection = if (initial?.id == next?.id) null else ProjectChange(next)
                project.text = "Proyecto · " + (chosen?.name ?: "Sin proyecto")
            }
        }
        val editor = dialog().setTitle(if (m == null) "Nueva reunión" else "Editar reunión")
            .setMessage("Hora local · " + ZoneId.systemDefault())
            .setView(ScrollView(this).apply {
                addView(ui.fields(ui.field("Título", title), ui.field("Inicio", start), ui.field("Fin", end), ui.field("Enlace de reunión HTTPS · opcional", link), project))
            }).setNegativeButton("Cancelar", null)
            .setPositiveButton("Guardar", null).create()
        projectDialogs[editor] = cal.session
        editor.setOnDismissListener { projectDialogs.remove(editor) }
        editor.setOnShowListener {
            ui.styleDialog(editor)
            editor.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener save@ {
                if (sessions.current() != cal.session) { editor.dismiss(); return@save }
                fun instant(field: EditText, previous: String?): Instant {
                    val text = field.text.toString().trim()
                    if (previous != null && text == local(previous)) return Instant.parse(previous)
                    val time = runCatching { LocalDateTime.parse(text, DateTimeFormatter.ofPattern("uuuu-MM-dd HH:mm")
                        .withResolverStyle(java.time.format.ResolverStyle.STRICT)) }.getOrElse { throw IllegalArgumentException() }
                    val offsets = ZoneId.systemDefault().rules.getValidOffsets(time)
                    require(offsets.size == 1) { "Ambiguous or missing local time" }
                    return time.toInstant(offsets.first())
                }
                if (title.text.isBlank()) { title.error = "Escribe un título."; return@save }
                val url = link.text.toString().trim()
                if (url.isNotEmpty() && (url.length > 2048 || safeMeetingUrl(url) == null)) {
                    link.error = "Escribe un enlace HTTPS válido."; return@save
                }
                val from = runCatching { instant(start, m?.getString("startAt")) }.getOrNull()
                val until = runCatching { instant(end, m?.getString("endAt")) }.getOrNull()
                if (from == null) { pickerError(start, "Revisa la fecha y hora de inicio."); return@save }
                if (until == null || until <= from) { pickerError(end, "El fin debe ser posterior al inicio."); return@save }
                val id = m?.getString("id") ?: UUID.randomUUID().toString()
                val frozenTitle = title.text.toString()
                val frozenStart = start.text.toString()
                val frozenEnd = end.text.toString()
                val frozenLink = link.text.toString()
                val frozenProject = selection
                fun stage(accept: Boolean) {
                    if (sessions.current() != cal.session || title.text.toString() != frozenTitle ||
                        start.text.toString() != frozenStart || end.text.toString() != frozenEnd ||
                        link.text.toString() != frozenLink || selection != frozenProject) {
                        message("El cambio ya no coincide. Revisa el horario otra vez."); return
                    }
                    cal.stage(id, frozenTitle, from, until, m?.getInt("revision") ?: 0,
                        false, frozenProject, url, replacingConflict, accept)
                    editor.dismiss()
                    status = "Horario pendiente de verificar y sincronizar."
                    selected = id; changed()
                }
                try { stage(false) }
                catch (_: ScheduleConflict) {
                    calendarConflictDialog(dialog()) { safely { stage(true) } }.showFor(cal)
                }
                catch (e: IllegalStateException) { pickerError(start, e.message ?: "Revisa la fecha y hora de inicio.") }
            }
        }
        editor.show()
    }
    private fun resolve(cal: AccountCalendar, id: String) {
        val local = cal.pending(id) ?: return
        val current = cal.cached().firstOrNull { it.getString("id") == id }
        val phoneProject = pendingProject(local, current)
        val serverProject = AccountProject.read(current?.optJSONObject("project"))
        if (local.optString("problem") == "google_managed") {
            dialog().setTitle("Reunión de Google Calendar")
                .setMessage("Cambia la hora o cancela desde el calendario de la cuenta organizadora.")
                .setPositiveButton("Descartar cambio local") { _, _ -> cal.discard(id); changed() }
                .setNegativeButton("Más tarde", null).showFor(cal)
            return
        }
        if (local.optString("problem") == "schedule_conflict") {
            dialog().setTitle("Ese horario ya está ocupado")
                .setMessage("El servidor no guardó este cambio. Puedes elegir otra hora o confirmar este horario.")
                .setPositiveButton("Elegir otra hora") { _, _ -> safely {
                    edit(cal, JSONObject(local.toString()).put("id", id).put("revision", current?.optInt("revision") ?: 0), local.getString("mutationId"))
                } }.setNeutralButton("Descartar cambio") { _, _ -> cal.discard(id); changed() }
                .setNegativeButton("Reservar de todos modos") { _, _ -> safely { cal.acceptScheduleConflict(id, local.getString("mutationId")); changed() } }
                .showFor(cal)
            return
        }
        if (local.optString("problem") == "unsupported_project") {
            val assignment = phoneProject?.name ?: "Sin proyecto"
            dialog().setTitle("Asignación de proyecto pendiente")
                .setMessage("El servidor de cuenta guardó la reunión sin confirmar «$assignment». El teléfono conservó tu elección.")
                .setPositiveButton("Reintentar asignación") { _, _ -> safely { cal.retryProject(id); changed() } }
                .setNeutralButton("Descartar elección") { _, _ -> cal.discard(id); changed() }
                .setNegativeButton("Más tarde", null).showFor(cal)
            return
        }
        val isDelete = local.optBoolean("deleted")
        val liveServer = current != null && !current.optBoolean("deleted")
        val phoneAction = if (isDelete) "Eliminar «${local.optString("title")}»"
            else "${local.optString("title")} · ${local(local.getString("startAt"))} · ${phoneProject?.name ?: "Sin proyecto"}"
        val summary = "Teléfono: $phoneAction" +
            "\nCuenta: " + if (!liveServer) "Eliminada o no disponible" else
                current!!.getString("title") + " · " + local(current.getString("startAt")) + " · " + (serverProject?.name ?: "Sin proyecto")
        val dialog = dialog(danger = isDelete && liveServer).setTitle("Resolver cambio pendiente").setMessage(summary)
            .setNegativeButton("Más tarde", null)
        when {
            isDelete && liveServer -> dialog
                .setNeutralButton("Descartar borrado del teléfono") { _, _ -> cal.discard(id); changed() }
                .setPositiveButton("Eliminar versión actual") { _, _ -> safely { cal.reapply(id); changed() } }
            isDelete -> dialog
                .setPositiveButton("Descartar borrado del teléfono") { _, _ -> cal.discard(id); changed() }
            liveServer -> dialog
                .setNeutralButton("Descartar edición del teléfono") { _, _ -> cal.discard(id); changed() }
                .setPositiveButton("Aplicar cambio del teléfono") { _, _ -> safely { cal.reapply(id); changed() } }
            // A capture is the account's copy of a recording on this phone. Saving it again would leave the
            // account holding the same recording twice, so that is not offered for one.
            local.optString("kind") == "capture" || current?.optString("kind") == "capture" -> dialog
                .setMessage(summary + "\n\nGuardarla como una reunión nueva duplicaría la grabación en tu cuenta. " +
                    "La grabación y su transcripción siguen en este teléfono.")
                .setPositiveButton("Descartar edición del teléfono") { _, _ -> cal.discard(id); changed() }
            else -> dialog
                .setNeutralButton("Descartar edición del teléfono") { _, _ -> cal.discard(id); changed() }
                .setPositiveButton("Guardar como reunión nueva") { _, _ -> safely {
                    cal.stage(UUID.randomUUID().toString(), local.getString("title"), Instant.parse(local.getString("startAt")),
                        Instant.parse(local.getString("endAt")), 0, false, phoneProject?.let(::ProjectChange))
                    cal.discard(id); changed()
                } }
        }
        dialog.showFor(cal)
    }
    private fun importMeeting(cal: AccountCalendar) {
        val local = MobileMeetingStore(this).list()
        if (local.isEmpty()) { message("No hay reuniones locales en este teléfono."); return }
        dialog().setTitle("Elige una reunión local para copiar").setItems(local.map { it.title }.toTypedArray()) { _, i ->
            val source = local[i]
            dialog().setTitle("¿Copiar «${source.title}» a esta cuenta?")
                .setMessage("Solo se copian el título y las fechas. La original, el audio, las notas y los proyectos se quedan en este teléfono.")
                .setNegativeButton("Cancelar", null).setPositiveButton("Copiar reunión") { _, _ -> safely {
                    val id = UUID.nameUUIDFromBytes(("local-meeting:" + source.id).toByteArray()).toString()
                    if (cal.cached().any { it.getString("id") == id } || cal.pending(id) != null) {
                        message("Esta reunión ya se copió."); return@safely
                    }
                    val start = Instant.ofEpochMilli(source.scheduledStartAtMs ?: source.createdAtMs)
                    val end = source.scheduledEndAtMs?.let(Instant::ofEpochMilli)?.takeIf { it > start } ?: start.plusSeconds(1800)
                    cal.stage(id, source.title, start, end, 0, false); selected = id; changed()
                } }.show()
        }.show()
    }

    private fun importPhoneRecording(cal: AccountCalendar) {
        val features = cal.features()
        if (!features.audioStorage && !features.transcriptArchive) {
            message("Conéctate para comprobar las opciones disponibles para tu cuenta.")
            sync()
            return
        }
        val textOnly = !features.audioStorage || features.recordingProviders != null
        if (textOnly && !features.transcriptArchive) {
            message("Tu cuenta no admite transcripciones de este teléfono.")
            return
        }
        val legacy = MobileMeetingStore(this, personalOwnerScope = null)
        val choices = legacy.list().mapNotNull { row ->
            if (UnclaimedCapturePolicy.ownershipState(row, cal.session.scope) != CaptureOwnershipState.UNCLAIMED_LOCAL) return@mapNotNull null
            legacy.completedAudio(row.id)?.let { row to legacyRecordingDetails(row, it.length()) }
        }
        if (choices.isEmpty()) { message("No hay grabaciones anteriores sin cuenta en esta instalación."); return }
        val labels = choices.map { (row, details) -> "${row.title}\n$details" }
        val repeats = labels.groupingBy { it }.eachCount()
        val uniqueLabels = labels.mapIndexed { i, label -> if (repeats[label] == 1) label else "$label · ${choices[i].first.id}" }
        dialog().setTitle("Elige una grabación de este teléfono")
            .setItems(uniqueLabels.toTypedArray()) { _, index ->
                val (recording, details) = choices[index]
                val locale = cal.personalTranscriptions.recognitionLocale()
                val stamp = sessions.activeStamp() ?: return@setItems
                fun sameLogin() = sessions.activeStamp() == stamp && sessions.current() == cal.session
                fun review() {
                    if (!active || !sameLogin() || legacy.completedAudio(recording.id) == null) return
                    val consentText = if (textOnly) localTranscriptConsent(false, cal.session, locale) else
                        "Se subirá el audio a ${cal.session.email ?: "tu cuenta Imba Context activa"} para transcribirlo automáticamente. " +
                            "Una vez guardada la transcripción, el audio de este teléfono se eliminará automáticamente y la transcripción quedará disponible. " +
                            "Confirma que puedes compartir este audio."
                    val confirm = dialog().setTitle(recording.title).setMessage("$details\n\n$consentText")
                        .setPositiveButton(if (textOnly) "Transcribir y sincronizar" else "Guardar en mi cuenta") { _, _ -> safely {
                            if (sessions.activeStamp() != stamp) {
                                message("La cuenta o la grabación cambió. Vuelve a elegirla.")
                                return@safely
                            }
                            when (UnclaimedCapturePolicy.claimUnclaimedOnce(legacy, recording.id, cal.session, sessions.current())) {
                                is ClaimResult.Imported -> {
                                    if (textOnly) {
                                        val claimed = MobileMeetingStore(this, personalOwnerScope = cal.session.scope).find(recording.id)
                                        check(claimed != null && UnclaimedCapturePolicy.canAutoTranscribe(claimed, cal.session.scope))
                                        // The consent above says the recognition happens on this device.
                                        check(cal.enqueuePersonalRecording(claimed, ON_DEVICE_TRANSCRIPTION, locale = locale,
                                            onDeviceOnly = true) || cal.phoneTranscripts.state(recording.id) != null)
                                    }
                                    AccountSyncJob.kick(applicationContext)
                                    message(if (textOnly) "Transcripción en cola en este teléfono." else "Grabación en cola para tu cuenta Imba Context.")
                                    render()
                                }
                                is ClaimResult.AlreadyOwnedBySameAccount -> {
                                    message("Esta grabación ya fue importada a esta cuenta.")
                                    render()
                                }
                                is ClaimResult.RefusedOwnedByOtherAccount -> {
                                    message("Esta grabación pertenece a otra cuenta.")
                                    render()
                                }
                                ClaimResult.RefusedNoActiveSession, ClaimResult.RefusedSessionMismatch -> {
                                    message("La cuenta cambió. Vuelve a elegirla.")
                                }
                                ClaimResult.RefusedTrashedOrIncomplete -> {
                                    message("La grabación ya no está disponible o está incompleta.")
                                    render()
                                }
                            }
                        } }.setNegativeButton("Volver") { _, _ -> if (sameLogin()) importPhoneRecording(cal) }
                    if (textOnly) confirm.setNeutralButton("Vista previa local") { _, _ ->
                        if (sameLogin()) showLegacyRecordingPreview(cal, legacy, recording.id, locale, stamp, ::review)
                    }
                    confirm.showFor(cal)
                }
                review()
            }.setNegativeButton("Cancelar", null).showFor(cal)
    }

    private fun showLegacyRecordingPreview(cal: AccountCalendar, legacy: MobileMeetingStore, id: String,
                                           locale: java.util.Locale, stamp: String, back: () -> Unit) {
        fun sameLogin() = sessions.activeStamp() == stamp && sessions.current() == cal.session
        if (!active || !sameLogin()) return
        val audio = legacy.completedAudio(id) ?: return
        legacyPreviewDialog?.dismiss()
        val preview = dialog().setTitle("Vista previa local")
            .setMessage("Reconociendo las primeras frases en el teléfono…")
            .setNegativeButton("Volver") { _, _ -> back() }.create()
        val work = java.util.concurrent.FutureTask<Unit> {
            val result = try {
                if (!sameLogin() || legacy.completedAudio(id) != audio) return@FutureTask
                recognizePhoneAudio(applicationContext, audio, locale, previewOnly = true) {
                    if (Thread.currentThread().isInterrupted || !sameLogin()) throw InterruptedException()
                }
            } catch (_: InterruptedException) {
                return@FutureTask
            } catch (_: java.util.concurrent.CancellationException) {
                return@FutureTask
            } catch (error: PhoneRecognitionException) {
                error.reason.explanation
            } catch (_: Exception) {
                "No se pudo leer la vista previa en este teléfono."
            }
            runOnUiThread {
                if (!active || !preview.isShowing) return@runOnUiThread
                if (sameLogin() && legacy.completedAudio(id) == audio) preview.setMessage(result) else preview.dismiss()
            }
        }
        val loginChanged = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
            if ((key == null || key == "active") && !sameLogin()) preview.dismiss()
        }
        legacyPreviewDialog = preview
        projectDialogs[preview] = cal.session
        sessions.observeActive(loginChanged)
        preview.setOnDismissListener {
            work.cancel(true)
            sessions.unobserveActive(loginChanged)
            projectDialogs.remove(preview)
            if (legacyPreviewDialog === preview) legacyPreviewDialog = null
        }
        preview.show()
        if (sameLogin()) Thread(work, "Imba-Context preview").start() else preview.dismiss()
    }

    /** Automatic cloud transcription provider for an account meeting; honors explicit Settings choice if set. */
    private fun automaticAccountProvider(cal: AccountCalendar): String? {
        return cal.features().meetingProvider(cal.personalTranscriptions.consent()?.provider,
            cal.personalTranscriptions.defaultChosen())
    }

    /** 1-tap recording for an account meeting: starts immediately and queues automatic cloud transcription. */
    private fun openAccountMeetingLink(url: String) {
        runCatching { startActivity(Intent(Intent.ACTION_VIEW, android.net.Uri.parse(url))) }
            .onFailure { message("No hay una aplicación para abrir este enlace.") }
    }

    private fun startMeetingRecording(cal: AccountCalendar, m: JSONObject, afterStart: (() -> Unit)? = null) {
        if (cal.media.activeRecording() != null || MobileMeetingStore(this).activeRecording() != null) {
            message("Detén primero la grabación activa.")
            return
        }
        val autoProvider = automaticAccountProvider(cal)
        val locale = cal.personalTranscriptions.recognitionLocale()
        consent = {
            if (sessions.current()?.token == cal.session.token && active) {
                val draft = cal.media.createDraft(m.getString("title"), sourceEventKey = m.getString("id"))
                if (autoProvider != null) cal.enqueueAudio(m.getString("id"), draft.id, autoProvider, locale)
                if (!MeetingRecordingService.start(this, draft.id, accountScope = cal.session.scope)) {
                    message("No se pudo encender el micrófono.")
                } else if (afterStart != null) {
                    val deadline = android.os.SystemClock.elapsedRealtime() + 15_000L
                    val waitForCapture = object : Runnable {
                        override fun run() {
                            if (!active || sessions.current()?.token != cal.session.token) return
                            val status = cal.media.find(draft.id)?.status
                            when {
                                status == MobileMeetingStatus.RECORDING || status == MobileMeetingStatus.PAUSED -> afterStart()
                                status == MobileMeetingStatus.FAILED || status == MobileMeetingStatus.INTERRUPTED ||
                                    android.os.SystemClock.elapsedRealtime() >= deadline ->
                                    message("No se pudo confirmar la grabación. Abre el enlace otra vez para intentar de nuevo.")
                                else -> timer.postDelayed(this, 250L)
                            }
                        }
                    }
                    timer.postDelayed(waitForCapture, 250L)
                }
                render()
                timer.postDelayed({ if (active) render() }, 800)
            }
        }
        // Notifications are asked once alongside the microphone; recording starts whatever that answer is.
        val request = prepareRecordingPermissions()
        if (request.permissions.isEmpty()) {
            startConsented()
            if (bluetoothMicrophoneUnavailable()) message(BLUETOOTH_DENIED_COPY_ES)
        }
        else { micAskedBefore = request.microphoneAskedBefore; requestPermissions(request.permissions, 22) }
    }
    private fun startConsented() { val start = consent; consent = null; safely { start?.invoke() } }
    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, grants: IntArray) {
        super.onRequestPermissionsResult(code, permissions, grants)
        if (meetingPhotoActions.permissionResult(code, permissions, grants)) return
        if (code == LOCAL_CALENDAR_PERMISSION) {
            val session = sessions.current() ?: return
            if (LocalCalendarProtection(this, session.scope).hasReadWritePermission()) showLocalCalendarChooser(session)
            else message(calendarText("Sin acceso de lectura y escritura, no se crearán bloques.", "Without read and write access, no busy blocks will be created."))
            return
        }
        if (code != 22) return
        if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED) {
            // The permission result can precede onResume. Starting still requires a foreground activity.
            timer.post { if (hasWindowFocus() || active) startConsented() else { consent = null; message("Toca «Grabar esta reunión» otra vez para empezar.") } }
            // A refused Bluetooth permission never blocks recording; say which microphone is recording instead.
            if (bluetoothRefused(permissions)) message(BLUETOOTH_DENIED_COPY_ES)
        } else {
            consent = null
            // An empty result means the request was cancelled, not denied.
            if (grants.isNotEmpty() && Manifest.permission.RECORD_AUDIO in permissions && microphoneNeedsSettings(micAskedBefore)) {
                showMicrophoneSettings()
            } else message("No se dio acceso al micrófono.")
        }
    }

    /** Spanish, Orbita-styled counterpart of [showPermissionSettingsDialog] for this screen. */
    private fun showMicrophoneSettings() {
        if (isFinishing || isDestroyed) return
        dialog().setTitle("Permite el micrófono")
            .setMessage("Android no volverá a pedir el micrófono. Para grabar con este teléfono, abre los ajustes de Imba Context, " +
                "toca Permisos › Micrófono y elige «Permitir solo mientras se usa la app».")
            .setNegativeButton("Ahora no", null)
            .setPositiveButton("Abrir ajustes") { _, _ ->
                runCatching {
                    startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", packageName, null)))
                }.onFailure { message("Abre Ajustes de Android › Apps › Imba Context para permitir el micrófono.") }
            }
            .show()
    }

    private fun beginAuth(method: AuthMethod, linked: AccountSession?) {
        if (signing) return
        val origin = linked?.origin ?: loginOrigin()
        if (origin == null) {
            render()
            return
        }
        val available = availableMethods(origin) ?: return
        if (!available.offers(method)) { render(); return }
        linkedAuthStatus = ""
        val provider = method.provider
        val email = input("nombre@correo.cl", "").apply {
            inputType = android.text.InputType.TYPE_CLASS_TEXT or android.text.InputType.TYPE_TEXT_VARIATION_EMAIL_ADDRESS
        }
        fun startAuthentication() {
            if (provider == null && !android.util.Patterns.EMAIL_ADDRESS.matcher(email.text.toString().trim()).matches()) {
                message("Ingresa una dirección de correo válida.")
                return
            }
            val body = JSONObject().put("link", linked != null)
            if (provider != null) {
                body.put("provider", provider)
                // The production App Link belongs to Play. Preview must not redirect to that app.
                if (!BuildConfig.DEBUG) body.put("returnTo", "android")
            } else body.put("email", email.text.toString().trim())
            authRequest(origin, if (provider != null) "/auth/browser/start" else "/auth/email/start", body, linked) { result ->
                if (provider != null) {
                    val rawUrl = result.getString("url")
                    require(isApprovedAuthUrl(rawUrl, provider))
                    val url = Uri.parse(rawUrl)
                    sessions.browserPending(JSONObject().put("origin", origin).put("pollToken", result.getString("pollToken"))
                        .put("provider", provider)
                        .put("linkedUser", linked?.userId ?: "").put("activeStamp", sessions.activeStamp() ?: ""))
                    try { startActivity(Intent(Intent.ACTION_VIEW, url)) }
                    catch (error: android.content.ActivityNotFoundException) {
                        sessions.browserPending(null)
                        throw error
                    }
                } else code(origin, result.getString("challengeId"), linked)
            }
        }
        if (provider != null) startAuthentication()
        else dialog().setTitle(if (linked == null) "Entrar a Imba Context" else "Vincular a esta cuenta")
            .setView(ui.fields(ui.field("Correo", email))).setNegativeButton("Cancelar", null)
            .setPositiveButton("Enviar código") { _, _ -> safely { startAuthentication() } }.show()
    }
    private fun code(origin: String, challenge: String, linked: AccountSession?) {
        val value = input("Código de un solo uso")
        value.inputType = android.text.InputType.TYPE_CLASS_NUMBER
        val prompt = "Ingresa el código que te llegó por correo"
        dialog().setTitle(prompt).setView(ui.fields(ui.field("Código", value)))
            .setNegativeButton("Cancelar", null).setPositiveButton("Verificar") { _, _ ->
                val digits = value.text.toString().trim()
                if (!digits.matches(Regex("[0-9]{8}"))) {
                    message("Ingresa los ocho dígitos del correo.")
                    code(origin, challenge, linked)
                    return@setPositiveButton
                }
                authRequest(origin, "/auth/email/verify", JSONObject().put("challengeId", challenge)
                    .put("code", digits), linked) { complete(origin, it, linked) }
            }.show()
    }
    /**
     * Finishes a browser sign-in. [returned] is the code a verified return link delivered; null asks
     * for it instead. Both go through the same guards: a login or an identity that changed while the
     * browser was open drops the attempt rather than finishing it against the wrong account.
     */
    private fun finishBrowserLogin(returned: String?) {
        if (signing) return
        val pending = sessions.browserPending() ?: return
        val linked = sessions.current()
        if (pending.optString("linkedUser") != (linked?.userId ?: "") ||
            (pending.has("activeStamp") && pending.optString("activeStamp") != (sessions.activeStamp() ?: ""))) {
            sessions.browserPending(null)
            render()
            return
        }
        val origin = pending.getString("origin")
        val provider = providerName(pending.optNullableString("provider"))
        fun submit(code: String) {
            val body = JSONObject().put("pollToken", pending.getString("pollToken")).put("confirmationCode", code)
            authRequest(origin, "/auth/browser/finish", body, linked) {
                if (it.has("status")) message("Termina de entrar con $provider en tu navegador.")
                else { sessions.browserPending(null); complete(origin, it, linked) }
            }
        }
        if (returned != null) { submit(returned); return }
        val field = input("8 dígitos").apply { inputType = android.text.InputType.TYPE_CLASS_NUMBER }
        dialog().setTitle("Confirma el inicio con $provider")
            .setMessage("Ingresa el código que Imba Context muestra en el navegador después de entrar con $provider.")
            .setView(ui.fields(ui.field("Código de confirmación", field))).setNegativeButton("Cancelar", null).setPositiveButton("Verificar") { _, _ ->
                val code = field.text.toString().trim()
                if (!code.matches(Regex("[0-9]{8}"))) { message("Ingresa los ocho dígitos que aparecen en el navegador."); return@setPositiveButton }
                submit(code)
            }.show()
    }
    private fun complete(origin: String, result: JSONObject, linked: AccountSession?) {
        val session = AccountSession.from(origin, result)
        if (linked != null && linked.userId != session.userId) throw IllegalStateException()
        if (linked != null && linked.token != session.token) {
            detachCalendarAccounts()
            sessions.logout(linked, true)
        }
        sessions.save(session)
        AccountSyncJob.periodic(this, true)
        status = "Sesión iniciada."
        selected = null
        if (linked == null) {
            AccountSyncJob.kick(this)
            setResult(RESULT_OK)
            offerCalendarFor = sessions.activeStamp()
            render()
        } else changed()
    }
    private fun authRequest(origin: String, path: String, body: JSONObject, linked: AccountSession?, success: (JSONObject) -> Unit) {
        if (signing) return
        // Which provider this attempt is about: on `start` the body says, on `finish` the attempt does.
        val attempt = body.optNullableString("provider") ?: sessions.browserPending()?.optNullableString("provider")
        val who = providerName(attempt)
        signing = true
        val generation = authGeneration
        val stamp = sessions.activeStamp()
        auth.execute {
            val result = runCatching { authenticate(origin, path, body, linked) }
            runOnUiThread {
                if (generation != authGeneration) return@runOnUiThread
                signing = false
                if (isDestroyed || isFinishing || stamp != sessions.activeStamp() || linked?.token != sessions.current()?.token) return@runOnUiThread
                result.mapCatching { success(it) }.onFailure { e ->
                    // A refused or broken handshake is over; a mistyped confirmation code is not.
                    if (e is AccountHttpError && path.endsWith("browser/finish") &&
                        (e.status in listOf(403, 409, 410) || e.reason == "${attempt}_exchange_failed")) sessions.browserPending(null)
                    status = when {
                        e is AccountHttpError && e.reason == "${attempt}_denied" ->
                            "No diste permiso a Imba Context en $who. Vuelve a intentarlo o pide un código por correo."
                        e is AccountHttpError && e.reason == "${attempt}_exchange_failed" ->
                            "$who no terminó de confirmar tu identidad. Vuelve a entrar con $who."
                        e is AccountHttpError && e.reason == "invalid_confirmation" -> "El código de confirmación no es correcto. Inténtalo de nuevo."
                        e is AccountHttpError && e.reason == "invalid_proof" -> "No se pudo verificar tu identidad. Inicia sesión otra vez para recibir un código nuevo."
                        e is AccountHttpError && e.status == 410 -> "El código caducó. Inicia sesión de nuevo."
                        e is AccountHttpError && e.status == 429 -> "Hubo demasiados intentos. Espera unos minutos antes de volver a entrar."
                        e is AccountHttpError && e.status == 409 && e.reason == "link_required" ->
                            "Ya tienes Imba Context con este correo. Entra con tu método anterior y vincula éste en Ajustes."
                        e is AccountHttpError && e.status == 403 && e.reason == "email_unverified" ->
                            "Microsoft no confirmó que este correo sea tuyo. Entra con una cuenta personal de Microsoft o pide un código por correo."
                        e is AccountHttpError && e.status == 409 -> "Entra con tu método actual y vincula este método de forma explícita."
                        e is AccountHttpError && e.reason == "tester_required" -> "Este correo aún no tiene acceso a esta versión de Imba Context."
                        e is AccountHttpError && e.status == 503 && e.reason == "${attempt}_unavailable" -> {
                            // The method is taken off this screen until the next probe of the service.
                            if (methodsOrigin == origin) methods = methods?.copy(
                                google = methods?.google == true && attempt != "google",
                                microsoft = methods?.microsoft == true && attempt != "microsoft")
                            if (methodsOrigin == origin && methods?.email == true) {
                                if (linked == null) "$who no está disponible por ahora. Toca «${methods?.emailLabel()}» para pedir un código."
                                else "$who no está disponible por ahora. En «Vincular otro método de inicio», elige «Código por correo»."
                            } else "El inicio con $who no está disponible por ahora. Vuelve más tarde."
                        }
                        e is AccountHttpError && e.reason == "mail_unavailable" -> "Imba Context no pudo enviar el código. Inténtalo de nuevo más tarde."
                        e is android.content.ActivityNotFoundException -> "Abre o instala un navegador para entrar con $who."
                        e is java.io.IOException && e !is AccountHttpError ->
                            if (isOfflineFailure(e)) "Revisa la conexión a internet y vuelve a intentarlo."
                            else "No se pudo contactar el servicio de Imba Context. Inténtalo de nuevo en unos minutos."
                        else -> "No se pudo completar el inicio de sesión. Vuelve a intentarlo más tarde."
                    }
                    if (linked != null) linkedAuthStatus = status
                    render()
                }
            }
        }
    }
    companion object {
        private const val LOCAL_CALENDAR_PERMISSION = 86
        private val UNSET_PHOTO_SCOPE = Any()
        internal fun accountsIntent(context: android.content.Context) =
            Intent(context, AccountCalendarActivity::class.java).putExtra(EXTRA_MANAGE_ACCOUNT, true)

        private const val GMAIL_CONSENT = 1948
        private const val IMPORT_LEGACY_NOTES = 1947
        const val EXTRA_MANAGE_ACCOUNT = "manageHallEAccount"
        const val EXTRA_TRANSCRIPTS = "accountTranscripts"
        const val EXTRA_ACCOUNT_MEETING_ID = "accountMeetingId"
        const val EXTRA_TRANSCRIPT_RECORDING = "accountTranscriptRecordingId"
        const val EXTRA_PROJECTS = "accountProjects"
        const val EXTRA_NEW_PROJECT = "newAccountProject"
        const val EXTRA_PROJECT_ID = "accountProjectId"
        const val EXTRA_PROJECT_SCOPE = "accountProjectScope"
        const val EXTRA_PROJECT_STAMP = "accountProjectStamp"
        const val EXTRA_NEW_MEETING = "newAccountMeeting"
        const val EXTRA_DAY = "accountCalendarDay"
        const val EXTRA_SELECTED_DAY = "accountCalendarDayWasSelected"
    }
}

/** One way into a Imba-Context account. A provider opens its own account picker in the browser. */
internal enum class AuthMethod(val provider: String?, val signInLabel: String, val linkLabel: String) {
    GOOGLE("google", "Continuar con Google", "Google"),
    MICROSOFT("microsoft", "Continuar con Microsoft", "Microsoft"),
    EMAIL(null, "Usar otro correo", "Código por correo"),
}

/** The three ways to say "discard this queued change", chosen by [discardPendingCopy]. */
internal data class DiscardCopy(val action: String, val title: String, val detail: String)

/**
 * What discarding a queued change actually does depends on what is queued: a meeting the account
 * has never seen disappears, an edit goes back to the account's version, and a queued deletion
 * leaves the meeting where it is. The wording says which, so nobody discards the wrong thing.
 */
internal fun discardPendingCopy(known: Boolean, deleting: Boolean): DiscardCopy = when {
    !known -> DiscardCopy("Descartar reunión…", "¿Descartar esta reunión?",
        "Todavía no está en tu cuenta: se quita de este teléfono y no se envía. " +
            "Las grabaciones que hayas hecho se conservan en este teléfono.")
    deleting -> DiscardCopy("Descartar eliminación pendiente…", "¿Descartar la eliminación pendiente?",
        "La reunión se conserva en tu cuenta, como está ahora.")
    else -> DiscardCopy("Descartar cambio pendiente…", "¿Descartar el cambio pendiente?",
        "Se descarta lo que cambiaste en este teléfono y la reunión vuelve a verse como está en tu cuenta.")
}

private data class LoginMethods(val email: Boolean, val google: Boolean, val microsoft: Boolean = false) {
    fun offers(method: AuthMethod) = when (method) {
        AuthMethod.GOOGLE -> google
        AuthMethod.MICROSOFT -> microsoft
        AuthMethod.EMAIL -> email
    }
    /** Providers first, in the order the sign-in screen and the linking dialog both show them. */
    fun offered(): List<AuthMethod> = AuthMethod.entries.filter(::offers)
    fun hasProvider() = google || microsoft
    /** The email code is the way in when it is the only one, and a quiet alternative otherwise. */
    fun emailLabel() = if (hasProvider()) AuthMethod.EMAIL.signInLabel else "Entrar con correo"
}

/** "Google" or "Microsoft" for a stored attempt; an attempt from an older build means Google. */
private fun providerName(provider: String?) = if (provider == "microsoft") "Microsoft" else "Google"

private sealed interface PhotoLoad {
    object Loading : PhotoLoad
    data class Failed(val reason: String) : PhotoLoad
    data class Loaded(val thumb: Bitmap) : PhotoLoad
}

private sealed interface TranscriptLoad {
    object Loading : TranscriptLoad
    object Missing : TranscriptLoad
    data class Failed(val reason: String) : TranscriptLoad
    data class Loaded(val text: String) : TranscriptLoad
}

internal fun isApprovedGoogleAuthUrl(raw: String): Boolean = isApprovedAuthUrl(raw, "google")

/**
 * The only two authorization endpoints this app will open. The service chooses the parameters; the
 * phone still refuses to send a user anywhere but the provider's own sign-in host.
 */
internal fun isApprovedAuthUrl(raw: String, provider: String): Boolean {
    val uri = runCatching { java.net.URI(raw) }.getOrNull() ?: return false
    if (uri.scheme != "https" || uri.userInfo != null || uri.port != -1) return false
    return when (provider) {
        "google" -> uri.host == "accounts.google.com" && uri.rawPath == "/o/oauth2/v2/auth"
        "microsoft" -> uri.host == "login.microsoftonline.com" && uri.rawPath == "/common/oauth2/v2.0/authorize"
        else -> false
    }
}
