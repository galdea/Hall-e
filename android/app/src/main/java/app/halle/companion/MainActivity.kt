package app.halle.companion

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.media.MediaPlayer
import android.media.projection.MediaProjectionManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.CalendarContract
import android.provider.Settings
import android.webkit.JavascriptInterface
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.Toast
import android.widget.MediaController
import android.widget.VideoView
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.view.ViewCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.io.File
import java.time.Instant
import java.time.LocalDate
import java.time.LocalTime
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Órbita home: the packaged Imba renderer in a locked-down WebView. Microphone, calendar, files, accounts and
 * credentials stay native. Every store or file read/write a bridge action triggers runs on [io]; the UI thread
 * only shows dialogs, starts activities and pushes snapshots into the page.
 */
open class MainActivity : Activity() {
    /** Every screen of this app is Spanish, whatever language the phone is in. See [spanishContext]. */
    override fun attachBaseContext(base: android.content.Context) { super.attachBaseContext(spanishContext(base)) }

    internal open fun accountSessions() = AccountSessions(this)
    private val sessions by lazy { accountSessions() }
    private val login by lazy { OrbitaLogin(this, sessions) }
    private val cloudAgenda by lazy { OrbitaAgendaRefresh(applicationContext, sessions, login) { publish(true) } }
    // Accessed only by the snapshot worker.
    private var ownerRows: OrbitaAccountRows? = null
    private var launchStamp: String? = null
    private val loginChanged = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if ((key == "active" || key == null) && launchStamp != sessions.activeStamp() && !isFinishing && !isDestroyed) {
            // Invalidate queued UI and rebuild the recording library and WebView for the switched identity.
            ready = false
            web.visibility = android.view.View.INVISIBLE
            if (foreground) recreate()
        }
    }
    private lateinit var web: WebView
    private lateinit var store: LocalStore
    private lateinit var meetings: MobileMeetingStore
    private lateinit var calendar: CalendarRepository
    private val handler = Handler(Looper.getMainLooper())
    private val io = Executors.newSingleThreadExecutor { runnable -> Thread(runnable, "halle-orbita-io") }
    private var foreground = false
    private var ready = false
    private var preview = false
    private var reminderRegistered = false
    private var observingCalendar = false
    private val rereadCalendar = Runnable { if (foreground) refreshCalendar(providers = false) }
    private val calendarObserver = object : android.database.ContentObserver(handler) {
        override fun onChange(selfChange: Boolean) {
            handler.removeCallbacks(rereadCalendar)
            handler.postDelayed(rereadCalendar, 250)
        }
    }

    private fun observeCalendar() {
        if (observingCalendar || !foreground || preview || !calendar.hasPermission()) return
        // Account-specific sync is asynchronous. Refresh the selected month when the provider applies it.
        observingCalendar = runCatching {
            contentResolver.registerContentObserver(CalendarContract.CONTENT_URI, true, calendarObserver)
        }.isSuccess
    }
    private var launchOwnerScope: String? = null
    private var previousBrightness: Float? = null
    private var player: MediaPlayer? = null
    private var screenDialog: AlertDialog? = null
    private var pendingScreenConsent: ScreenConsent? = null
    private data class ScreenConsent(val meetingId: String, val requestCode: Int)
    private var micAskedBefore = false
    private var pendingSpeechRetry: Intent? = null
    private var calendarAskedBefore = false
    private var pollGeneration = 0

    // Written on the UI thread, read by snapshots built on io.
    @Volatile private var pendingStartId: String? = null
    @Volatile private var paired = false
    @Volatile private var deviceRows: List<MeetingOccurrence> = emptyList()
    private val calendarEvents get() = calendar.authorizedRows(deviceRows)
    // Null until the first calendar read answers; the page keeps its own "still loading" wording until then.
    @Volatile private var agenda: AgendaStatus? = null
    @Volatile private var rangeDate: LocalDate = LocalDate.now()
    @Volatile private var activeStatus: MobileMeetingStatus? = null

    // Recording startup (UI thread only).
    private var creatingRecordingDraft = false
    private var pendingStartAt = 0L
    private var serviceRequested = false
    private var leaseAcquiring = false
    private var heldLease: SharedRecordingLease? = null
    private var preparationHeld = false

    // io thread only.
    private var accountProjects: OrbitaAccountProjects? = null
    private var lastSnapshot = ""

    private val resetReminder = Runnable {
        previousBrightness?.let { old -> window.attributes = window.attributes.apply { screenBrightness = old } }
        previousBrightness = null
        if (ready) web.evaluateJavascript("document.documentElement.classList.remove('recording-reminder')", null)
    }
    private val reminderReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != RecordingScreenReminder.ACTION_REMINDER || !foreground || preview ||
                activeStatus != MobileMeetingStatus.RECORDING) return
            if (previousBrightness == null) previousBrightness = window.attributes.screenBrightness
            handler.removeCallbacks(resetReminder)
            window.attributes = window.attributes.apply { screenBrightness = 1f }
            if (ready) web.evaluateJavascript("window.hallEReminder?.()", null)
            handler.postDelayed(resetReminder, RecordingScreenReminder.PULSE_DURATION_MS)
        }
    }

    private val transcriptExport by lazy { PhoneTranscriptExport(this, sessions, io, ::message) }
    /** Copiar / Descargar .md / Compartir…, over the shared [TranscriptMarkdown]. */
    private val transcriptActions by lazy { TranscriptMarkdownActions(this) { message(it) } }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        transcriptExport.save(outState)
        transcriptActions.save(outState)
        pendingSpeechRetry?.let { outState.putParcelable("pendingSpeechRetry", it) }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        transcriptExport.restore(savedInstanceState)
        transcriptActions.restore(savedInstanceState)
        @Suppress("DEPRECATION")
        pendingSpeechRetry = savedInstanceState?.getParcelable("pendingSpeechRetry")
        WindowCompat.setDecorFitsSystemWindows(window, false)
        // Grafito follows the system: the same tone as the WebView's page (values/ or values-night/ colors.xml),
        // so there is no near-black flash at launch and no dark band under the bars or the keyboard.
        val background = getColor(R.color.grafito_bg)
        val lightBars = !isNightMode()
        window.statusBarColor = background; window.navigationBarColor = background
        WindowCompat.getInsetsController(window, window.decorView).apply { isAppearanceLightStatusBars = lightBars; isAppearanceLightNavigationBars = lightBars }
        registerBackHandler()
        preview = BuildConfig.DEBUG && intent.getBooleanExtra(EXTRA_PREVIEW, false)
        launchStamp = sessions.activeStamp()
        val launchIdentity = login.identity()
        launchOwnerScope = launchIdentity?.scope
        store = LocalStore(this, launchOwnerScope); meetings = MobileMeetingStore(this, personalOwnerScope = launchOwnerScope); calendar = CalendarRepository(this, store, login)
        if (BuildConfig.DEBUG) store.previewActive = preview
        if (!preview) io.execute {
            meetings.recoverInterrupted()
            PermissionPrompts(this).asked(Manifest.permission.RECORD_AUDIO) // loads the prompt flags off the UI thread
            // Órbita previews remembered the notification prompt separately; carry that answer over so it is asked once.
            if (getSharedPreferences(LEGACY_ORBITA_PROMPTS, MODE_PRIVATE).getBoolean("notificationsAsked", false))
                PermissionPrompts(this).markAsked(Manifest.permission.POST_NOTIFICATIONS)
        }
        web = WebView(this).apply { setBackgroundColor(background) }
        web.settings.apply {
            javaScriptEnabled = true; allowFileAccess = false; allowContentAccess = false; domStorageEnabled = false
            setSupportMultipleWindows(false); javaScriptCanOpenWindowsAutomatically = false
            mixedContentMode = android.webkit.WebSettings.MIXED_CONTENT_NEVER_ALLOW; mediaPlaybackRequiresUserGesture = true
            // Follow Android's font size setting like the native screens do.
            textZoom = OrbitaBridgePolicy.textZoom(resources.configuration.fontScale)
        }
        web.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest): WebResourceResponse {
                val path = request.url.path.orEmpty()
                val mime = when (path) { "/index.html" -> "text/html"; "/app.js" -> "application/javascript"; "/app.css" -> "text/css"; "/imba-context.webp", "/hall-e-heart.webp", "/hal.webp", "/wall-e.webp" -> "image/webp"; else -> null }
                if (request.url.scheme != "https" || request.url.host != ASSET_HOST || request.method != "GET" || mime == null)
                    return WebResourceResponse("text/plain", "UTF-8", 403, "Blocked", emptyMap(), ByteArrayInputStream(ByteArray(0)))
                return WebResourceResponse(mime, "UTF-8", assets.open("orbita" + path))
            }
            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest): Boolean = true
            override fun onPageFinished(view: WebView?, url: String?) { if (url == ASSET_URL) { ready = true; publish(true) } }
        }
        // An explicit debug preview gets only the browser's synthetic local model.
        if (!preview) {
            accountProjects = OrbitaAccountProjects(this, io, ::result)
            web.addJavascriptInterface(Bridge(), "HallENative")
            sessions.observeActive(loginChanged)
        }
        // WebView ignores padding for its document viewport; inset its parent instead.
        val content = FrameLayout(this).apply {
            setBackgroundColor(background)
            addView(web, FrameLayout.LayoutParams(-1, -1))
        }
        setContentView(content)
        ViewCompat.setOnApplyWindowInsetsListener(content) { view, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars()); val keyboard = insets.getInsets(WindowInsetsCompat.Type.ime())
            view.setPadding(bars.left, bars.top, bars.right, maxOf(bars.bottom, keyboard.bottom)); insets
        }
        ViewCompat.requestApplyInsets(content); web.loadUrl(ASSET_URL); consumeIntent(intent)
    }

    override fun onResume() {
        super.onResume(); foreground = true
        if (!preview && launchStamp != sessions.activeStamp()) { recreate(); return }
        accountProjects?.visibility(true)
        if (preview) return
        if (login.state().identity == null) { ReminderScheduler.clearOwner(this); publish(true); return }
        PhoneRecognition.enter(this)
        if (microphoneGranted()) pendingSpeechRetry?.let { pendingSpeechRetry = null; executePhoneTranscriptRetry(it) }
        // Finishes moving a deleted account's phone recordings into this library after an interruption.
        AccountRecordingMoves.resumeAsync(this) { runOnUiThread { if (!isFinishing && !isDestroyed) publish(true) } }
        ContextCompat.registerReceiver(this, reminderReceiver, IntentFilter(RecordingScreenReminder.ACTION_REMINDER), ContextCompat.RECEIVER_NOT_EXPORTED)
        reminderRegistered = true
        observeCalendar()
        refreshCalendar(pullAccount = true); refreshReminders(); maybeShowMorningSummary()
        pendingStartId?.let { if (!serviceRequested && !leaseAcquiring && microphoneGranted()) startCapture(it) }
        pollGeneration++; handler.removeCallbacks(poll); handler.post(poll)
        handler.removeCallbacks(accountSyncPoll); handler.postDelayed(accountSyncPoll, ACCOUNT_SYNC_FAST_MS)
    }

    override fun onPause() {
        if (!preview) PhoneRecognition.leave(this)
        accountProjects?.visibility(false)
        player?.release(); player = null; playingId = null
        foreground = false; pollGeneration++; handler.removeCallbacks(poll); handler.removeCallbacks(accountSyncPoll); handler.removeCallbacks(resetReminder); resetReminder.run()
        if (observingCalendar) {
            contentResolver.unregisterContentObserver(calendarObserver)
            observingCalendar = false
        }
        handler.removeCallbacks(rereadCalendar)
        if (reminderRegistered) { unregisterReceiver(reminderReceiver); reminderRegistered = false }
        super.onPause()
    }

    private fun isNightMode() =
        (resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) == android.content.res.Configuration.UI_MODE_NIGHT_YES

    /**
     * Android Back first closes what the WebView has open (sheet, dialog, subpage, another tab) through
     * `window.imbaContextBack()`; only on the capture screen with nothing open does it leave the app. This
     * Activity is a platform Activity without androidx.activity, so the platform OnBackInvokedDispatcher
     * (API 33+, the only path on Android 16 at targetSdk 36) and onBackPressed (API 31–32 and apps not
     * opted in to predictive back) both route here.
     */
    private fun registerBackHandler() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU)
            onBackInvokedDispatcher.registerOnBackInvokedCallback(android.window.OnBackInvokedDispatcher.PRIORITY_DEFAULT) { handleBack() }
    }

    @Deprecated("Routed to handleBack; the OnBackInvokedCallback covers API 33+.")
    @Suppress("DEPRECATION")
    override fun onBackPressed() = handleBack()

    private fun handleBack() {
        if (isFinishing || isDestroyed) return
        if (!ready) { leaveOnBack(); return }
        web.evaluateJavascript("(function(){try{return !!(window.imbaContextBack&&window.imbaContextBack())}catch(e){return false}})()") { handled ->
            if (handled != "true" && !isFinishing && !isDestroyed) leaveOnBack()
        }
    }

    /** What Android 12+ does for a launcher root on Back: keep the task (and any recording) alive in the background. */
    private fun leaveOnBack() { if (isTaskRoot) moveTaskToBack(true) else finish() }

    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); setIntent(intent); consumeIntent(intent) }

    internal open fun schedulePhoneTranscriptRetry() = AccountSyncJob.kick(applicationContext)

    private fun consumeIntent(source: Intent) {
        if (preview || login.state().identity == null) return
        if (source.action == PhoneTranscriptReminder.ACTION_RETRY) {
            val request = Intent(source)
            source.action = null
            beginPhoneTranscriptRetry(request)
        }
        source.getStringExtra(EXTRA_START_RECORDING)?.let { id ->
            source.removeExtra(EXTRA_START_RECORDING)
            // A shared-session handoff only prompts; this user still chooses to record here.
            background({ meetings.find(id) }) { meeting ->
                if (meeting == null || meeting.status != MobileMeetingStatus.DRAFT) return@background
                AlertDialog.Builder(this).setTitle("¿Grabar con este teléfono?")
                    .setMessage("Imba Context graba solo con el micrófono de este teléfono. Puede que no capte a participantes remotos y grabar puede requerir el consentimiento de todos.")
                    .setPositiveButton("Grabar") { _, _ -> requestCapture(meeting.id) }
                    .setNegativeButton("Ahora no", null).show()
            }
        }
        if (source.action == ReminderScheduler.ACTION_OPEN || source.action == ReminderScheduler.ACTION_JOIN) {
            val owner = ReminderScheduler.authorized(this, source, sessions) ?: return
            val join = source.action == ReminderScheduler.ACTION_JOIN
            val request = Intent(source)
            source.action = null
            background({ ReminderScheduler.occurrence(this, request, owner) }) { event ->
                if (event == null || !foreground || ReminderScheduler.authorized(this, request, sessions) != owner) return@background
                if (join) openMeetingLink(event.meetingUrl)
                else {
                    rangeDate = Instant.ofEpochMilli(event.beginMillis).atZone(ZoneId.systemDefault()).toLocalDate()
                    refreshCalendar()
                }
            }
        }

    }

    private fun beginPhoneTranscriptRetry(request: Intent) {
        background({
            val session = sessions.current() ?: return@background null
            PhoneTranscriptReminder.retryProblem(request, sessions, AccountCalendar(this, session))
        }) { problem ->
            if (problem == null || isFinishing || isDestroyed) return@background
            if (problem != "speech_permission" || microphoneGranted()) {
                executePhoneTranscriptRetry(request)
            } else {
                if (launchStamp != sessions.activeStamp()) return@background
                pendingSpeechRetry = Intent(request)
                PermissionPrompts(this).markAsked(Manifest.permission.RECORD_AUDIO)
                requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), SPEECH_PERMISSION)
            }
        }
    }

    private fun executePhoneTranscriptRetry(request: Intent) {
        background({
            val session = sessions.current() ?: return@background false
            PhoneTranscriptReminder.retryFromIntent(request, sessions, AccountCalendar(this, session),
                speechPermissionGranted = microphoneGranted()) { schedulePhoneTranscriptRetry() }
        }) { retried -> if (retried) { publish(true); message("Reintento en cola.") } }
    }

    inner class Bridge {
        @JavascriptInterface fun dispatch(action: String, raw: String) {
            if (!OrbitaBridgePolicy.accepts(action, raw)) return
            val p = runCatching { JSONObject(raw) }.getOrNull() ?: return
            runOnUiThread { if (!isFinishing && ready && !preview) runCatching { handle(action, p) }.onFailure { showError(it.message ?: GENERIC_ERROR) } }
        }
    }

    private fun handle(action: String, p: JSONObject) {
        if (launchStamp != sessions.activeStamp()) return
        val account = login.state()
        if (account.identity == null && action !in setOf("refresh", "manageHallEAccount", "manageGoogleEventAccess", "stop", "resume", "stopScreen")) {
            publish(true)
            return
        }
        if (account.identity == null && (action == "stop" || action == "resume" || action == "stopScreen")) {
            val owner = login.identity() ?: return
            if (meetings.personalOwnerScope != owner.scope || p.optString("id") != MeetingRecordingService.activePersonalMeetingId) return
        }
        if (!account.signedIn && action == "createGoogleEvent") {
            showError("Vuelve a entrar a Imba Context para crear un evento de Google.")
            return
        }
        if (OrbitaBridgePolicy.blockedInStaging(action, BuildConfig.STAGING)) { showError(OrbitaBridgePolicy.STAGING_PAIRING_NOTE); return }
        when (action) {
            "refresh" -> { publish(true); if (account.identity != null) refreshCalendar(pullAccount = true) }
            "range" -> { rangeDate = LocalDate.parse(p.getString("date")); refreshCalendar() }
            "requestScreen" -> requestScreenConsent(p.getString("id"))
            "stopScreen" -> {
                val id = p.getString("id")
                if (MeetingRecordingService.screenRecordingMeetingId == id) MeetingRecordingService.stopScreen(this, id)
            }
            "screenClips" -> showScreenClips(p.getString("id"), play = false)
            "playScreen" -> showScreenClips(p.getString("id"), play = true)
            "personalTranscription" -> choosePersonalTranscription(p.optString("id").takeIf(String::isNotEmpty))
            "copyTranscript" -> copyPhoneTranscript(p.optString("id").takeIf(String::isNotEmpty))
            "shareMarkdown" -> shareMeetingMarkdown(p.optString("id").takeIf(String::isNotEmpty))
            "saveMarkdown" -> saveMeetingMarkdown(p.optString("id").takeIf(String::isNotEmpty))
            "shareLink" -> shareOrCreateLink(p.optString("id").takeIf(String::isNotEmpty))
            "openTranscript" -> openPhoneTranscript(p.getString("id"))
            "quickRecord" -> quickRecord(p.optString("title").trim(), p.optString("accountProject").trim(),
                p.optString("project").trim())
            "keepShortRecording" -> {
                val id = p.getString("id")
                background({ if (meetings.keepShortRecording(id)) AccountSyncJob.kick(this) }) { publish(true) }
            }
            "enablePhoneTranscription" -> background({
                val session = sessions.current() ?: error("Inicia sesión en tu cuenta de Imba Context.")
                val cal = AccountCalendar(this, session)
                check(cal.features().transcriptArchive) { "Tu servicio Imba Context todavía no admite transcripciones." }
                // Answering here is the owner's own choice, so it is written down as one and never asked again.
                cal.personalTranscriptions.setDefault(ON_DEVICE_TRANSCRIPTION)
            }) { publish(true); message("Las próximas grabaciones se transcriben en este teléfono.") }
            "speechLanguage" -> {
                val language = p.optString("language")
                require(language in SPEECH_LANGUAGES) { "Elige español o inglés." }
                background({
                    val session = sessions.current() ?: error("Inicia sesión en tu cuenta de Imba Context.")
                    AccountCalendar(this, session).personalTranscriptions
                        .setRecognitionLocale(if (language == "en") Locale.US else Locale.forLanguageTag("es-ES"))
                }) { publish(true) }
            }
            "recordProject" -> {
                val wanted = p.optString("id").trim()
                val recording = p.optString("recording").trim().takeIf(String::isNotEmpty)
                background({
                    val cal = recordingCalendar()
                    val chosen = resolveAccountProject(cal, wanted)
                    if (recording != null) assignRecordingProject(cal, recording, chosen)
                    cal.personalTranscriptions.noteRecentProject(chosen)
                    recording
                }) { id -> if (id != null) AccountSyncJob.kick(this); publish(true) }
            }
            "newRecordProject" -> {
                val name = p.optString("name").trim()
                val recording = p.optString("recording").trim().takeIf(String::isNotEmpty)
                background({
                    val cal = recordingCalendar()
                    // The registry owns the UUID, and AccountSync sends /projects before any meeting PUT, so the
                    // account knows this project before a recording points at it. An id that still arrives first
                    // is tolerated: the service creates the project from the meeting (coordinator ADR 0009).
                    val created = cal.createRegistryProject(name)
                    val chosen = cal.assignableProjects().firstOrNull { it.id == created }
                        ?: AccountProject(created, AccountProjectRegistry.validName(name))
                    if (recording != null) assignRecordingProject(cal, recording, chosen)
                    cal.personalTranscriptions.noteRecentProject(chosen)
                    chosen.name
                }) { created -> AccountSyncJob.kick(this); publish(true); message("Proyecto «$created» creado.") }
            }
            "recordMeeting" -> recordMeeting(p.getString("id"))
            "resume" -> {
                val id = p.getString("id")
                background({ meetings.activeRecording()?.takeIf { it.id == id && it.status == MobileMeetingStatus.PAUSED } }) { active ->
                    if (active != null) MeetingRecordingService.resume(this, id)
                    handler.postDelayed({ publish(true) }, 300)
                }
            }
            "stop" -> {
                val id = p.getString("id")
                val title = p.optString("title").trim()
                background({
                    val active = meetings.activeRecording()?.takeIf { it.id == id }
                    if (active?.adHoc == true && title.isNotEmpty() && title != active.title) meetings.updateTitle(id, title)
                    active
                }) { active ->
                    if (active != null) MeetingRecordingService.requestStop(this, id, "user")
                    handler.postDelayed({ publish(true) }, 500)
                }
            }
            "updateMeeting" -> {
                val id = p.getString("id"); val title = p.optString("title").trim()
                val project = p.optString("project").trim().takeIf(String::isNotBlank)
                // The record screen saves the name as it is typed, so it asks for no confirmation toast.
                val quiet = p.optBoolean("quiet")
                background({
                    val previous = meetings.find(id) ?: error("La reunión ya no está disponible.")
                    var changed = false
                    if (title.isNotBlank() && title != previous.title) {
                        check(meetings.updateTitle(id, title)) { "No se pudo guardar el nombre." }
                        changed = true
                    }
                    if (p.has("project") && project != previous.projectName) {
                        check(meetings.updateProject(id, project)) { "No se pudo guardar el proyecto." }
                        changed = true
                    }
                    // A capture already in the account is told about the new name, so the Mac sees it too.
                    if (changed) sessions.current()?.let { AccountCalendar(this, it).notePhoneCaptureEdit(id) }
                    changed
                }) { changed ->
                    publish(true)
                    if (changed) AccountSyncJob.kick(this)
                    if (!quiet) message("Detalles guardados.")
                }
            }
            "accountProjectList" -> accountProjects?.open(p.getInt("view"))
            "leaveAccountProjects" -> accountProjects?.leave()
            "manageAccountProject" -> accountProjects?.manage(p)
            "createProject" -> { val name = p.getString("name"); background({ check(store.addProject(name).isNotBlank()) }) { publish(true) } }
            "schedule", "beginAccountSchedule" -> {
                val session = accountSessions().current() ?: error(getString(R.string.schedule_sign_in))
                val day = LocalDate.parse(p.getString("date"))
                startActivity(Intent(this, AccountCalendarActivity::class.java)
                    .putExtra(AccountCalendarActivity.EXTRA_DAY, day.toString())
                    .putExtra(AccountCalendarActivity.EXTRA_SELECTED_DAY, true)
                    .putExtra(AccountCalendarActivity.EXTRA_NEW_MEETING, true)
                    .putExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE, session.scope)
                    .putExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP, accountSessions().activeStamp()))
            }
            "trash" -> {
                val id = p.getString("id"); val external = p.optBoolean("calendar")
                check(id != pendingStartId) { "Espera a que comience la grabación y luego detenla antes de eliminarla." }
                background({ if (external) check(store.hideOccurrence(id.removePrefix("calendar:"), true)) else setLocalTrashed(id, true) }) {
                    refreshReminders()
                    result(JSONObject().put("trash", JSONObject().put("id", id).put("calendar", external))); publish(true)
                }
            }
            "restore" -> {
                val id = p.getString("id"); val external = p.optBoolean("calendar")
                background({ if (external) check(store.hideOccurrence(id.removePrefix("calendar:"), false)) else setLocalTrashed(id, false) }) {
                    refreshReminders(); publish(true)
                }
            }
            "deleteMeeting" -> deleteMeeting(p.getString("id"))
            "assignProject" -> {
                val e = eventFor(p.getString("id")) ?: error("Actualiza el calendario y vuelve a intentarlo.")
                val project = p.optString("project").trim().takeIf(String::isNotBlank)
                val quiet = p.optBoolean("quiet")
                background({ store.assignProject(e.eventKey, project) }) { publish(true); if (!quiet) message("Proyecto guardado.") }
            }
            "openEvent" -> {
                val e = eventFor(p.getString("id")) ?: error("Actualiza el calendario y vuelve a intentarlo.")
                runCatching {
                    startActivity(Intent(Intent.ACTION_VIEW, Uri.withAppendedPath(CalendarContract.Events.CONTENT_URI, e.eventId.toString()))
                        .putExtra(CalendarContract.EXTRA_EVENT_BEGIN_TIME, e.beginMillis).putExtra(CalendarContract.EXTRA_EVENT_END_TIME, e.endMillis))
                }.onFailure { showError("No hay una app de calendario disponible.") }
            }
            "testNotification" -> sendTestNotification()
            "play" -> play(p.getString("id"))
            "shareAudio" -> {
                val id = p.getString("id")
                background({ meetings.shareIntent(id) ?: meetings.sharePartialFileIntent(id) ?: error("El audio ya no está en este teléfono.") }) { share ->
                    startActivity(Intent.createChooser(share, "Compartir audio"))
                }
            }
            "join" -> joinMeeting(p.getString("id"))
            "openAccountMeeting" -> accountMeeting(p.getString("id"), join = false)
            "note" -> editNote(p.getString("id"))
            "scanQr" -> startActivityForResult(Intent(this, SharedSessionActivity::class.java)
                .putExtra(SharedSessionActivity.EXTRA_SCAN_ON_LAUNCH, true), SHARED_SESSION_SCAN_REQUEST)
            "pair" -> startActivity(Intent(this, SharedSessionActivity::class.java))
            "manageGoogleEventAccess", "manageHallEAccount" -> startActivity(AccountCalendarActivity.accountsIntent(this))
            "createGoogleEvent" -> {
                val date = p.optString("date")
                val day = runCatching { LocalDate.parse(date) }.getOrNull()
                require(day != null && date.length == 10 && date == day.toString()) { "Selecciona una fecha válida en el calendario." }
                startActivity(GoogleEventActivity.intent(this, day))
            }
            "accountCalendar" -> startActivity(Intent(this, AccountCalendarActivity::class.java)
                .putExtra(AccountCalendarActivity.EXTRA_DAY, OrbitaBridgePolicy.accountCalendarDay(p.optString("date"), rangeDate))
                .putExtra(AccountCalendarActivity.EXTRA_SELECTED_DAY, p.optBoolean("selectedDay")))
            "accountTranscripts" -> {
                val session = sessions.current() ?: return
                val stamp = sessions.activeStamp() ?: return
                if (launchStamp != stamp || account.identity?.scope != session.scope) return
                startActivity(Intent(this, AccountCalendarActivity::class.java)
                    .putExtra(AccountCalendarActivity.EXTRA_TRANSCRIPTS, true)
                    .putExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE, session.scope)
                    .putExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP, stamp))
            }
            "calendarAccess" -> if (calendar.hasPermission()) chooseCalendars() else requestCalendarPermission()
            "calendarSettings" -> openAppSettings(CALENDAR_SETTINGS_FALLBACK)
            "calendarAccounts" -> openAccountSyncSettings()
            "reminders" -> chooseReminders()
            "notifications" -> maybeRequestNotifications(force = true)
            "exactAlarms" -> startActivity(Intent(Settings.ACTION_REQUEST_SCHEDULE_EXACT_ALARM, Uri.parse("package:$packageName")))
            "trashList" -> showTrash()
            "toggleSharedProjectsPreview" -> {
                val next = if (p.has("enabled")) p.optBoolean("enabled") else !store.localSharedProjectsPreview
                background({
                    val session = sessions.current() ?: error("Inicia sesión en tu cuenta de Imba Context.")
                    check(session.scope == launchOwnerScope && launchStamp == sessions.activeStamp()) { "La sesión cambió." }
                    LocalStore(this, session.scope).localSharedProjectsPreview = next; next
                }) { enabled ->
                    publish(true)
                    accountProjects?.visibility(true)
                    message(
                        if (enabled) "Vista previa de proyectos compartidos activada."
                        else "Vista previa de proyectos compartidos desactivada.",
                    )
                }
            }
            "sharedProjectInbox" -> {
                val view = p.getInt("view")
                runSharedProjectAction({ _, repo ->
                    JSONObject().put("projectInbox", repo.projectInbox().put("view", view))
                }, onFailure = { result(JSONObject().put("projectInbox", JSONObject().put("view", view).put("unavailable", true))) }) {}
            }
            "sharedProjectLoad" -> loadSharedProjectBridge(p.getString("projectId"), p.optNullableString("ownerUserId"))
            "sharedProjectInvite" -> inviteSharedProjectBridge(p)
            "sharedProjectAcceptInvite" -> acceptSharedInvitationBridge(p.getString("token"))
            "sharedProjectApproveMember" -> approveSharedMemberBridge(p)
            "sharedProjectUpdateMember" -> updateSharedMemberBridge(p)
            "sharedProjectRevokeMember" -> revokeSharedMemberBridge(p)
            "sharedProjectTransferOwner" -> transferSharedOwnerBridge(p)
            "sharedProjectLeave" -> leaveSharedProjectBridge(p)
            "sharedProjectSetAutoShare" -> setSharedAutoShareBridge(p)
            "sharedProjectLoadVisibility" -> loadMeetingVisibilityBridge(p)
            "sharedProjectSetVisibility" -> setMeetingVisibilityBridge(p)
            "sharedProjectCreateItem" -> createContextItemBridge(p)
            "sharedProjectShareGhEvidence" -> shareGitHubEvidenceBridge(p)
            "confirmContextSegment" -> confirmContextSegmentBridge(p)
            "refreshContextSegments" -> refreshContextSegmentsBridge(p)
        }
    }

    private fun sharedProjectErrorText(error: Throwable): String {
        val reason = (error as? AccountHttpError)?.reason
        return when (reason) {
            "last_admin_required" -> "Eres el último administrador. Transfiere la propiedad o designa otro administrador antes de salir."
            "membership_revoked" -> "Se revocó tu acceso a este proyecto compartido y se limpiaron sus datos locales."
            "shared_projects_disabled" -> "El servidor aún no tiene activos los proyectos compartidos."
            "recipient_mismatch" -> "Esta invitación corresponde a otro correo."
            "invalid_invitation" -> "Invitación no encontrada."
            "invitation_expired" -> "La invitación caducó."
            "invitation_revoked" -> "La invitación fue revocada."
            "invitation_already_consumed" -> "Esta invitación ya fue usada."
            "guest_read_only", "insufficient_role" -> "Tu rol en el proyecto no permite esta acción."
            else -> error.message ?: GENERIC_ERROR
        }
    }

    private fun runSharedProjectAction(
        work: (AccountSession, SharedProjectRepository) -> JSONObject,
        onFailure: () -> Unit = {},
        onSuccess: (JSONObject) -> Unit,
    ) {
        background(
            work = {
                val session = sessions.current() ?: error("Inicia sesión en tu cuenta de Imba Context.")
                check(session.scope == launchOwnerScope && launchStamp == sessions.activeStamp()) { "La sesión cambió." }
                val repo = boundSharedProjectRepository(this, sessions, session, launchStamp)
                check(repo.isEnabled()) {
                    "Activa proyectos compartidos en Ajustes para usar esta función."
                }
                work(session, repo)
            },
            onError = { err ->
                onFailure()
                if (err is AccountHttpError && (err.purgeCaches || err.reason == "membership_revoked")) {
                    err.projectId?.let { pid ->
                        result(JSONObject().put("sharedProjectPurged", JSONObject().put("projectId", pid)))
                    }
                    publish(true)
                }
            },
            ui = { payload ->
                result(payload)
                onSuccess(payload)
            },
        )
    }

    private fun buildSharedProjectPayload(session: AccountSession, repo: SharedProjectRepository, projectId: String, ownerUserId: String?): JSONObject {
        if (!ownerUserId.isNullOrBlank() && ownerUserId != session.userId) {
            try {
                repo.refreshCacheGrant(projectId, ownerUserId)
            } catch (error: Exception) {
                if (!isOfflineFailure(error)) throw error
            }
        }
        val memberships = runCatching { repo.listMemberships(projectId, ownerUserId) }.getOrElse { err ->
            sharedProjectCachedFallback(err) { repo.cachedMemberships(projectId) }
        }
        val autoShare = runCatching { repo.getAutoShare(projectId, ownerUserId) }.getOrElse { err ->
            sharedProjectCachedFallback(err) { repo.cachedAutoShare(projectId) }
        }
        val bundle = runCatching { repo.getBundle(projectId, ownerUserId) }.getOrElse { err ->
            sharedProjectCachedFallback(err) { repo.cachedBundle(projectId) }
        }
        val items = runCatching { repo.listContextItems(projectId, includeOwnDrafts = true, ownerUserId = ownerUserId) }
            .getOrElse { err ->
                sharedProjectCachedFallback(err) { bundle?.allItems.orEmpty() }
            }
        val payload = sharedProjectPayload(projectId, session.userId, ownerUserId, memberships, autoShare, bundle, items)
        // Suggestions stay within the owner's project. A joined project can have the same name.
        if (memberships?.ownerUserId == session.userId && memberships.canInvite && memberships.projectId == projectId) {
            val cal = AccountCalendar(this, session)
            val project = cal.projectSummary().objects().firstOrNull {
                it.optString("id") == projectId && !it.optBoolean("archived") && !it.optBoolean("pending")
            }
            if (project != null) {
                val local = LocalStore(this, session.scope)
                val excluded = (memberships.memberships.mapNotNull { it.memberEmail } +
                    memberships.pendingInvitationEmails + listOfNotNull(session.email) +
                    LinkedGoogleCalendars(this, session.scope).emails() + local.projectSetupInvited(projectId) +
                    local.projectSetupPendingInvites(projectId)).map { it.trim().lowercase(Locale.ROOT) }.toSet()
                val candidates = ProjectSetupCandidates.suggestions(cal.cached(), project.getString("name"), excluded = excluded)
                val counts = candidates.associate { it.address to it.meetings }
                val saved = local.projectSetupPeople(projectId).mapNotNull(ProjectSetupCandidates::address)
                val suggestions = (saved + counts.keys).distinct().filterNot { it in excluded }.take(100)
                payload.getJSONObject("sharedProject").put("suggestions", JSONArray(suggestions.map { email ->
                    JSONObject().put("email", email).put("meetings", counts[email] ?: 0).put("saved", email in saved)
                }))
            }
        }
        return payload
    }

    private fun loadSharedProjectBridge(projectId: String, ownerUserId: String?) {
        runSharedProjectAction({ session, repo -> buildSharedProjectPayload(session, repo, projectId, ownerUserId) },
            onFailure = { result(JSONObject().put("sharedProject", JSONObject().put("projectId", projectId).put("unavailable", true))) }) {}
    }

    private fun inviteSharedProjectBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        // The page sends only after its review dialog's explicit "Enviar"; anything else creates nothing.
        if (!p.optBoolean("confirmed", false)) {
            result(JSONObject().put("sharedInviteFailed", JSONObject().put("projectId", projectId).put("requestId", p.optString("requestId"))))
            return
        }
        val ownerUserId = p.optNullableString("ownerUserId")
        val role = SharedProjectRole.fromWire(p.optString("role")) ?: SharedProjectRole.MEMBER
        val scope = HistoricalScope.fromWire(p.optString("historicalScope")) ?: HistoricalScope.FROM_JOIN
        val req = SharedProjectInvitationRequest(
            projectId = projectId,
            targetEmail = p.getString("targetEmail"),
            role = role,
            historicalScope = scope,
            explicitItemIds = p.optJSONArray("explicitItemIds")?.toNonBlankStringList().orEmpty(),
            requiresApproval = p.optBoolean("requiresApproval", false),
            ownerUserId = ownerUserId,
        )
        val requestId = p.optString("requestId")
        runSharedProjectAction({ _, repo ->
            val created = repo.createInvitation(req)
            // A later refresh failure must not turn a confirmed invitation into an apparent failure.
            JSONObject().put("sharedInvitationCreated", created.toJson().put("requestId", requestId))
        }, onFailure = {
            result(JSONObject().put("sharedInviteFailed", JSONObject().put("projectId", projectId).put("requestId", requestId)))
        }) {}
    }

    private fun acceptSharedInvitationBridge(token: String) {
        runSharedProjectAction({ _, repo ->
            val accepted = repo.acceptInvitation(token)
            AccountSyncJob.kick(this)
            JSONObject().put("sharedInvitationAccepted", accepted)
        }) {
            accountProjects?.visibility(true)
            message(if (it.optJSONObject("sharedInvitationAccepted")?.optString("status") == "pending_approval") "Solicitud pendiente de aprobación." else "Te uniste al proyecto.")
        }
    }

    private fun approveSharedMemberBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val memberUserId = p.getString("memberUserId")
        val ownerUserId = p.optNullableString("ownerUserId")
        runSharedProjectAction({ session, repo ->
            repo.approveMembership(projectId, memberUserId, ownerUserId)
            buildSharedProjectPayload(session, repo, projectId, ownerUserId)
        }) { message("Miembro aprobado.") }
    }

    private fun updateSharedMemberBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val memberUserId = p.getString("memberUserId")
        val ownerUserId = p.optNullableString("ownerUserId")
        val role = p.optNullableString("role")?.let(SharedProjectRole::fromWire)
        val scope = p.optNullableString("historicalScope")?.let(HistoricalScope::fromWire)
        runSharedProjectAction({ session, repo ->
            repo.updateMembership(projectId, memberUserId, role = role, historicalScope = scope, ownerUserId = ownerUserId)
            buildSharedProjectPayload(session, repo, projectId, ownerUserId)
        }) { message("Permisos actualizados.") }
    }

    private fun revokeSharedMemberBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val memberUserId = p.getString("memberUserId")
        val ownerUserId = p.optNullableString("ownerUserId")
        runSharedProjectAction({ session, repo ->
            repo.offboardMember(projectId, memberUserId, ownerUserId)
            buildSharedProjectPayload(session, repo, projectId, ownerUserId)
        }) { message("Acceso revocado.") }
    }

    private fun transferSharedOwnerBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val newOwnerUserId = p.getString("newOwnerUserId")
        val ownerUserId = p.optNullableString("ownerUserId")
        val prevRole = SharedProjectRole.fromWire(p.optString("previousOwnerRole")) ?: SharedProjectRole.ADMIN
        runSharedProjectAction({ session, repo ->
            val res = repo.transferOwnership(projectId, newOwnerUserId, prevRole, ownerUserId)
            val nextOwner = res.optNullableString("ownerUserId") ?: newOwnerUserId
            buildSharedProjectPayload(session, repo, projectId, nextOwner)
        }) { message("Propiedad transferida.") }
    }

    private fun leaveSharedProjectBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val ownerUserId = p.optNullableString("ownerUserId")
        runSharedProjectAction({ _, repo ->
            repo.leaveProject(projectId, ownerUserId)
            JSONObject().put("sharedProjectLeft", JSONObject().put("projectId", projectId))
        }) {
            publish(true)
            accountProjects?.visibility(true)
            message("Saliste del proyecto compartido.")
        }
    }

    private fun setSharedAutoShareBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val enabled = p.optBoolean("autoShareProjectMeetings")
        val ownerUserId = p.optNullableString("ownerUserId")
        val domains = p.optJSONArray("internalDomains")?.toNonBlankStringList()
        runSharedProjectAction({ session, repo ->
            repo.setAutoShare(projectId, enabled, domains, ownerUserId)
            buildSharedProjectPayload(session, repo, projectId, ownerUserId)
        }) {
            message(if (enabled) "Auto-compartir activado para este proyecto." else "Auto-compartir desactivado.")
        }
    }

    private fun loadMeetingVisibilityBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val rawMeetingId = p.getString("meetingId")
        val meetingId = resolveTranscriptMeetingId(rawMeetingId)
        val ownerUserId = p.optNullableString("ownerUserId")
        runSharedProjectAction({ _, repo ->
            val state = repo.getMeetingVisibility(projectId, meetingId, ownerUserId)
            JSONObject().put("meetingVisibility", state.toJson().put("rawMeetingId", rawMeetingId))
        }) {}
    }

    private fun setMeetingVisibilityBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val rawMeetingId = p.getString("meetingId")
        val meetingId = resolveTranscriptMeetingId(rawMeetingId)
        val mode = MeetingVisibilityMode.fromWire(p.optString("visibilityMode"))
        val ownerUserId = p.optNullableString("ownerUserId")
        val invited = p.optJSONArray("invitedEmails")?.toNonBlankStringList()
        val confirmed = p.optJSONArray("confirmedAttendees")?.toNonBlankStringList()
        val signal = if (invited != null || confirmed != null) {
            CalendarSignal(invitedEmails = invited.orEmpty(), confirmedAttendees = confirmed.orEmpty())
        } else null
        runSharedProjectAction({ _, repo ->
            val state = repo.setMeetingVisibility(projectId, meetingId, mode, signal, ownerUserId)
            JSONObject().put("meetingVisibility", state.toJson().put("rawMeetingId", rawMeetingId))
        }) {
            publish(true)
            message(
                if (mode == MeetingVisibilityMode.PRIVATE_OVERRIDE) "Reunión marcada como privada (excepción)."
                else "Visibilidad del proyecto actualizada.",
            )
        }
    }

    private fun createContextItemBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val ownerUserId = p.optNullableString("ownerUserId")
        val kind = requireNotNull(ContextArtifactKind.fromWire(p.optString("artifactKind"))) {
            "Tipo de contexto inválido."
        }
        runSharedProjectAction({ session, repo ->
            repo.createContextItem(
                projectId = projectId,
                artifactKind = kind,
                title = p.getString("title"),
                sourceType = p.optString("sourceType").ifBlank { "meeting" },
                sourceId = p.optString("sourceId").ifBlank { "manual" },
                excerptQuote = p.getString("excerptQuote"),
                bodyMd = p.optString("bodyMd"),
                claimStatus = p.optNullableString("claimStatus"),
                sourceRef = p.optString("sourceRef"),
                repoFullName = p.optString("repoFullName"),
                ownerUserId = ownerUserId,
            )
            buildSharedProjectPayload(session, repo, projectId, ownerUserId)
        }) { message("Elemento de contexto guardado.") }
    }

    private fun shareGitHubEvidenceBridge(p: JSONObject) {
        val projectId = p.getString("projectId")
        val bindingId = p.getString("bindingId")
        val ownerUserId = p.optNullableString("ownerUserId")
        runSharedProjectAction({ session, repo ->
            repo.shareGitHubEvidence(
                projectId = projectId,
                bindingId = bindingId,
                title = p.optNullableString("title"),
                bodyMd = p.optNullableString("bodyMd"),
                sourceRef = p.optNullableString("sourceRef"),
                excerptQuote = p.optNullableString("excerptQuote"),
                ownerUserId = ownerUserId,
            )
            buildSharedProjectPayload(session, repo, projectId, ownerUserId)
        }) { message("Evidencia técnica compartida.") }
    }

    private fun confirmContextSegmentBridge(p: JSONObject) {
        val rawMeetingId = p.optString("meetingId").trim()
        val targetProjectId = p.optString("targetProjectId").trim()
        val segmentIds = p.optJSONArray("segmentIds")?.toNonBlankStringList().orEmpty()
        val initiativeTag = p.optNullableString("initiativeTag")
        val matchPhrases = p.optJSONArray("matchPhrases")?.toNonBlankStringList().orEmpty()
        val notes = p.optString("notes")
        val ownerUserId = p.optNullableString("ownerUserId")
        background({
            val session = sessions.current() ?: error("Inicia sesión en tu cuenta de Imba Context.")
            check(session.scope == launchOwnerScope && launchStamp == sessions.activeStamp()) { "La sesión cambió." }
            val cal = AccountCalendar(this, session)
            val meetingId = resolveTranscriptMeetingId(rawMeetingId)
            val outcome = cal.confirmContextSegment(
                meetingId = meetingId,
                targetProjectId = targetProjectId,
                segmentIds = segmentIds,
                initiativeTag = initiativeTag,
                matchPhrases = matchPhrases,
                notes = notes,
                ownerUserId = ownerUserId,
            ) { path, method, body, bytes ->
                AccountTransport.request(session.origin, path, method, session.token, body, bytes)
            }
            val updatedSegments = cal.cachedContextSegments(meetingId) ?: JSONArray()
            JSONObject(outcome.toString())
                .put("meetingId", meetingId)
                .put("rawMeetingId", rawMeetingId)
                .put("targetProjectId", targetProjectId)
                .put("segmentIds", JSONArray(segmentIds))
                .put("segments", updatedSegments)
        }) { outcome ->
            result(JSONObject().put("contextSegmentConfirmed", outcome))
            publish(true)
            AccountSyncJob.kick(this)
            message("Contexto confirmado.")
        }
    }

    private fun refreshContextSegmentsBridge(p: JSONObject) {
        val rawMeetingId = p.optString("meetingId").trim()
        if (rawMeetingId.isEmpty()) return
        background({
            val session = sessions.current() ?: error("Inicia sesión en tu cuenta de Imba Context.")
            check(session.scope == launchOwnerScope && launchStamp == sessions.activeStamp()) { "La sesión cambió." }
            val cal = AccountCalendar(this, session)
            val meetingId = resolveTranscriptMeetingId(rawMeetingId)
            cal.refreshMeetingContextSegments(meetingId) { path, method, body, bytes ->
                AccountTransport.request(session.origin, path, method, session.token, body, bytes)
            }
        }) { publish(true) }
    }

    /** Runs store/file work on [io], then [ui] on the UI thread; a failure shows its (Spanish) message. */
    private fun <T> background(work: () -> T, onError: (Throwable) -> Unit = {}, ui: (T) -> Unit) {
        io.execute {
            if (launchStamp != sessions.activeStamp()) return@execute
            val outcome = runCatching(work)
            runOnUiThread {
                if (isFinishing || isDestroyed || launchStamp != sessions.activeStamp()) return@runOnUiThread
                outcome.onSuccess { runCatching { ui(it) }.onFailure { showError(sharedProjectErrorText(it)) } }
                    .onFailure { onError(it); showError(sharedProjectErrorText(it)) }
            }
        }
    }

    private fun requestScreenConsent(id: String) {
        if (!foreground || preview || pendingScreenConsent != null || screenDialog?.isShowing == true) return
        if (MeetingRecordingService.activePersonalMeetingId != id || MeetingRecordingService.screenRecordingMeetingId != null) {
            showError("Solo puedes iniciar una captura durante la grabación de esta reunión.")
            return
        }
        if (!MeetingRecordingService.canShowScreenNotification(this)) {
            val settings = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            AlertDialog.Builder(this).setTitle("Activa el aviso de grabación")
                .setMessage("Activa las notificaciones de Imba Context y el canal «Grabación de reuniones» para ver cuándo se captura la pantalla.")
                .setPositiveButton("Abrir ajustes") { _, _ -> runCatching { startActivity(settings) }.onFailure {
                    showError("Abre Ajustes de Android › Apps › Imba Context › Notificaciones.")
                } }.setNegativeButton("Cancelar", null).show()
            return
        }
        screenDialog = AlertDialog.Builder(this).setTitle("¿Grabar la pantalla de esta reunión?")
            .setMessage("Android te pedirá elegir qué compartir. Si eliges toda la pantalla, pueden aparecer mensajes y notificaciones. " +
                "Avisa a los participantes antes de continuar. El video se guarda en este teléfono. Imba Context no lo envía a ningún servicio de IA. " +
                "Verás un aviso mientras grabas y podrás detener la captura desde Imba Context.")
            .setNegativeButton("Cancelar", null)
            .setPositiveButton("Elegir qué compartir") { _, _ ->
                if (!foreground || MeetingRecordingService.activePersonalMeetingId != id ||
                    MeetingRecordingService.screenRecordingMeetingId != null) {
                    showError("La grabación de esta reunión terminó o cambió.")
                    return@setPositiveButton
                }
                if (!MeetingRecordingService.canShowScreenNotification(this)) {
                    showError("Activa las notificaciones de «Grabación de reuniones» y vuelve a intentarlo.")
                    return@setPositiveButton
                }
                val request = ScreenConsent(id, nextScreenRequest.getAndUpdate { if (it == 0x7fff) FIRST_SCREEN_REQUEST else it + 1 })
                pendingScreenConsent = request
                runCatching {
                    val manager = checkNotNull(getSystemService(MediaProjectionManager::class.java))
                    startActivityForResult(manager.createScreenCaptureIntent(), request.requestCode)
                }.onFailure {
                    pendingScreenConsent = null
                    showError("Android no pudo abrir el permiso de captura de pantalla.")
                }
            }.show().also { dialog -> dialog.setOnDismissListener { if (screenDialog === dialog) screenDialog = null } }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (transcriptExport.result(requestCode, resultCode, data)) return
        if (transcriptActions.result(requestCode, resultCode, data)) return
        val request = pendingScreenConsent ?: return
        if (request.requestCode != requestCode) return
        // Consume the exact request once. Recreation or process death drops it and requires fresh consent.
        pendingScreenConsent = null
        if (resultCode != RESULT_OK || data == null || isFinishing || isDestroyed) return
        if (MeetingRecordingService.activePersonalMeetingId != request.meetingId ||
            MeetingRecordingService.screenRecordingMeetingId != null ||
            !MeetingRecordingService.canShowScreenNotification(this) ||
            !MeetingRecordingService.startScreen(this, request.meetingId, resultCode, data)) {
            message("No se inició la captura. Comprueba la reunión y el aviso de grabación antes de volver a intentarlo.")
        }
    }

    /** Resolve clips within the selected local meeting. No path or URI crosses the WebView bridge. */
    private fun showScreenClips(id: String, play: Boolean) {
        background({
            val meeting = meetings.find(id)
            if (meeting == null || meeting.trashedAtMs != null) emptyList() else MeetingScreenClips.list(this, id).mapIndexed { index, clip ->
                val timing = MeetingScreenClips.timing(clip)?.label() ?: "Inicio desconocido"
                clip to "Video ${index + 1} · ${timing}"
            }
        }) { files ->
            if (!play) {
                result(JSONObject().put("screenClips", JSONObject().put("id", id).put("count", files.size)))
            } else if (foreground) {
                when (files.size) {
                    0 -> message("Esta reunión no tiene videos de pantalla guardados.")
                    1 -> playScreenClip(id, files.single().first, files.single().second)
                    else -> AlertDialog.Builder(this).setTitle("Videos de esta reunión")
                        .setItems(files.map { it.second }.toTypedArray()) { _, i -> playScreenClip(id, files[i].first, files[i].second) }
                        .setNegativeButton("Cerrar", null).show()
                }
            }
        }
    }

    private fun playScreenClip(id: String, file: File, label: String) {
        screenDialog?.dismiss()
        val video = VideoView(this)
        val controls = MediaController(this)
        val dialog = AlertDialog.Builder(this).setTitle(label)
            .setView(video).setPositiveButton("Cerrar", null)
            .setNeutralButton("Eliminar video") { _, _ ->
                AlertDialog.Builder(this).setTitle("¿Eliminar este video del teléfono?")
                    .setMessage("$label. Se conservarán el audio de la reunión y sus otros videos.")
                    .setNegativeButton("Cancelar", null).setPositiveButton("Eliminar") { _, _ ->
                        background({ MeetingScreenClips.deleteClip(this, id, file) }) { deleted ->
                            if (!deleted) message("No se pudo eliminar este video.")
                            showScreenClips(id, play = false)
                        }
                    }.show()
            }.create()
        screenDialog = dialog
        dialog.setOnDismissListener {
            controls.hide()
            video.stopPlayback()
            if (screenDialog === dialog) screenDialog = null
        }
        dialog.show()
        video.setMediaController(controls)
        video.setOnPreparedListener { video.start() }
        video.setOnErrorListener { _, _, _ ->
            dialog.dismiss()
            message("No se pudo reproducir este video.")
            true
        }
        video.setVideoPath(file.absolutePath)
    }

    // --- Recording -------------------------------------------------------------------------------------------

    private data class TranscriptionChoice(val calendar: AccountCalendar, val recording: MobileMeeting?,
                                             val provider: String?, val upload: JSONObject?, val authorized: Boolean,
                                             val chosen: Boolean)

    private fun choosePersonalTranscription(id: String?) {
        if (preview) { showError("La transcripción de voz no está disponible en esta versión de prueba."); return }
        background({
            val session = sessions.current() ?: error("Inicia sesión en tu cuenta de Imba Context.")
            val cal = AccountCalendar(this, session)
            val recording = id?.let { meetings.find(it) ?: error("La grabación ya no está disponible.") }
            if (recording != null && cal.phoneTranscripts.state(recording.id) == null) {
                check(meetings.completedAudio(recording.id) != null) {
                    "Esta grabación todavía no tiene un archivo de audio completo en este teléfono."
                }
            }
            TranscriptionChoice(cal, recording, cal.personalTranscriptions.consent()?.provider,
                id?.let(cal::upload), id?.let(cal.personalTranscriptions::previouslyAuthorized) == true,
                cal.personalTranscriptions.defaultChosen() ||
                    cal.personalTranscriptions.defaultUnknown(meetings.recordedBefore()))
        }) { choice ->
            if (!foreground) return@background
            val cal = choice.calendar
            if (sessions.current() != cal.session) return@background
            val features = cal.features()
            val destination = cal.session.email ?: "Tu cuenta de Imba Context"
            if (id != null && cal.phoneTranscripts.state(id) != null) {
                showLocalTranscriptOptions(cal, id)
                return@background
            }
            if (choice.authorized && features.audioStorage) {
                val state = choice.upload
                val text = when {
                    state == null -> "El envío ya se autorizó. Consulta la reunión y la transcripción en el calendario de tu cuenta."
                    state.has("problem") -> "El envío requiere atención. Puedes reintentarlo con el mismo proveedor y la misma grabación."
                    else -> "En cola. La subida se reanuda cuando hay conexión. Tu audio sigue guardado aquí."
                }
                val dialog = AlertDialog.Builder(this).setTitle("Transcripción de esta grabación")
                    .setMessage(text + "\n\n" + destination).setNegativeButton("Cerrar", null)
                    .setNeutralButton("Ver mi cuenta") { _, _ -> startActivity(Intent(this, AccountCalendarActivity::class.java)) }
                if (state?.has("problem") == true && id != null) dialog.setPositiveButton("Reintentar") { _, _ ->
                    background({ check(sessions.current() == cal.session)
                        cal.retryUpload(id); AccountSyncJob.schedule(this) }) { message("Reintento en cola.") }
                }
                dialog.show()
                return@background
            }
            val providers = features.transcriptionProviders(includePrivateAudio = false)
            if (providers.isEmpty()) {
                AccountSyncJob.kick(applicationContext)
                showError("Todavía no se ha confirmado la transcripción para esta cuenta. Conéctate y vuelve a intentarlo.")
                return@background
            }
            val labels = providers.map(AgendaCopy::providerName).toMutableList()
            val options = providers.map { provider ->
                when (provider) {
                    "speechmatics", "deepgram" -> AgendaCopy.providerName(provider) + " · español e inglés"
                    else -> AgendaCopy.providerName(provider)
                }
            }.toMutableList()
            if (id == null) options.add("Desactivar transcripción automática")
            // A fresh install transcribes on this phone without being asked, so the line says what will
            // happen rather than what was stored. Anything else reads as off until the owner says otherwise.
            val effective = choice.provider
                ?: ON_DEVICE_TRANSCRIPTION.takeIf { !choice.chosen && it in providers }
            // Until the owner picks, a Imba-Context account with cloud transcription sends recordings of up to
            // ~25 MB there; only longer ones stay on this phone. Say that instead of "En este teléfono".
            val cloudDefault = id == null && !choice.chosen && effective == ON_DEVICE_TRANSCRIPTION && cal.silentDefaultUsesCloud()
            val current = if (id != null) "" else " · " + (if (cloudDefault) "En la nube con tu cuenta Imba Context" else
                effective?.takeIf { it in providers }?.let(AgendaCopy::providerName) ?: "Desactivada")
            val defaultLocale = cal.personalTranscriptions.recognitionLocale()
            val language = if (id == null && effective == ON_DEVICE_TRANSCRIPTION && !cloudDefault) " · " + speechLanguageName(defaultLocale) else ""
            AlertDialog.Builder(this).setTitle("Transcripción" + current + language)
                .setItems(options.toTypedArray()) { _, index ->
                    val provider = providers.getOrNull(index)
                    if (provider == null) {
                        updatePersonalTranscription(choice, null)
                    } else if (provider == ON_DEVICE_TRANSCRIPTION) {
                        AlertDialog.Builder(this).setTitle(if (id == null) "¿Transcribir las próximas grabaciones?" else "¿Transcribir en este teléfono?")
                            .setMessage(localTranscriptConsent(id == null, cal.session, defaultLocale))
                            .setNegativeButton("Cancelar", null)
                            .setPositiveButton(if (id == null) "Activar" else "Transcribir y sincronizar") { _, _ ->
                                updatePersonalTranscription(choice, provider, defaultLocale)
                            }.show()
                    } else {
                        val what = if (id == null) "El audio de las futuras grabaciones del teléfono" else "El audio de «${choice.recording?.title}»"
                        AlertDialog.Builder(this).setTitle(if (id == null) "¿Activar la transcripción automática?" else "¿Enviar esta grabación?")
                            .setMessage("$what se enviará a tu cuenta Imba Context y a ${labels[index]} para transcribir. El proveedor puede cobrar por los minutos de audio. " +
                                "La transcripción estará disponible en los dispositivos que usen esa cuenta. " +
                                "Confirma que los participantes autorizan el envío.\n\n$destination")
                            .setNegativeButton("Cancelar", null)
                            .setPositiveButton(if (id == null) "Activar" else "Enviar y transcribir") { _, _ -> updatePersonalTranscription(choice, provider) }.show()
                    }
                }.setNegativeButton("Cancelar", null).show()
        }
    }

    private fun showLocalTranscriptOptions(cal: AccountCalendar, id: String) {
        val jobs = cal.phoneTranscripts
        val phase = jobs.state(id)?.optString("phase")
        val labels = buildList {
            if (jobs.hasLocalText(id)) { add("Compartir .md"); add("Copiar transcripción"); add("Guardar .md") }
            if (phase == "synced") add("Abrir transcripciones de mi cuenta")
            if (jobs.canRetry(id)) add("Reintentar")
        }
        val builder = AlertDialog.Builder(this).setNegativeButton("Cerrar", null)
        val status = jobs.statusText(id).orEmpty()
        if (labels.isEmpty()) builder.setTitle("Transcripción del teléfono").setMessage(status)
        else {
            builder.setTitle(status)
            builder.setItems(labels.toTypedArray()) { _, index ->
                if (sessions.current() != cal.session) return@setItems
                when (labels[index]) {
                    "Reintentar" -> {
                        val stamp = sessions.activeStamp()
                        val failure = jobs.notificationFailure(id)
                        if (stamp != null && failure != null && sessions.current() == cal.session)
                            beginPhoneTranscriptRetry(PhoneTranscriptReminder.retryIntent(this,
                                PhoneTranscriptReminder.Target(id, true, failure), stamp))
                    }
                    "Compartir .md" -> withMeetingTranscript(cal, id) {
                        transcriptActions.share(it.markdown, it.fileName, it.subject)
                    }
                    "Copiar transcripción" -> withMeetingTranscript(cal, id) { transcriptActions.copy(it.markdown) }
                    "Guardar .md" -> withMeetingTranscript(cal, id) {
                        transcriptActions.download(it.markdown, it.fileName)
                    }
                    else -> handle("accountTranscripts", JSONObject())
                }
            }
        }
        builder.show()
    }

    /** One tap: shares the meeting's full-context `.md` file attachment via FileProvider (`EXTRA_STREAM`). */
    private fun shareMeetingMarkdown(id: String?) {
        if (id == null || preview) return
        val session = sessions.current() ?: return
        withMeetingTranscript(AccountCalendar(this, session), id) {
            transcriptActions.share(it.markdown, it.fileName, it.subject)
        }
    }

    /** One tap: saves the meeting's full-context `.md` file via Android's document picker. */
    private fun saveMeetingMarkdown(id: String?) {
        if (id == null || preview) return
        val session = sessions.current() ?: return
        withMeetingTranscript(AccountCalendar(this, session), id) {
            transcriptActions.download(it.markdown, it.fileName)
        }
    }

    /**
     * Shares an existing public link for an already-synced account transcript, or asks before minting
     * one (never silently publishing a local-only recording and never duplicating a link created on
     * another device).
     */
    private fun shareOrCreateLink(id: String?) {
        if (id == null || preview) return
        val session = sessions.current() ?: return
        background({
            check(sessions.current() == session && launchStamp == sessions.activeStamp())
            val cal = AccountCalendar(this, session)
            check(cal.features().shareLinks) { "Tu cuenta aún no admite enlaces compartidos." }
            val remoteMeetingId = resolveTranscriptMeetingId(id)
            val remoteRow = cal.cached().firstOrNull { !it.optBoolean("deleted") && it.optString("id") == remoteMeetingId }
            val remoteRecording = remoteRow?.optJSONArray("recordings")?.objects()?.firstOrNull {
                inlineTranscript(it) != null || hasRemoteTranscript(it)
            }
            val recordingId = remoteRecording?.optNullableString("id")
                ?: error("Esta transcripción todavía no está en tu cuenta.")
            val title = remoteRow.optString("title").ifBlank { "Reunión" }
            val plan = cal.shareLinks.resolvePlan(remoteMeetingId, recordingId) { path, method, body, bytes ->
                if (sessions.current()?.token != session.token || launchStamp != sessions.activeStamp()) {
                    throw java.io.IOException("Session changed")
                }
                AccountTransport.request(session.origin, path, method, session.token, body, bytes)
            }
            Triple(Triple(remoteMeetingId, recordingId, title), cal, plan)
        }) { (target, cal, plan) ->
            if (isFinishing || isDestroyed || sessions.current() != session || launchStamp != sessions.activeStamp()) return@background
            val (meetingId, recordingId, title) = target
            val subject = TranscriptMarkdown.subject(title)
            fun runShareMutation(work: (AccountCalendar, (String, String, JSONObject?, ByteArray?) -> JSONObject) -> JSONObject) {
                background({
                    check(sessions.current() == session && launchStamp == sessions.activeStamp())
                    work(cal) { path, method, body, bytes ->
                        if (sessions.current()?.token != session.token || launchStamp != sessions.activeStamp()) {
                            throw java.io.IOException("Session changed")
                        }
                        AccountTransport.request(session.origin, path, method, session.token, body, bytes)
                    }
                }) { stored ->
                    if (!isFinishing && !isDestroyed && sessions.current() == session && launchStamp == sessions.activeStamp()) {
                        transcriptActions.shareLink(stored.getString("url"), subject)
                    }
                }
            }
            when (plan) {
                is ShareLinkPlan.Reuse -> transcriptActions.shareLink(plan.url, subject)
                is ShareLinkPlan.ReplaceRemote -> AlertDialog.Builder(this)
                    .setTitle("Ya existe un enlace activo")
                    .setMessage("Esta transcripción ya tiene un enlace público creado en otro dispositivo. Por seguridad no se puede volver a mostrar. ¿Quieres desactivarlo y crear uno nuevo?")
                    .setNegativeButton("Cancelar", null)
                    .setPositiveButton("Desactivar y crear nuevo") { _, _ ->
                        runShareMutation { c, req ->
                            c.shareLinks.replaceRemoteAndCreate(meetingId, recordingId, ZoneId.systemDefault().id, plan.activeShareIds, request = req)
                        }
                    }.show()
                is ShareLinkPlan.CreateNew -> AlertDialog.Builder(this)
                    .setTitle("¿Crear un enlace público?")
                    .setMessage("Cualquiera con el enlace podrá leer esta transcripción sin iniciar sesión. Caduca en ${AccountShareLinks.DEFAULT_DAYS} días y puedes desactivarlo cuando quieras, pero un enlace ya enviado no se puede recuperar.")
                    .setNegativeButton("Cancelar", null)
                    .setPositiveButton("Crear y compartir") { _, _ ->
                        runShareMutation { c, req ->
                            c.shareLinks.create(meetingId, recordingId, ZoneId.systemDefault().id, request = req)
                        }
                    }.show()
            }
        }
    }

    /**
     * One tap on the meeting itself: this meeting's transcript, as Markdown, on
     * the clipboard.
     */
    private fun copyPhoneTranscript(id: String?) {
        if (id == null || preview) return
        val session = sessions.current() ?: return
        withMeetingTranscript(AccountCalendar(this, session), id) { transcriptActions.copy(it.markdown) }
    }

    /** One transcript rendered as Markdown, with the names its file and its share sheet use. */
    private class SharedTranscript(val markdown: String, val fileName: String, val subject: String)

    /**
     * Reads this meeting's transcript off the UI thread (from local phone text or synced cloud transcript),
     * renders full meeting context through [TranscriptMarkdown], and hands the result back on the main thread.
     *
     * The session is checked on both sides of the read, so a sign-out while loading can never leak text.
     */
    private fun withMeetingTranscript(cal: AccountCalendar, id: String, use: (SharedTranscript) -> Unit) {
        val events = calendarEvents
        background({
            check(sessions.current() == cal.session)
            val isAccountMeeting = id.startsWith(ACCOUNT_MEETING_PREFIX)
            val meeting = if (isAccountMeeting) null else meetings.find(id)
            val remoteMeetingId = resolveTranscriptMeetingId(id)
            val remoteRow = cal.cached().firstOrNull { !it.optBoolean("deleted") && it.optString("id") == remoteMeetingId }
            val remoteRecording = remoteRow?.optJSONArray("recordings")?.objects()?.firstOrNull {
                inlineTranscript(it) != null || hasRemoteTranscript(it)
            }
            val text = (if (isAccountMeeting) null else cal.phoneTranscripts.localText(id))
                ?: remoteRecording?.let { rec ->
                    inlineTranscript(rec) ?: cal.loadTranscript(remoteMeetingId, rec.getString("id")) { path ->
                        if (sessions.current()?.token != cal.session.token) throw java.io.IOException("Session changed")
                        AccountTransport.requestText(cal.session.origin, path, cal.session.token)
                    }
                }
                ?: error("Esta grabación todavía no tiene transcripción disponible.")
            check(sessions.current() == cal.session)
            val noteKey = meeting?.sourceEventKey
                ?.let { source -> events.firstOrNull { it.occurrenceId == source || it.eventKey == source }?.eventKey }
                ?: if (isAccountMeeting) "mobile:$remoteMeetingId" else "mobile:$id"
            val localNote = runCatching { store.noteFor(noteKey) }.getOrNull()?.trim()?.ifEmpty { null }
            val remoteNote = remoteRow?.optNullableString("notes")
            val combinedNotes = listOfNotNull(remoteNote, localNote).distinct().joinToString("\n\n").ifEmpty { null }
            val start = meeting?.let { it.recordingStartedAtMs ?: it.scheduledStartAtMs ?: it.createdAtMs }
                ?.let { java.time.Instant.ofEpochMilli(it).atZone(java.time.ZoneId.systemDefault()) }
                ?: remoteRow?.optNullableString("startAt")?.let { runCatching { Instant.parse(it).atZone(ZoneId.systemDefault()) }.getOrNull() }
            val title = meeting?.title?.ifBlank { null }
                ?: remoteRow?.optString("title")?.ifBlank { null }
                ?: "Reunión"
            val project = (if (isAccountMeeting) null else runCatching { cal.personalTranscriptions.selectedProject(id)?.name }.getOrNull())
                ?: AccountProject.read(remoteRow?.optJSONObject("project"))?.name
                ?: meeting?.projectName
            val participants = extractStringList(remoteRow, "participants")
                .ifEmpty { extractStringList(remoteRow, "attendees") }
            val summary = remoteRecording?.optNullableString("summary")
                ?: remoteRow?.optNullableString("summary")
            val actionItems = extractStringList(remoteRecording, "actionItems")
                .ifEmpty { extractStringList(remoteRow, "actionItems") }
            val durationMinutes = meeting?.durationMs?.takeIf { it > 0 }?.let { it / 60_000 }
                ?: remoteRow?.let { row ->
                    val s = runCatching { Instant.parse(row.getString("startAt")) }.getOrNull()
                    val e = runCatching { Instant.parse(row.getString("endAt")) }.getOrNull()
                    if (s != null && e != null) java.time.Duration.between(s, e).toMinutes().takeIf { it > 0 } else null
                }
            SharedTranscript(
                markdown = TranscriptMarkdown.document(
                    title = title,
                    startAt = start,
                    durationMinutes = durationMinutes,
                    project = project,
                    participants = participants,
                    notes = combinedNotes,
                    summary = summary,
                    actionItems = actionItems,
                    body = text),
                fileName = TranscriptMarkdown.fileName(title, start),
                subject = TranscriptMarkdown.subject(title))
        }) { shared -> if (sessions.current() == cal.session) use(shared) }
    }

    private fun updatePersonalTranscription(choice: TranscriptionChoice, provider: String?, locale: Locale? = null) {
        background({
            val cal = choice.calendar
            check(sessions.current() == cal.session) { "La cuenta cambió. Vuelve a elegir el destino." }
            check(provider == null || provider in cal.features().transcriptionProviders(false)) { "Esta opción ya no está disponible para la cuenta." }
            val recording = choice.recording
            if (recording == null) {
                cal.personalTranscriptions.setDefault(provider, locale)
                if (provider == null) "Transcripción automática desactivada. Los envíos ya autorizados siguen su curso."
                else "Transcripción automática activada para las próximas grabaciones de esta cuenta."
            } else {
                val latest = meetings.find(recording.id) ?: error("La grabación ya no está disponible.")
                check(meetings.completedAudio(recording.id) != null) { "No hay un archivo de audio completo en este teléfono." }
                val selected = requireNotNull(provider)
                // The on-device option got here only through a dialog promising the audio stays on this phone.
                val queued = cal.enqueuePersonalRecording(latest, selected, locale = locale ?: cal.personalTranscriptions.recognitionLocale(),
                    onDeviceOnly = selected == ON_DEVICE_TRANSCRIPTION)
                if (selected == ON_DEVICE_TRANSCRIPTION) check(queued || cal.phoneTranscripts.state(latest.id) != null) {
                    "No se pudo añadir esta grabación a la cuenta actual. Vuelve a abrirla."
                }
                AccountSyncJob.kick(this)
                if (provider == ON_DEVICE_TRANSCRIPTION) "Transcripción en cola en este teléfono. El texto aparecerá en Transcripciones de mi cuenta."
                else "Grabación en cola. Puedes consultar la transcripción en el calendario de tu cuenta."
            }
        }) { note -> message(note); publish(true) }
    }

    /** Runs on [io]. The one calendar every record-screen choice is written to. */
    private fun recordingCalendar(): AccountCalendar {
        val session = sessions.current() ?: error("Inicia sesión en tu cuenta de Imba Context.")
        return AccountCalendar(this, session)
    }

    /** An id only counts when it is one of this account's own live projects; a stale chip is refused, not guessed. */
    private fun resolveAccountProject(cal: AccountCalendar, id: String): AccountProject? =
        if (id.isEmpty()) null
        else cal.assignableProjects().firstOrNull { it.id.toString() == id } ?: error("El proyecto cambió. Elige de nuevo.")

    private fun assignRecordingProject(cal: AccountCalendar, recordingId: String, project: AccountProject?) {
        check(meetings.find(recordingId)?.trashedAtMs == null) { "La grabación ya no está disponible." }
        cal.personalTranscriptions.selectProject(recordingId, project)
        cal.notePhoneCaptureEdit(recordingId)
    }

    /** The name an unnamed capture carries: the hour it was taken, which is what the owner looks for later. */
    private fun defaultRecordingTitle() = "Grabación " + time(System.currentTimeMillis())

    private fun quickRecord(title: String, accountProject: String, label: String) {
        if (preview || !foreground) return
        if (creatingRecordingDraft || pendingStartId != null) { showError(BUSY); publish(true); return }
        creatingRecordingDraft = true
        val name = title.ifBlank { defaultRecordingTitle() }
        background({
            if (meetings.activeRecording() != null || SharedSessionClient.recordingPreparationActive()) null
            else meetings.createDraft(name, projectName = label.takeIf(String::isNotEmpty),
                scheduledStartAtMs = System.currentTimeMillis(), adHoc = true).also { draft ->
                // The account project is the owner's choice from the record screen; a failure here must not
                // stop the microphone, so it is reported by the screen's own project row, not by refusing.
                runCatching {
                    val cal = recordingCalendar()
                    assignRecordingProject(cal, draft.id, resolveAccountProject(cal, accountProject))
                }
            }
        }, onError = { creatingRecordingDraft = false }) { draft ->
            creatingRecordingDraft = false
            if (draft == null) { showError(BUSY); publish(true) } else requestCapture(draft.id)
        }
    }

    /**
     * One tap on the recording card. A transcript the account already holds opens as text; anything earlier
     * says where it is and offers what can be done with it.
     */
    private fun openPhoneTranscript(id: String) {
        if (preview) { choosePersonalTranscription(id); return }
        val session = sessions.current() ?: return
        val stamp = sessions.activeStamp() ?: return
        background({
            val cal = AccountCalendar(this, session)
            val isAccountMeeting = id.startsWith(ACCOUNT_MEETING_PREFIX)
            val phonePhase = if (isAccountMeeting) null else cal.phoneTranscripts.state(id)?.optString("phase")
            val meetingId = resolveTranscriptMeetingId(id)
            val cloudRecordingId = cal.cached()
                .firstOrNull { !it.optBoolean("deleted") && it.optString("id") == meetingId }
                ?.optJSONArray("recordings")?.objects()
                ?.firstOrNull { inlineTranscript(it) != null || hasRemoteTranscript(it) }
                ?.optString("id")?.takeIf(String::isNotBlank)
            when {
                phonePhase == "synced" -> meetingId to PhoneTranscriptQueue.importID(id)
                cloudRecordingId != null -> meetingId to cloudRecordingId
                else -> null
            }
        }) { target ->
            if (sessions.current() != session || launchStamp != stamp || !foreground) return@background
            if (target == null) { choosePersonalTranscription(id); return@background }
            startActivity(Intent(this, AccountCalendarActivity::class.java)
                .putExtra(AccountCalendarActivity.EXTRA_TRANSCRIPTS, true)
                .putExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE, session.scope)
                .putExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP, stamp)
                .putExtra(AccountCalendarActivity.EXTRA_ACCOUNT_MEETING_ID, target.first)
                .putExtra(AccountCalendarActivity.EXTRA_TRANSCRIPT_RECORDING, target.second))
        }
    }

    private fun recordMeeting(id: String) {
        if (preview || !foreground) return
        if (creatingRecordingDraft || pendingStartId != null) { showError(BUSY); publish(true); return }
        val event = if (id.startsWith("calendar:")) calendarEvents.find { "calendar:" + it.occurrenceId == id }
            ?: error("Actualiza el calendario y vuelve a intentarlo.") else null
        creatingRecordingDraft = true
        background({
            if (meetings.activeRecording() != null || SharedSessionClient.recordingPreparationActive()) return@background null
            if (event != null) meetings.createDraft(event.title, store.projectFor(event.eventKey), event.occurrenceId, event.beginMillis, event.endMillis).id
            else {
                val m = meetings.find(id) ?: error("La reunión ya no está disponible.")
                check(m.trashedAtMs == null) { "La reunión está en la papelera." }
                check(m.status == MobileMeetingStatus.DRAFT) { "Esta reunión ya tiene una grabación." }
                id
            }
        }, onError = { creatingRecordingDraft = false }) { draftId ->
            creatingRecordingDraft = false
            if (draftId == null) { showError(BUSY); publish(true) } else requestCapture(draftId)
        }
    }

    /** One request asks for the microphone and, once, notifications; recording starts whatever the notification answer. */
    private fun requestCapture(id: String) {
        if (preview || !foreground) return
        pendingStartId = id; pendingStartAt = SystemClock.elapsedRealtime(); serviceRequested = false
        val request = prepareRecordingPermissions()
        if (request.permissions.isNotEmpty()) {
            micAskedBefore = request.microphoneAskedBefore
            requestPermissions(request.permissions, MIC_PERMISSION)
        } else {
            startCapture(id)
            // Bluetooth was refused earlier and is not asked again: say which microphone records.
            if (bluetoothMicrophoneUnavailable()) message(BLUETOOTH_DENIED_COPY_ES)
        }
        publish(true)
    }

    /** Paired phones claim the workspace's exclusive recording lease first, as the native home screen did. */
    private fun startCapture(id: String) {
        if (preview || !foreground || serviceRequested || leaseAcquiring) return
        val client = SharedSessionClient(this)
        leaseAcquiring = true
        background({
            // Bind the decision at capture time. A later sign-in or default change cannot opt in older audio.
            val owner = login.state().identity ?: error("Inicia sesión en Imba Context antes de grabar.")
            check(meetings.personalOwnerScope == owner.scope) { "La cuenta cambió. Vuelve a abrir la grabación." }
            val approval = run {
                val cal = AccountCalendar(this, owner)
                val features = cal.features()
                // New service contracts require an explicit processor choice before cloud use.
                cal.personalTranscriptions.adoptAutomaticDefault(
                    audioStorage = features.audioStorage,
                    requireProviderChoice = features.recordingProviders != null,
                    transcriptArchive = features.transcriptArchive,
                    usedPhone = meetings.recordedBefore(except = id),
                )?.id
            }
            meetings.bindPersonalTranscription(id, approval)
            // Staging never reaches the production pairing coordinator.
            if (BuildConfig.STAGING || !client.paired()) return@background null
            check(SharedSessionClient.beginRecordingPreparation()) { "Ya se está preparando una grabación compartida en este teléfono." }
            runCatching {
                val meeting = meetings.find(id) ?: error("La reunión ya no está disponible.")
                val sessionId = meeting.sharedSessionId ?: meeting.id
                if (client.state().sessions.none { it.id == sessionId }) client.createSession(meeting)
                client.claimRecordingLease(sessionId)
            }.getOrElse { SharedSessionClient.finishRecordingPreparation(); throw it }
        }, onError = {
            leaseAcquiring = false
            if (pendingStartId == id) { pendingStartId = null; publish(true) }
        }) { lease ->
            leaseAcquiring = false
            if (lease != null) { preparationHeld = true; heldLease = lease }
            if (!foreground || pendingStartId != id) {
                releaseStartup(cancelled = true)
                if (lease != null) showError("La grabación no comenzó porque Imba Context dejó de estar en primer plano.")
                return@background
            }
            startService(id, lease)
        }
    }

    private fun startService(id: String, lease: SharedRecordingLease?) {
        serviceRequested = true; pendingStartAt = SystemClock.elapsedRealtime()
        val deadline = lease?.let { LeaseDeadline(it.localDeadlineElapsedMs) }
        background({ MeetingRecordingService.start(this, id, deadline?.let { guard -> { guard.isValid() } }, lease) }) { started ->
            if (!started) {
                // The service never took the lease, so it is finalized here.
                serviceRequested = false
                releaseStartup(cancelled = true)
                pendingStartId = null
                showError("No se pudo iniciar el micrófono. La reunión está guardada.")
                publish(true)
            }
        }
    }

    /** Ends lease preparation; a lease that never reached a running recorder is finalized as interrupted. */
    private fun releaseStartup(cancelled: Boolean) {
        val lease = heldLease
        if (preparationHeld) SharedSessionClient.finishRecordingPreparation()
        preparationHeld = false; heldLease = null
        if (cancelled && lease != null) {
            if (serviceRequested) lease.cancellationRequested.set(true)
            else io.execute { runCatching { SharedSessionClient(this).finalizeSegmentAndRelease(lease, "interrupted") } }
        }
    }

    private fun checkStartup(id: String, status: MobileMeetingStatus?) {
        if (pendingStartId != id || leaseAcquiring) return
        if (status == MobileMeetingStatus.RECORDING || status == MobileMeetingStatus.PAUSED) {
            pendingStartId = null; serviceRequested = false; releaseStartup(cancelled = false)
            return
        }
        if (!serviceRequested) return
        if (status == MobileMeetingStatus.FAILED || status == MobileMeetingStatus.INTERRUPTED ||
            SystemClock.elapsedRealtime() - pendingStartAt > STARTUP_TIMEOUT_MS) {
            releaseStartup(cancelled = true)
            MeetingRecordingService.requestStop(this, id, "startup-timeout")
            pendingStartId = null; serviceRequested = false
            showError("Android no confirmó el inicio del micrófono. La captura se detuvo de forma segura.")
        }
    }

    private fun microphoneGranted() = checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    private val accountSyncPoll = object : Runnable {
        override fun run() {
            if (!foreground || preview) return
            val generation = pollGeneration
            io.execute {
                val session = sessions.current()
                val fast = session != null && runCatching {
                    AccountCalendar(this@MainActivity, session).hasPendingCloudTranscription()
                }.getOrDefault(false)
                runOnUiThread {
                    if (generation != pollGeneration || !foreground || isFinishing) return@runOnUiThread
                    if (session != null) cloudAgenda.pullAccountNow()
                    handler.postDelayed(this, if (fast) ACCOUNT_SYNC_FAST_MS else ACCOUNT_SYNC_IDLE_MS)
                }
            }
        }
    }

    private val poll = object : Runnable {
        override fun run() {
            if (!foreground) return
            val generation = pollGeneration
            val pending = pendingStartId
            io.execute {
                val active = runCatching { meetings.activeRecording() }.getOrNull()
                val pendingStatus = pending?.let { runCatching { meetings.find(it)?.status }.getOrNull() }
                runOnUiThread {
                    if (generation != pollGeneration || !foreground || isFinishing) return@runOnUiThread
                    activeStatus = active?.status
                    pending?.let { checkStartup(it, pendingStatus) }
                    if (active?.status == MobileMeetingStatus.RECORDING) maybeRequestNotifications()
                    publish()
                    handler.postDelayed(this, if (active != null || pendingStartId != null) 250 else 1500)
                }
            }
        }
    }

    // --- Library ---------------------------------------------------------------------------------------------

    private class DeleteCandidate(val meeting: MobileMeeting, val actions: List<PhoneRecordingAction>)

    private fun deleteCandidate(id: String): DeleteCandidate {
        val meeting = meetings.find(id) ?: error("La reunión ya no está disponible.")
        return DeleteCandidate(meeting, actionsFor(meeting))
    }

    /** Permanent delete from this phone, under [PhoneRecordingPolicy]: never while recording, drafts included. */
    private fun deleteMeeting(id: String, confirmed: Boolean = true) {
        if (id == pendingStartId) { showError("Espera a que comience la grabación y luego detenla antes de eliminarla."); return }
        background({ deleteCandidate(id) }) { candidate ->
            check(PhoneRecordingAction.DELETE in candidate.actions) { "Detén la grabación antes de eliminarla." }
            if (!confirmed) { confirmDelete(candidate); return@background }
            performDelete(candidate.meeting)
        }
    }

    private fun confirmDelete(candidate: DeleteCandidate) {
        val m = candidate.meeting
        AlertDialog.Builder(this).setTitle(personalDeleteTitleEs(m.status))
            .setMessage(personalDeleteMessageEs(m.title, hasAudio(candidate.actions), sharedSession = m.sharedSessionId != null))
            .setNegativeButton("Cancelar", null)
            .setPositiveButton("Eliminar") { _, _ -> performDelete(m) }.show()
    }

    /**
     * Deleting the recording must also take the transcript text this phone keeps for it, its queue row and any
     * upload receipt; otherwise the words survive the audio.
     * TODO: a transcript already published to the account is not reached from here. It needs a queued
     * `DELETE /meetings/{meetingId}/imports/{importId}` (204, or 404 when already gone), addressed with
     * [PhoneTranscriptQueue.importID] and the job's `meeting`, read before the queue row is discarded.
     */
    private fun performDelete(m: MobileMeeting) {
        if (player != null && playingId == m.id) { player?.release(); player = null; playingId = null }
        background({
            val removed = meetings.deleteRecording(m.id)
            if (removed) recordingOwner(m)?.let { forgetPhoneRecordingState(this@MainActivity, it, m.id) }
            removed
        }) { deleted ->
            if (deleted) result(JSONObject().put("deleted", JSONObject().put("id", m.id)))
            message(personalDeletedMessageEs(m.status, deleted))
            refreshReminders(); publish(true)
        }
    }

    private fun hasAudio(actions: List<PhoneRecordingAction>) =
        PhoneRecordingAction.PLAY in actions || PhoneRecordingAction.SHARE_PARTIAL_FILE in actions

    private fun actionsFor(m: MobileMeeting): List<PhoneRecordingAction> {
        val directory = File(filesDir, MobileMeetingStore.RECORDINGS_DIRECTORY)
        val finalAudio = m.audioFileName == "${m.id}.m4a" && File(directory, "${m.id}.m4a").let { it.isFile && it.length() > 0 }
        val partialAudio = m.audioFileName == "${m.id}.m4a.partial" && File(directory, "${m.id}.m4a.partial").let { it.isFile && it.length() > 0 }
        return OrbitaBridgePolicy.recordingActions(m.status, finalAudio, partialAudio)
    }

    private var playingId: String? = null
    private fun play(id: String) {
        player?.release(); player = null; playingId = null
        background({ meetings.playbackUri(id) ?: error("El audio ya no está en este teléfono.") }) { uri ->
            player = MediaPlayer().apply {
                setDataSource(this@MainActivity, uri)
                setOnPreparedListener { if (foreground && player === it) it.start() else it.release() }
                setOnCompletionListener { it.release(); if (player === it) { player = null; playingId = null } }
                setOnErrorListener { failed, _, _ ->
                    failed.release()
                    if (player === failed) { player = null; playingId = null }
                    message("No se pudo reproducir el audio.")
                    true
                }
                prepareAsync()
            }
            playingId = id
        }
    }

    private fun setLocalTrashed(id: String, hidden: Boolean) {
        val meeting = meetings.find(id) ?: error("La reunión ya no está disponible.")
        check(if (hidden) meetings.trash(id) else meetings.restore(id)) { "No se pudo actualizar la reunión." }
        meeting.sourceEventKey?.let { key ->
            if (!store.hideOccurrence(key, hidden)) {
                if (hidden) meetings.restore(id) else meetings.trash(id)
                error("No se pudo actualizar el calendario local. Vuelve a intentarlo.")
            }
        }
    }

    private class TrashEntry(val label: String, val meeting: MobileMeeting?, val calendarId: String?, val actions: List<PhoneRecordingAction>)

    private fun showTrash() {
        val events = calendarEvents
        background({
            val all = meetings.list(includeTrashed = true)
            val linked = all.mapNotNull { it.sourceEventKey }.toSet()
            all.filter { it.trashedAtMs != null }.map { TrashEntry(it.title, it, null, actionsFor(it)) } +
                store.hiddenOccurrences().filterNot { it in linked }.map { occurrence ->
                    TrashEntry(events.find { it.occurrenceId == occurrence }?.title ?: "Evento del calendario", null, occurrence, emptyList())
                }
        }) { entries ->
            if (entries.isEmpty()) { message("La papelera está vacía."); return@background }
            AlertDialog.Builder(this).setTitle("Papelera").setItems(entries.map { it.label }.toTypedArray()) { _, index ->
                val entry = entries[index]
                val builder = AlertDialog.Builder(this).setTitle(entry.label)
                    .setMessage(if (entry.meeting != null) "Restaura la reunión o elimínala de este teléfono." else "El evento sigue en tu calendario; solo se ocultó en Imba Context.")
                    .setPositiveButton("Restaurar") { _, _ -> restoreEntry(entry) }
                    .setNegativeButton("Cerrar", null)
                if (entry.meeting != null && PhoneRecordingAction.DELETE in entry.actions)
                    builder.setNeutralButton("Eliminar…") { _, _ -> confirmDelete(DeleteCandidate(entry.meeting, entry.actions)) }
                builder.show()
            }.setNegativeButton("Cerrar", null).show()
        }
    }

    private fun restoreEntry(entry: TrashEntry) {
        background({
            entry.meeting?.let { setLocalTrashed(it.id, false) } ?: check(store.hideOccurrence(entry.calendarId!!, false))
        }) { refreshReminders(); publish(true); message("Reunión restaurada.") }
    }

    // --- Snapshot --------------------------------------------------------------------------------------------

    private fun publish(force: Boolean = false) {
        if (preview || !ready || !::web.isInitialized || isFinishing) return
        val events = deviceRows; val preparing = pendingStartId != null; val linked = paired
        io.execute {
            val body = runCatching { snapshot(events, preparing, linked, agenda) }.getOrNull() ?: return@execute
            if (!force && body == lastSnapshot) return@execute
            lastSnapshot = body
            runOnUiThread { if (ready && !isFinishing && !isDestroyed && sessions.activeStamp() == launchStamp) web.evaluateJavascript("window.hallEReceive && window.hallEReceive($body)", null) }
        }
    }

    /** Runs on [io]. */
    private fun snapshot(events: List<MeetingOccurrence>, preparing: Boolean, linked: Boolean, agenda: AgendaStatus?): String {
        val account = login.state()
        val identity = account.identity
        if (identity == null) {
            val stored = login.identity()
            val id = MeetingRecordingService.activePersonalMeetingId
            val capture = if (id != null && stored != null && meetings.personalOwnerScope == stored.scope) {
                meetings.find(id)?.takeIf { isRecordingInProgress(it.status) }?.let {
                    JSONObject().put("id", it.id).put("status", it.status.name)
                        .put("capturingScreen", MeetingRecordingService.screenRecordingMeetingId == id)
                }
            } else null
            val calendarDiscovery = calendar.discoveryStatus(store.calendarPermissionBlocked)
            val remoteProjectSync = LocalDiscoveryState.evaluateRemoteProjectSync(signedIn = false, remoteBindingsCount = 0)
            return JSONObject().put("hallEAccount", account.json())
                .put("meetings", JSONArray()).put("projects", JSONArray()).put("active", capture ?: JSONObject.NULL)
                .put("localDiscovery", localDiscoveryJson(calendarDiscovery, remoteProjectSync))
                .put("sharedProjectsServerEnabled", false)
                .put("localSharedProjectsPreview", store.localSharedProjectsPreview)
                .put("sharedProjectsEnabled", store.localSharedProjectsPreview)
                .toString()
        }
        check(identity.scope == launchOwnerScope && launchStamp == sessions.activeStamp()) { "La sesión cambió." }
        val all = meetings.list(); val active = all.firstOrNull { isRecordingInProgress(it.status) }; val array = JSONArray()
        // A capture in progress was made here, so it says nothing about whether this phone ran an older build.
        val usedPhone = meetings.recordedBefore(except = active?.id)
        val cal = AccountCalendar(this, identity)
        val features = cal.features()
        val sessionStore = LocalStore(this, identity.scope)
        val localSharedPreview = sessionStore.localSharedProjectsPreview
        val sharedProjectsActive = features.isSharedProjectsActive(localSharedPreview)
        val sharedRepo = if (sharedProjectsActive) SharedProjectRepository(cal, sessionStore) else null
        val audioStates = cal.phoneAudioStates(all)
        val remoteByMeeting = cal.cached().filterNot { it.optBoolean("deleted") }.associateBy { it.optString("id") }
        all.forEach { row ->
            val localStatus = cal.phoneTranscripts.statusText(row.id)
            val assigned = runCatching { cal.personalTranscriptions.selectedProject(row.id) }.getOrNull()
            val meetingId = personalMeetingID(row.id)
            val remoteRow = remoteByMeeting[meetingId]
            val contextSegments = remoteRow?.optJSONArray("contextSegments")?.takeIf { it.length() > 0 }
                ?: cal.cachedContextSegments(meetingId)
            val hasCloudTranscript = remoteRow?.optJSONArray("recordings")?.objects()?.any {
                inlineTranscript(it) != null || hasRemoteTranscript(it)
            } == true
            val hasLocalText = cal.phoneTranscripts.hasLocalText(row.id)
            val hasTranscript = hasLocalText || hasCloudTranscript
            val stateLine = if (row.audioAutoDeletedAtMs != null && hasTranscript) AUDIO_AUTO_DELETED_COPY_ES
                else (localStatus ?: audioStates[row.id])
            val cachedVisibility = if (assigned != null && sharedRepo != null) {
                sharedRepo.cachedMeetingVisibility(assigned.id.toString(), meetingId)
            } else null
            array.put(meetingJSON(row).apply {
                stateLine?.let { put("accountAudioState", it) }
                put("hasPhoneTranscriptJob", localStatus != null)
                put("hasPhoneTranscriptText", hasLocalText)
                put("hasAccountTranscript", hasCloudTranscript)
                put("hasTranscript", hasTranscript)
                // The account project the capture carries, so the record screen can show it as chosen.
                put("accountProject", assigned?.id?.toString() ?: "")
                assigned?.let { put("accountProjectName", it.name) }
                contextSegments?.takeIf { it.length() > 0 }?.let { put("contextSegments", it) }
                cachedVisibility?.let { vis ->
                    put("visibilityMode", vis.visibilityMode.wire)
                    put("audienceNature", vis.audienceNature.wire)
                    put("audienceNatureLabel", vis.audienceNature.labelEs)
                }
            })
        }
        val localOccurrences = all.mapNotNull { it.sourceEventKey }.toSet()
        val owner = rowsFor(identity).read()
        val capturesOnPhone = all.asSequence()
            .filter { UnclaimedCapturePolicy.ownershipState(it, identity.scope) == CaptureOwnershipState.OWNED_BY_ACTIVE_ACCOUNT }
            .map { personalMeetingID(it.id) }.toSet()
        val direct = cloudAgenda.shown(identity)
        val googleLinks = direct?.events.orEmpty().filter { it.url != null }.associate { it.key to it.booking }
        owner.filterNot { it.capture && it.id in capturesOnPhone }.forEach {
            val segments = cal.cachedContextSegments(it.id)
            val row = if (it.googleKey == null && segments == null) it.row else JSONObject(it.row.toString()).apply {
                if (it.googleKey != null) put("hasMeetingUrl", it.marker != null && googleLinks[it.googleKey] == it.marker)
                if (segments != null && segments.length() > 0) put("contextSegments", segments)
            }
            array.put(row)
        }
        val combined = combineAgenda(owner, direct?.events.orEmpty(), calendar.authorizedRows(events))
        combined.google.forEach { array.put(it.row()) }
        combined.device.filterNot { store.occurrenceHidden(it.occurrenceId) || it.occurrenceId in localOccurrences }.forEach { e ->
            val days = occurrenceDays(e)
            array.put(JSONObject().put("id", "calendar:" + e.occurrenceId).put("calendar", true).put("title", e.title).put("project", store.projectFor(e.eventKey) ?: "")
                .put("date", days.start.toString()).put("endDate", days.endInclusive.toString()).put("allDay", e.allDay)
                .put("time", if (e.allDay) "Todo el día" else time(e.beginMillis)).put("startAtMs", e.beginMillis).put("status", "DRAFT")
                .put("hasMeetingUrl", e.meetingUrl != null).put("actions", JSONArray()))
        }
        val projectsSnapshot = recordProjects(cal, features)
        val remoteBindingsCount = projectsSnapshot.optJSONArray("rows")?.length() ?: 0
        val calendarDiscovery = calendar.discoveryStatus(
            permissionBlocked = store.calendarPermissionBlocked,
            exposedCalendarsCount = agenda?.calendarCount ?: 0,
        )
        val remoteProjectSync = LocalDiscoveryState.evaluateRemoteProjectSync(
            signedIn = account.signedIn,
            remoteBindingsCount = remoteBindingsCount,
            offline = !isOnline(),
        )
        return JSONObject().put("phoneTranscriptArchive", features.transcriptArchive).put("accountAudioStorage", features.audioStorage)
            .put("cloudAutoTranscription", transcribesInCloud(cal, features))
            .put("speechLanguage", cal.personalTranscriptions.recognitionLocale().language)
            .put("phoneTranscription", transcribesOnThisPhone(cal, features, usedPhone))
            .put("transcriptionUnknown", transcriptionUnknown(cal, features, usedPhone))
            .put("recordProjects", projectsSnapshot)
            .put("hallEAccount", account.json().put("shareLinks", features.shareLinks)).put("meetings", array).put("projects", JSONArray((store.projects() + all.mapNotNull { it.projectName }).distinct().sorted()))
            .put("active", active?.let(::meetingJSON) ?: JSONObject.NULL).put("preparing", preparing).put("paired", linked)
            .put("remoteAgendaState", direct?.state ?: "loading").put("accountAgendaState", cloudAgenda.accountStatus)
            .put("staging", BuildConfig.STAGING)
            .put("notificationsAllowed", NotificationManagerCompat.from(this).areNotificationsEnabled()).put("calendarPermission", calendar.hasPermission())
            .put("agenda", agenda?.let { JSONObject().put("state", it.state.wire).put("calendarCount", it.calendarCount).put("selectedCount", it.selectedCount) } ?: JSONObject.NULL)
            .put("localDiscovery", localDiscoveryJson(calendarDiscovery, remoteProjectSync))
            .put("today", LocalDate.now().toString()).put("preview", preview).put("error", meetings.loadError ?: JSONObject.NULL)
            .put("sharedProjectsServerEnabled", features.sharedProjects)
            .put("localSharedProjectsPreview", localSharedPreview)
            .put("sharedProjectsEnabled", sharedProjectsActive)
            .put("reminderMinutes", store.alertMinutes).toString()
    }

    private fun isOnline(): Boolean {
        val manager = getSystemService(ConnectivityManager::class.java) ?: return false
        return manager.getNetworkCapabilities(manager.activeNetwork)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED) == true
    }

    private fun localDiscoveryJson(calendarDiscovery: CalendarDiscoveryStatus, remoteProjectSync: LocalSourceState): JSONObject =
        JSONObject().put("calendar", JSONObject()
            .put("state", calendarDiscovery.state.wireName)
            .put("exposedCalendarsCount", calendarDiscovery.exposedCalendarsCount)
            .put("canStillRecordLocally", calendarDiscovery.canStillRecordLocally)
            .put("importsMacTokens", calendarDiscovery.importsMacTokens)
            .put("supportsDesktopCliDiscovery", calendarDiscovery.supportsDesktopCliDiscovery)
            .apply { calendarDiscovery.recoveryAction?.let { put("recoveryAction", it) } })
            .put("remoteProjectSync", remoteProjectSync.wireName)

    /** Whether the next capture will automatically upload & transcribe in the cloud via the Coordinator. */
    private fun transcribesInCloud(cal: AccountCalendar, features: AccountFeatures): Boolean {
        if (!features.audioStorage) return false
        val consent = cal.personalTranscriptions.consent()
        val chosen = cal.personalTranscriptions.defaultChosen()
        return (consent != null && consent.provider != ON_DEVICE_TRANSCRIPTION) || !chosen
    }

    /**
     * Whether the next capture will be transcribed on this phone. Used when the account has transcript archiving
     * without cloud audio storage, or when the owner explicitly picked on-device transcription in Ajustes.
     */
    private fun transcribesOnThisPhone(cal: AccountCalendar, features: AccountFeatures, used: Boolean): Boolean {
        if (!features.transcriptArchive || transcribesInCloud(cal, features)) return false
        val consent = cal.personalTranscriptions.consent()
        return consent?.provider == ON_DEVICE_TRANSCRIPTION ||
            (consent == null && !cal.personalTranscriptions.defaultChosen() &&
                !cal.personalTranscriptions.defaultUnknown(used))
    }

    /** Whether the record screen offers to turn transcription on (only relevant when cloud auto-transcription is absent). */
    private fun transcriptionUnknown(cal: AccountCalendar, features: AccountFeatures, used: Boolean): Boolean =
        !features.audioStorage && features.transcriptArchive && cal.personalTranscriptions.defaultUnknown(used)

    /** Runs on [io]. Account projects replace the phone-only labels where this service keeps a project registry. */
    private fun recordProjects(cal: AccountCalendar, features: AccountFeatures): JSONObject {
        if (!features.projectSync) {
            return JSONObject().put("signedIn", false).put("rows", JSONArray()).put("selected", "")
        }
        val recent = cal.personalTranscriptions.recentProjects()
        val rows = cal.assignableProjects().sortedBy { project ->
            recent.indexOf(project.id.toString()).takeIf { it >= 0 } ?: Int.MAX_VALUE
        }
        return JSONObject().put("signedIn", true)
            .put("rows", JSONArray(rows.map { JSONObject().put("id", it.id.toString()).put("name", it.name) }))
            // What a new recording starts with: the project this account used last, if it still exists.
            .put("selected", rows.firstOrNull { it.id.toString() == recent.firstOrNull() }?.id?.toString() ?: "")
    }

    private fun meetingJSON(m: MobileMeeting): JSONObject {
        val actions = actionsFor(m)
        return JSONObject().put("id", m.id).put("title", m.title).put("project", m.projectName ?: "")
            .put("date", Instant.ofEpochMilli(m.scheduledStartAtMs ?: m.createdAtMs).atZone(ZoneId.systemDefault()).toLocalDate().toString())
            .put("time", time(m.scheduledStartAtMs ?: m.createdAtMs)).put("startAtMs", m.scheduledStartAtMs ?: m.createdAtMs)
            .put("status", m.status.name)
            .put("pausedByMicConflict", m.status == MobileMeetingStatus.PAUSED)
            .put("elapsedMs", when {
                m.status == MobileMeetingStatus.PAUSED -> m.durationMs.coerceAtLeast(0)
                m.status == MobileMeetingStatus.RECORDING && m.recordingStartedElapsedMs != null ->
                    (SystemClock.elapsedRealtime() - m.recordingStartedElapsedMs - m.pausedDurationMs).coerceAtLeast(0)
                else -> m.durationMs
            })
            .put("canCaptureScreen", MeetingRecordingService.activePersonalMeetingId == m.id)
            .put("capturingScreen", MeetingRecordingService.screenRecordingMeetingId == m.id)
            .put("adHoc", m.adHoc).put("shortDecisionPending", m.shortDecisionPending)
            .put("hasAudio", PhoneRecordingAction.PLAY in actions)
            .put("audioAutoDeleted", m.audioAutoDeletedAtMs != null)
            .put("actions", JSONArray(actions.map { it.name }))
            .put("shared", m.sharedSessionId != null)
            .put("trashedAtMs", m.trashedAtMs ?: JSONObject.NULL).put("error", m.error ?: JSONObject.NULL)
            .apply {
                if (PhoneRecordingAction.DELETE in actions) {
                    put("deleteTitle", personalDeleteTitleEs(m.status))
                    put("deleteMessage", personalDeleteMessageEs(m.title, hasAudio(actions), sharedSession = m.sharedSessionId != null))
                }
            }
    }

    private fun time(ms: Long) = DateTimeFormatter.ofPattern("HH:mm").withZone(ZoneId.systemDefault()).format(Instant.ofEpochMilli(ms))
    private fun result(value: JSONObject) {
        if (ready && launchStamp == sessions.activeStamp()) web.evaluateJavascript("window.hallEResult && window.hallEResult($value)", null)
    }
    private fun showError(value: String) = result(JSONObject().put("error", value))
    /** The WebView shows its own toast; a native Toast is only the fallback while the page cannot show it. */
    private fun message(value: String) {
        if (ready && launchStamp == sessions.activeStamp()) result(JSONObject().put("message", value))
        else Toast.makeText(this, value, Toast.LENGTH_SHORT).show()
    }

    // --- Calendar, notes, reminders ----------------------------------------------------------------------------

    /** Runs on [io]: reads the agenda for the shown month, and why it looks that way, so no failure reads as a free day. */
    private fun refreshCalendar(pullAccount: Boolean = false, providers: Boolean = true) {
        if (preview) return
        val date = rangeDate
        if (providers) cloudAgenda.refresh(date, pullAccount)
        io.execute {
            refreshLocalCalendarProtection()
            val linked = runCatching { SharedSessionClient(this).paired() }.getOrDefault(false)
            // Returning from Android's settings page grants the permission without another request.
            if (calendar.hasPermission() && store.calendarPermissionBlocked) store.calendarPermissionBlocked = false
            val zone = ZoneId.systemDefault()
            val ranges = agendaRanges(date, LocalDate.now(zone), zone).map { it.start.toEpochMilli() to it.end.toEpochMilli() }
            val result = runCatching { calendar.agenda(store.calendarPermissionBlocked, ranges) }
                .getOrElse { AgendaResult(AgendaStatus(AgendaState.QUERY_FAILED), null) }
            runOnUiThread {
                if (date == rangeDate && !isFinishing) {
                    paired = linked; agenda = result.status
                    // A failed read keeps the agenda already on screen; every other state really is what it says.
                    result.events?.let { deviceRows = it }
                    publish(true)
                }
            }
        }
    }

    /** Keep the Android-only fallback subordinate to server protection, then reconcile on every
     *  foreground agenda refresh and CalendarContract change notification. */
    private fun refreshLocalCalendarProtection() {
        val session = sessions.current() ?: return
        val bridge = LocalCalendarProtection(applicationContext, session.scope)
        if (!bridge.enabled) return
        try {
            val state = AccountTransport.request(session.origin, "/calendar-sync", "GET", session.token)
            val mode = state.optString("mode", "")
            if (mode !in setOf("off", "notify", "decline", "remove")) return
            bridge.cloudActive = mode != "off"
            if (bridge.cloudActive) bridge.disableAndRemoveOwned() else bridge.synchronize()
        } catch (error: AccountHttpError) {
            if (error.status == 404) {
                bridge.cloudActive = false
                bridge.synchronize()
            }
            // Other server errors fail closed: leave existing blocks intact and retry on next refresh.
        } catch (_: Exception) {
            // Offline: don't make local changes based on a possibly stale cloud-protection setting.
        }
    }

    private fun rowsFor(identity: AccountSession): OrbitaAccountRows {
        ownerRows?.let { if (it.scope == identity.scope) return it else it.close() }
        return OrbitaAccountRows(applicationContext, identity) {
            runOnUiThread { if (!isDestroyed && !isFinishing && ready) publish(true) }
        }.also { ownerRows = it }
    }

    private fun accountMeeting(id: String, join: Boolean) {
        val identity = login.state().identity ?: return
        val stamp = sessions.activeStamp() ?: return
        val prefix = "account-meeting:"
        require(id.startsWith(prefix))
        val rawId = id.removePrefix(prefix)
        background({
            rowsFor(identity).read().firstOrNull { it.id == rawId } ?: error("Esta reunión ya no está en tu agenda.")
        }) { row ->
            if (!foreground || sessions.activeStamp() != stamp || login.state().identity?.scope != identity.scope) return@background
            if (join) {
                if (row.googleKey == null) openMeetingLink(row.link)
                else cloudAgenda.joinGoogle(row.googleKey, identity) { link -> if (foreground) openMeetingLink(link) }
            } else startActivity(Intent(this, AccountCalendarActivity::class.java)
                .putExtra(AccountCalendarActivity.EXTRA_ACCOUNT_MEETING_ID, row.id)
                .putExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE, identity.scope)
                .putExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP, stamp))
        }
    }

    private fun launchMeetingLink(link: String) {
        runCatching { startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(link))) }
            .onFailure { showError("No hay una aplicación para abrir este enlace.") }
    }

    /**
     * "Abrir llamada" (and a reminder's "Unirse") only opens the meeting link. It never creates a draft, asks for
     * the microphone or starts capture: recording stays the explicit "Grabar" / "Grabar esta reunión" action.
     */
    private fun openMeetingLink(candidate: String?) {
        val link = safeMeetingUrl(candidate)
        if (link == null) { showError("No hay un enlace disponible. Actualiza la agenda y vuelve a intentarlo."); return }
        if (preview || !foreground) return
        launchMeetingLink(link)
    }

    private fun joinMeeting(id: String) {
        when {
            id.startsWith("account-meeting:") -> accountMeeting(id, join = true)
            id.startsWith("linked-google:") -> login.state().identity?.let { identity ->
                cloudAgenda.joinGoogle(id, identity) { link -> if (foreground) openMeetingLink(link) }
            }
            else -> {
                val event = eventFor(id) ?: error("Actualiza el calendario y vuelve a intentarlo.")
                val link = event.meetingUrl ?: error("Esta reunión no tiene enlace.")
                openMeetingLink(link)
            }
        }
    }

    private fun eventFor(id: String): MeetingOccurrence? {
        val events = calendarEvents
        val source = if (id.startsWith("calendar:")) id.removePrefix("calendar:") else return null
        return events.firstOrNull { it.occurrenceId == source || it.eventKey == source }
    }

    private fun editNote(id: String) {
        val events = calendarEvents
        background({
            val source = if (id.startsWith("calendar:")) id.removePrefix("calendar:") else meetings.find(id)?.sourceEventKey
            val key = events.firstOrNull { it.occurrenceId == source || it.eventKey == source }?.eventKey ?: "mobile:$id"
            key to store.noteFor(key)
        }) { (key, note) ->
            val input = EditText(this).apply { setText(note); minLines = 5; textSize = 16f; setPadding(24, 16, 24, 16); gravity = android.view.Gravity.TOP }
            AlertDialog.Builder(this).setTitle("Nota local").setView(input)
                .setPositiveButton("Guardar") { _, _ -> val text = input.text.toString(); background({ store.saveNote(key, text) }) { message("Nota guardada en este teléfono.") } }
                .setNeutralButton("Compartir") { _, _ -> startActivity(Intent.createChooser(Intent(Intent.ACTION_SEND).apply { type = "text/markdown"; putExtra(Intent.EXTRA_TEXT, input.text.toString()) }, "Compartir nota")) }
                .setNegativeButton("Cancelar", null).show()
        }
    }

    private fun refreshReminders() { if (!preview) io.execute { runCatching { ReminderScheduler.refresh(this) } } }

    /**
     * Shown once per morning (04:00–12:00) on opening, when the overview is on and the agenda could actually be read.
     * A schedule Imba-Context cannot read is never announced as a clear morning: the agenda card says what is wrong instead,
     * and the day is not marked as summarised, so a real overview can still arrive later.
     */
    private fun maybeShowMorningSummary() {
        if (preview || LocalTime.now().hour !in 4 until 12) return
        background({
            // The cheap one-shot check comes before any provider read; the day is only claimed below, once readable.
            if (!store.morningSummaryEnabled || !calendar.hasPermission() || !store.morningSummaryPending(LocalDate.now()))
                return@background null
            val zone = ZoneId.systemDefault()
            val start = LocalDate.now().atStartOfDay(zone).toInstant().toEpochMilli()
            val end = LocalDate.now().plusDays(1).atStartOfDay(zone).toInstant().toEpochMilli()
            val result = calendar.agenda(store.calendarPermissionBlocked, listOf(start to end))
            val events = result.events?.takeIf { result.status.state == AgendaState.OK } ?: return@background null
            if (!store.morningSummaryFor(LocalDate.now())) return@background null
            ReminderPlanner.summaryEs(ReminderPlanner.forLocalDate(events, LocalDate.now()), System.currentTimeMillis())
        }) { summary -> summary?.let { message("Calendarios de Android. $it") } }
    }

    /** Asks for READ_CALENDAR, remembering the request so a later denial can be read as "Android will not ask again". */
    private fun requestCalendarPermission() {
        if (!foreground) return
        val prompts = PermissionPrompts(this)
        background({
            val asked = prompts.asked(Manifest.permission.READ_CALENDAR)
            prompts.markAsked(Manifest.permission.READ_CALENDAR)
            // Earlier builds requested the calendar without recording it; an updated install may have asked already.
            val install = runCatching {
                if (Build.VERSION.SDK_INT >= 33) packageManager.getPackageInfo(packageName, PackageManager.PackageInfoFlags.of(0))
                else @Suppress("DEPRECATION") packageManager.getPackageInfo(packageName, 0)
            }.getOrNull()
            Triple(asked, install?.firstInstallTime ?: 0L, install?.lastUpdateTime ?: 0L)
        }) { (asked, installed, updated) ->
            // The rationale flag must be read before the request; afterwards it means something else.
            calendarAskedBefore = permissionMayHaveBeenAsked(asked,
                shouldShowRequestPermissionRationale(Manifest.permission.READ_CALENDAR), installed, updated)
            requestPermissions(arrayOf(Manifest.permission.READ_CALENDAR), CALENDAR_PERMISSION)
        }
    }

    /** Android's accounts and sync screen: where a Google or Outlook account starts syncing into the phone's calendar. */
    private fun openAccountSyncSettings() {
        for (intent in listOf(Intent(Settings.ACTION_SYNC_SETTINGS), Intent(Settings.ACTION_ADD_ACCOUNT), Intent(Settings.ACTION_SETTINGS)))
            if (runCatching { startActivity(intent) }.isSuccess) return
        showError(ACCOUNTS_FALLBACK)
    }

    private fun chooseCalendars() {
        background({ calendar.chooserCalendars() }) { loaded ->
            when (calendarChooserView(loaded)) {
                CalendarChooserView.READ_FAILED -> {
                    AlertDialog.Builder(this).setTitle(CALENDARS_READ_FAILED)
                        .setMessage("Android no entregó tu lista de calendarios. Vuelve a intentarlo en un momento.")
                        .setPositiveButton("Reintentar") { _, _ -> chooseCalendars() }
                        .setNegativeButton("Cerrar", null).show()
                    return@background
                }
                CalendarChooserView.NO_CALENDARS -> {
                    AlertDialog.Builder(this).setTitle("Este teléfono aún no tiene calendarios")
                        .setMessage("Agrega tu cuenta en los ajustes del teléfono. $CALENDAR_SYNC_NOTE")
                        .setPositiveButton("Cuentas del teléfono") { _, _ -> openAccountSyncSettings() }
                        .setNegativeButton("Cerrar", null).show()
                    return@background
                }
                CalendarChooserView.CHOOSE -> Unit
            }
            val listed = loaded ?: return@background
            val values = listed.choices
            val shown = values.map { it.id }.toSet()
            val selected = listed.selected.intersect(shown).toMutableSet()
            AlertDialog.Builder(this).setTitle("Calendarios").setMultiChoiceItems(values.map(::calendarChoiceLabel).toTypedArray(), values.map { it.id in selected }.toBooleanArray()) { _, index, checked -> if (checked) selected.add(values[index].id) else selected.remove(values[index].id) }
                .setPositiveButton("Guardar") { _, _ ->
                    // Only the shown calendars are the user's decision; the repository merges it with the store as it is now.
                    val checked = selected.toSet()
                    background({ calendar.saveSelection(shown, checked) }) { refreshCalendar(); refreshReminders(); maybeRequestNotifications() }
                }
                .setNegativeButton("Cancelar", null).show()
        }
    }

    private fun maybeRequestNotifications(force: Boolean = false) {
        if (preview || !foreground) return
        val enabled = NotificationManagerCompat.from(this).areNotificationsEnabled()
        if (Build.VERSION.SDK_INT < 33 || checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) {
            if (force && !enabled) startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName))
            return
        }
        val prompts = PermissionPrompts(this)
        val asked = prompts.asked(Manifest.permission.POST_NOTIFICATIONS)
        if (!force && !shouldRequestNotificationPermission(Build.VERSION.SDK_INT, granted = false, askedBefore = asked)) return
        if (force && asked && !shouldShowRequestPermissionRationale(Manifest.permission.POST_NOTIFICATIONS)) {
            startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, packageName)); return
        }
        prompts.markAsked(Manifest.permission.POST_NOTIFICATIONS)
        requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), NOTIFICATION_PERMISSION)
    }

    private fun chooseReminders() {
        val values = intArrayOf(0, 1, 5, 10, 15, 30)
        background({ store.alertMinutes to store.morningSummaryEnabled }) { (minutes, morning) ->
            val labels = values.map { if (it == 0) "Al comenzar" else if (it == 1) "1 minuto antes" else "$it minutos antes" } + "Personalizado…"
            AlertDialog.Builder(this).setTitle("Avisar antes de la reunión").setSingleChoiceItems(labels.toTypedArray(), values.indexOf(minutes).takeIf { it >= 0 } ?: values.size) { dialog, index ->
                dialog.dismiss()
                if (index < values.size) background({ store.alertMinutes = values[index] }) { refreshReminders(); publish(true); maybeRequestNotifications() }
                else chooseCustomReminder(minutes)
            }.setNeutralButton(if (morning) "Desactivar resumen matinal" else "Activar resumen matinal") { _, _ ->
                background({ store.morningSummaryEnabled = !morning }) { refreshReminders() }
            }.setNegativeButton("Cancelar", null).show()
        }
    }

    private fun chooseCustomReminder(current: Int) {
        val input = EditText(this).apply { inputType = android.text.InputType.TYPE_CLASS_NUMBER; hint = "Minutos antes (1–1440)"; setText(current.toString()) }
        AlertDialog.Builder(this).setTitle("Aviso personalizado").setView(input)
            .setPositiveButton("Guardar") { _, _ ->
                val value = input.text.toString().toIntOrNull()
                if (value == null || value !in 1..1440) showError("Elige entre 1 y 1440 minutos.")
                else background({ store.alertMinutes = value }) { refreshReminders(); publish(true); maybeRequestNotifications() }
            }.setNegativeButton("Cancelar", null).show()
    }

    /** Confirms Android can show Imba-Context's reminders, using the same channel as real meeting reminders. */
    private fun sendTestNotification() {
        if (Build.VERSION.SDK_INT >= 33 && checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            maybeRequestNotifications(force = true); return
        }
        val managerCompat = NotificationManagerCompat.from(this)
        if (!managerCompat.areNotificationsEnabled()) { showError("Las notificaciones de Imba Context están desactivadas en Ajustes de Android."); return }
        val manager = getSystemService(NotificationManager::class.java)
        manager?.createNotificationChannel(NotificationChannel(MeetingAlertReceiver.CHANNEL_ID, "Recordatorios de reuniones", NotificationManager.IMPORTANCE_HIGH)
            .apply { description = "Avisos locales para las reuniones de tus calendarios seleccionados" })
        if (manager?.getNotificationChannel(MeetingAlertReceiver.CHANNEL_ID)?.importance == NotificationManager.IMPORTANCE_NONE) {
            showError("Los recordatorios de reuniones están desactivados en Ajustes de Android."); return
        }
        runCatching {
            managerCompat.notify(TEST_NOTIFICATION_ID, NotificationCompat.Builder(this, MeetingAlertReceiver.CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_lock_idle_alarm)
                .setContentTitle("Notificación de prueba de Imba Context")
                .setContentText("Si ves esto, Imba Context puede mostrar recordatorios.")
                .setAutoCancel(true).setPriority(NotificationCompat.PRIORITY_HIGH).build())
        }.onSuccess { message("Notificación de prueba enviada.") }
            .onFailure { showError("No se pudo enviar la notificación. Revisa los ajustes de notificaciones de Imba Context.") }
    }

    /** A meeting scheduled on a paired phone is offered to the shared workspace, as the native home screen did. */
    private fun shareDraftIfPaired(meeting: MobileMeeting) {
        if (BuildConfig.STAGING) return
        val client = SharedSessionClient(this)
        background({
            if (!client.paired()) null
            else runCatching { client.createSession(meeting) }.fold({ "Reunión guardada y compartida con tus dispositivos vinculados." },
                { "La reunión quedó guardada en este teléfono, pero no se pudo compartir." })
        }) { outcome -> outcome?.let(::message) }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (Manifest.permission.READ_CALENDAR in permissions) observeCalendar()
        if (requestCode == MIC_PERMISSION) {
            if (Manifest.permission.POST_NOTIFICATIONS in permissions) refreshReminders()
            val id = pendingStartId
            if (microphoneGranted() && id != null) {
                startCapture(id)
                // A refused Bluetooth permission never blocks recording; say which microphone is recording instead.
                if (bluetoothRefused(permissions)) message(BLUETOOTH_DENIED_COPY_ES)
            }
            else {
                pendingStartId = null
                showError("No se concedió acceso al micrófono. La reunión quedó guardada sin grabar.")
                // An empty result means the request was cancelled, not denied.
                if (grantResults.isNotEmpty() && Manifest.permission.RECORD_AUDIO in permissions && microphoneNeedsSettings(micAskedBefore))
                    showPermissionSettingsDialog(PermissionSettingsCopy.SPANISH)
            }
        }
        if (requestCode == NOTIFICATION_PERMISSION) refreshReminders()
        if (requestCode == SPEECH_PERMISSION) {
            if (microphoneGranted()) pendingSpeechRetry?.let { pendingSpeechRetry = null; executePhoneTranscriptRetry(it) }
            else {
                pendingSpeechRetry = null
                if (grantResults.isNotEmpty()) showPermissionSettingsDialog(PermissionSettingsCopy.SPEECH_SPANISH)
                else message("La grabación sigue guardada. Puedes volver a intentar cuando quieras.")
            }
        }
        if (requestCode == CALENDAR_PERMISSION) {
            val granted = grantResults.firstOrNull() == PackageManager.PERMISSION_GRANTED
            // An empty result means the request was cancelled, not denied, so Android may still ask again.
            val blocked = !granted && grantResults.isNotEmpty() && permissionNeedsSettings(Manifest.permission.READ_CALENDAR, calendarAskedBefore)
            background({ store.calendarPermissionBlocked = blocked }) { refreshCalendar() }
            if (granted) { refreshReminders(); chooseCalendars() }
            // Android answered instantly and will not ask again, so Ajustes › Calendarios explains itself here too.
            else if (blocked) showPermissionSettingsDialog(PermissionSettingsCopy.CALENDAR_SPANISH)
            else showError("No se concedió acceso al calendario. Tu agenda sigue vacía hasta que lo permitas.")
        }
        publish(true)
    }

    override fun onDestroy() {
        if (!preview) sessions.unobserveActive(loginChanged)
        accountProjects?.close()
        pendingScreenConsent = null
        screenDialog?.dismiss()
        ready = false; handler.removeCallbacksAndMessages(null)
        if (preparationHeld) releaseStartup(cancelled = true)
        cloudAgenda.close()
        io.execute { ownerRows?.close() }
        io.shutdown(); player?.release(); player = null
        web.removeJavascriptInterface("HallENative"); web.destroy(); super.onDestroy()
    }

    companion object {
        const val EXTRA_PREVIEW = "HALLE_PREVIEW"
        const val EXTRA_START_RECORDING = "HALLE_START_RECORDING"
        private const val SHARED_SESSION_SCAN_REQUEST = 24
        private const val FIRST_SCREEN_REQUEST = 0x4000
        private val nextScreenRequest = java.util.concurrent.atomic.AtomicInteger(FIRST_SCREEN_REQUEST)
        private const val LEGACY_ORBITA_PROMPTS = "ui-permission-prompts"
        private const val ASSET_HOST = "appassets.androidplatform.net"
        private const val ASSET_URL = "https://appassets.androidplatform.net/index.html"
        private const val MIC_PERMISSION = 21
        private const val CALENDAR_PERMISSION = 22
        private const val NOTIFICATION_PERMISSION = 23
        private const val SPEECH_PERMISSION = 25
        private const val STARTUP_TIMEOUT_MS = 8_000L
        private const val ACCOUNT_SYNC_FAST_MS = 5_000L
        private const val ACCOUNT_SYNC_IDLE_MS = 15_000L
        internal const val ACCOUNT_MEETING_PREFIX = "account-meeting:"
        private const val TEST_NOTIFICATION_ID = 0x4841
        private const val BUSY = "Ya hay una grabación en curso o preparándose."
        /** Órbita says the same thing in its cards; the native dialogs repeat it where the agenda can look empty. */
        const val CALENDAR_SYNC_NOTE =
            "Los eventos de Google u Outlook aparecen en Imba Context solo cuando se sincronizan con el calendario de este teléfono."
        /** The chooser's answer to a provider read that failed: never "this phone has no calendars". */
        const val CALENDARS_READ_FAILED = "No se pudieron leer los calendarios"
        private const val CALENDAR_SETTINGS_FALLBACK = "Abre Ajustes de Android › Apps › Imba Context para permitir el calendario."
        private const val ACCOUNTS_FALLBACK = "Abre Ajustes de Android › Cuentas para agregar tu cuenta de calendario."
        private const val GENERIC_ERROR = "No se pudo completar la acción."
    }
}

/** Resolves an Orbita meeting row ID (`account-meeting:<uuid>` for Mac/account rows, or personal `<uuid>`) to its coordinator meeting UUID. */
internal fun resolveTranscriptMeetingId(rawId: String): String =
    if (rawId.startsWith(MainActivity.ACCOUNT_MEETING_PREFIX)) rawId.removePrefix(MainActivity.ACCOUNT_MEETING_PREFIX)
    else personalMeetingID(rawId)
