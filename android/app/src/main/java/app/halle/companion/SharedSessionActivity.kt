package app.halle.companion

import android.app.Activity
import android.app.AlertDialog
import android.content.ComponentName
import android.content.Intent
import android.os.Bundle
import android.view.Gravity
import android.widget.Button
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import com.google.zxing.integration.android.IntentIntegrator
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/** Visible, user-driven pairing and metadata sharing controls. No background path starts capture. */
open class SharedSessionActivity : Activity() {
    /** Every screen of this app is Spanish, whatever language the phone is in. See [spanishContext]. */
    override fun attachBaseContext(base: android.content.Context) { super.attachBaseContext(spanishContext(base)) }

    companion object {
        const val EXTRA_SCAN_ON_LAUNCH = "app.halle.companion.EXTRA_SCAN_QR_ON_LAUNCH"
        private const val SIGN_IN = 2800
    }

    private lateinit var client: SharedSessionClient
    internal open fun accountSessions() = AccountSessions(this)
    private val sessions by lazy { accountSessions() }
    private var waitingForLogin = false
    private val ownerChanged = android.content.SharedPreferences.OnSharedPreferenceChangeListener { _, key ->
        if ((key == "active" || key == null) && !waitingForLogin && !client.ownerActive()) finish()
    }
    private lateinit var content: LinearLayout
    private lateinit var inviteInput: EditText
    private val executor: ExecutorService = Executors.newSingleThreadExecutor()
    private var closed = false
    private var busy = false
    private val buttonStatesBeforeBusy = mutableMapOf<Button, Boolean>()
    private var lastState: SharedWorkspaceState? = null
    private val mainHandler = android.os.Handler(android.os.Looper.getMainLooper())
    private val poll = object : Runnable {
        override fun run() {
            if (closed || !client.paired()) return
            if (busy) {
                mainHandler.postDelayed(this, 500L)
                return
            }
            runNetwork(
                operation = { client.state() },
                onSuccess = { state ->
                    lastState = state
                    render()
                    val lease = state.activeLease
                    val delay = if (lease?.handoffRequestedDeviceId != null) 2_000L else 10_000L
                    mainHandler.postDelayed(this, delay)
                },
                onFailure = { mainHandler.postDelayed(this, 2_000L) },
            )
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // Grafito adaptable (claro / oscuro with Android's dark mode): the manifest's OrbitaTheme plus its palette.
        OrbitaColors.adopt(this)
        super.onCreate(savedInstanceState)
        // Staging builds must never reach the production pairing coordinator; MainActivity hides the entry point.
        if (BuildConfig.STAGING) { finish(); return }
        client = SharedSessionClient(this, sessions)
        if (savedInstanceState?.getString("ownerStamp")?.let { it != sessions.activeStamp() } == true) { finish(); return }
        if (!client.ownerActive()) {
            waitingForLogin = true
            if (savedInstanceState?.getBoolean("waitingForLogin") != true) startActivityForResult(
                Intent(this, AccountCalendarActivity::class.java).putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true), SIGN_IN)
            return
        }
        render()
        val scanRequested = intent.getBooleanExtra(EXTRA_SCAN_ON_LAUNCH, false)
        intent.removeExtra(EXTRA_SCAN_ON_LAUNCH)
        if (savedInstanceState == null && scanRequested &&
            callingActivity == ComponentName(this, MainActivity::class.java)) {
            mainHandler.post { if (!closed) scanPairingCode() }
        }
        if (client.paired()) mainHandler.post(poll)
    }

    override fun onSaveInstanceState(state: Bundle) {
        super.onSaveInstanceState(state)
        state.putBoolean("waitingForLogin", waitingForLogin)
        if (!waitingForLogin && ::client.isInitialized && client.ownerActive()) state.putString("ownerStamp", sessions.activeStamp())
    }

    override fun onStart() {
        super.onStart()
        if (!::client.isInitialized || waitingForLogin) return
        sessions.observeActive(ownerChanged)
        if (!client.ownerActive()) finish()
    }

    override fun onStop() { sessions.unobserveActive(ownerChanged); super.onStop() }

    override fun onDestroy() {
        closed = true
        mainHandler.removeCallbacks(poll)
        executor.shutdownNow()
        super.onDestroy()
    }

    private fun render() {
        val scroll = ScrollView(this).apply { setBackgroundColor(OrbitaColors.BG) }
        content = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(20), dp(24), dp(20), dp(28))
        }
        scroll.addView(content)
        setContentView(scroll)
        content.addView(label("Espacio compartido", 25, 0xff1f322e.toInt(), true))
        content.addView(label(
            "Los detalles de tus reuniones se comparten cifrados entre tus dispositivos Imba-Context. El audio se queda en el teléfono que graba; este coordinador nunca recibe audio ni enciende un micrófono.",
            14, 0xff52675e.toInt(),
        ))
        content.addView(space(14))

        if (!client.paired()) {
            if (client.hasUnassignedPairing()) content.addView(label(
                "Para usar un espacio vinculado en una versión anterior, pide una invitación nueva en tu Mac y confirma la vinculación desde esta cuenta.",
                14, 0xff52675e.toInt()))
            content.addView(button("Escanear QR de un Mac") { scanPairingCode() })
            content.addView(space(8))
            content.addView(button("Crear un espacio compartido") {
                runNetwork({ client.createWorkspace(android.os.Build.MODEL ?: "Teléfono Android") }) { link ->
                    showInvitation(link)
                    lastState = null
                    render()
                    refreshStateAndPoll()
                }
            })
            content.addView(space(12))
            content.addView(label("Unirse con una invitación", 17, 0xff263a32.toInt(), true))
            inviteInput = EditText(this).apply {
                hint = "Pega un enlace de invitación o un código de vinculación de Imba Context"
                minLines = 2
                gravity = Gravity.TOP
                setText(intent?.dataString.orEmpty())
            }
            content.addView(inviteInput)
            content.addView(button("Revisar invitación") { reviewInvitation() })
            content.addView(space(8))
            content.addView(label("Un teléfono sin vincular se une al escanear un QR válido. Las invitaciones pegadas se revisan antes de unirse. Usa solo invitaciones de un espacio en el que confíes.", 12, 0xff65776f.toInt()))
            return
        }

        val state = lastState
        content.addView(label("Este dispositivo está vinculado", 17, 0xff286b4d.toInt(), true))
        content.addView(button("Escanear QR para cambiar de espacio") { scanPairingCode() })
        content.addView(button("Actualizar el espacio compartido") {
            runNetwork({ client.state() }) { lastState = it; render() }
        })
        if (state == null) {
            content.addView(label("Cargando el espacio…", 13, 0xff65776f.toInt()))
            return
        }
        if (state.ownerDeviceId == client.currentDeviceId()) {
            content.addView(button("Compartir una invitación nueva") {
                AlertDialog.Builder(this).setTitle("¿Crear una invitación nueva?")
                    .setMessage("Esto anula cualquier invitación anterior y vence en 10 minutos.")
                    .setPositiveButton("Crear invitación") { _, _ ->
                        runNetwork({ client.createInvitationLink() }) { showInvitation(it) }
                    }.setNegativeButton("Cancelar", null).show()
            })
        }
        content.addView(space(8))
        content.addView(label("Dispositivos · " + state.devices.count { it.revokedAtMs == null }, 15, 0xff263a32.toInt(), true))
        val isOwner = state.ownerDeviceId == client.currentDeviceId()
        state.devices.filter { it.revokedAtMs == null }.forEach { device ->
            content.addView(label(device.name + if (device.id == state.ownerDeviceId) " · Propietario" else "", 13, 0xff52675e.toInt()))
            if (isOwner && device.id != client.currentDeviceId()) {
                content.addView(button("Quitar " + device.name) {
                    AlertDialog.Builder(this).setTitle("¿Quitar este dispositivo?")
                        .setMessage("Perderá de inmediato el acceso al espacio compartido.")
                        .setPositiveButton("Quitar") { _, _ ->
                            runNetwork({ client.revokeDevice(device.id) }) {
                                toast("Se quitó el acceso de ese dispositivo.")
                                refreshState()
                            }
                        }.setNegativeButton("Cancelar", null).show()
                })
            }
        }
        content.addView(space(10))
        content.addView(label("Reuniones compartidas · " + state.sessions.size, 15, 0xff263a32.toInt(), true))
        state.sessions.forEach { session ->
            content.addView(label(
                (session.title ?: "Detalles de la reunión no disponibles") +
                    (session.projectName?.let { " · " + it } ?: "") +
                    if (session.decryptionFailed) " · No se pudo descifrar" else "",
                14, if (session.decryptionFailed) 0xff9b4635.toInt() else 0xff263a32.toInt(), true,
            ))
            if (!session.decryptionFailed) {
                content.addView(button("Cambiar el proyecto") { chooseProject(session) })
                content.addView(button("Preparar esta reunión para grabarla en este teléfono") {
                    runCatching {
                        val meetings = MobileMeetingStore(this)
                        meetings.draftForSharedSession(session.id) ?: meetings.createDraft(
                            title = session.title ?: "Reunión",
                            projectName = session.projectName,
                            scheduledStartAtMs = session.startAtMs,
                            scheduledEndAtMs = session.endAtMs,
                            sharedSessionId = session.id,
                        )
                    }.onSuccess { draft ->
                        startActivity(Intent(this, MainActivity::class.java)
                            .putExtra(MainActivity.EXTRA_START_RECORDING, draft.id))
                    }.onFailure { toast(it.message ?: "No se pudo preparar esta reunión en este teléfono.") }
                })
            }
        }
        content.addView(space(10))
        content.addView(label(
            when {
                state.activeLease == null -> "Ningún teléfono está grabando ahora."
                state.activeLease.handoffRequestedDeviceId != null ->
                    "Pedimos el relevo. El teléfono que graba se detendrá al recibirlo."
                else -> "Ahora graba: " + (state.devices.firstOrNull { it.id == state.activeLease.deviceId }?.name ?: "otro dispositivo") + "."
            },
            13, 0xff52675e.toInt(),
        ))
        val activeLease = state.activeLease
        if (activeLease != null && activeLease.deviceId != currentDeviceId(state)) {
            val holderName = state.devices.firstOrNull { it.id == activeLease.deviceId }?.name ?: "otro dispositivo"
            content.addView(button(
                if (activeLease.handoffRequestedDeviceId == currentDeviceId(state)) "Relevo pedido · esperando a " + holderName
                else "Pedir el relevo a " + holderName,
            ) {
                runNetwork({ client.requestHandoffToThisDevice() }) {
                    toast("Pedimos el relevo. El teléfono que graba se detendrá al recibirlo.")
                    lastState = null
                    refreshState()
                }
            }.apply { isEnabled = activeLease.handoffRequestedDeviceId != currentDeviceId(state) })
        }
        content.addView(space(10))
        val localDrafts = MobileMeetingStore(this).list().filter { it.status == MobileMeetingStatus.DRAFT }
        content.addView(label("Borradores de este teléfono listos para compartir · " + localDrafts.size, 15, 0xff263a32.toInt(), true))
        localDrafts.forEach { meeting ->
            content.addView(button("Compartir «" + meeting.title + "»") {
                try {
                    runNetwork({ client.createSession(meeting) }) {
                        toast("Se compartieron los detalles cifrados de la reunión.")
                        refreshState()
                    }
                } catch (error: Exception) {
                    toast(error.message ?: "No se pudo compartir esta reunión.")
                }
            })
        }
        content.addView(space(12))
        val activeRecording = MobileMeetingStore(this).activeRecording()
        val pendingRecording = SharedSessionClient.recordingPreparationActive()
        val otherActiveDevices = state.devices.count { it.revokedAtMs == null && it.id != client.currentDeviceId() }
        val ownerMustRevokeFirst = isOwner && otherActiveDevices > 0
        content.addView(button(
            if (activeRecording != null) "Detén la grabación de este teléfono antes de salir"
            else if (pendingRecording) "Espera a que termine la preparación de la grabación"
            else if (ownerMustRevokeFirst) "Quita los otros dispositivos antes de que salga el propietario"
            else "Salir del espacio compartido",
        ) {
            AlertDialog.Builder(this).setTitle("¿Salir del espacio compartido?")
                .setMessage("Este dispositivo perderá el acceso compartido. Las reuniones y grabaciones de este teléfono se conservan.")
                .setPositiveButton("Salir") { _, _ ->
                    runNetwork({ client.leaveWorkspace() }) {
                        lastState = null
                        render()
                        toast("Este dispositivo salió del espacio compartido.")
                    }
                }.setNegativeButton("Cancelar", null).show()
        }.apply { isEnabled = activeRecording == null && !pendingRecording && !busy && !ownerMustRevokeFirst })
    }

    private fun reviewInvitation() {
        val raw = inviteInput.text.toString().trim()
        val parsed = runCatching { client.parsePairingInput(raw) }.getOrElse {
            toast("Esa invitación no es válida o usa un coordinador no admitido.")
            return
        }
        AlertDialog.Builder(this)
            .setTitle("¿Unirse al espacio compartido?")
            .setMessage("Este teléfono se vinculará con el espacio " + parsed.workspaceId +
                ". Los títulos de las reuniones y los detalles de proyecto viajan cifrados entre dispositivos. Continúa solo si confías en esta invitación.")
            .setPositiveButton("Unirse") { _, _ ->
                runNetwork({ client.joinWorkspace(raw, android.os.Build.MODEL ?: "Teléfono Android") }) {
                    lastState = null
                    render()
                    refreshStateAndPoll()
                }
            }.setNegativeButton("Cancelar", null).show()
    }

    private fun scanPairingCode() {
        if (busy || !client.ownerActive()) return
        val options = IntentIntegrator(this)
            .setDesiredBarcodeFormats(IntentIntegrator.QR_CODE)
            .setPrompt("Escanea el QR de invitación de Imba-Context en tu Mac")
            .setBeepEnabled(false)
            .setBarcodeImageEnabled(false)
            // The manifest owns portrait orientation. ZXing must not lock the
            // device's previous display rotation over that explicit choice.
            .setOrientationLocked(false)
        options.initiateScan()
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == SIGN_IN) {
            if (sessions.current() != null) recreate() else finish()
            return
        }
        if (!client.ownerActive()) { finish(); return }
        val result = IntentIntegrator.parseActivityResult(requestCode, resultCode, data) ?: return
        val scanned = result.contents ?: run {
            toast("Se canceló el escaneo. No se cambió la vinculación.")
            return
        }
        val parsed = runCatching { client.parsePairingInput(scanned) }.getOrElse {
            toast("El QR no es una invitación de Imba-Context válida para este servicio.")
            return
        }
        val storedCredentialsExist = client.hasStoredEntry() || client.hasUnassignedPairing()
        if (client.paired() || storedCredentialsExist) {
            val previousWorkspace = client.currentWorkspaceId()
            val target = parsed.workspaceId
            AlertDialog.Builder(this)
                .setTitle("¿Cambiar la vinculación de este teléfono?")
                .setMessage(if (previousWorkspace != null) {
                    "Se vinculará con el espacio $target. La vinculación guardada con $previousWorkspace se reemplazará solo si la nueva invitación se acepta."
                } else {
                    "Confirma que quieres vincular tu cuenta actual de Imba-Context con el espacio $target. Puedes comprobar el espacio en el Mac que mostró el QR."
                })
                .setPositiveButton("Vincular") { _, _ -> joinScannedInvitation(scanned) }
                .setNegativeButton("Cancelar", null)
                .show()
        } else {
            // Scanning an invite on an unpaired phone is the user's explicit instruction to link it.
            joinScannedInvitation(scanned)
        }
    }

    private fun joinScannedInvitation(invitation: String) {
        if (busy) {
            mainHandler.postDelayed({ if (!closed) joinScannedInvitation(invitation) }, 400L)
            return
        }
        runNetwork(
            operation = { client.joinWorkspace(invitation, android.os.Build.MODEL ?: "Teléfono Android") },
            onSuccess = {
                lastState = null
                render()
                toast("Teléfono vinculado al espacio compartido.")
                refreshStateAndPoll()
            },
            errorMessage = ::pairingFailureMessage,
        )
    }

    private fun pairingFailureMessage(error: Throwable): String = when {
        error is WorkspaceChangeBlockedException -> error.message ?: "Termina la grabación antes de cambiar de espacio."
        error is SharedCoordinatorException && error.code in setOf("invite_invalid", "invite_expired") ->
            "La invitación venció o ya se usó. Pide un QR nuevo en tu Mac."
        error is SharedCoordinatorException && error.code == "rate_limited" ->
            "Demasiados intentos. Espera un momento y vuelve a escanear."
        else -> "No se pudo vincular el teléfono. Revisa la conexión y vuelve a intentarlo."
    }

    private fun showInvitation(link: String) {
        AlertDialog.Builder(this).setTitle("Invitación al espacio compartido")
            .setMessage("Esta invitación de un solo uso contiene el acceso al espacio y su clave de cifrado. Compártela solo con un dispositivo en el que confíes.\n\n" + link)
            .setPositiveButton("Compartir") { _, _ ->
                val share = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, link)
                startActivity(Intent.createChooser(share, "Compartir la invitación de Imba Context"))
            }.setNeutralButton("Listo", null).show()
    }

    private fun chooseProject(session: SharedSession) {
        val projects = LocalStore(this).projects()
        val choices = projects + listOf("Sin proyecto")
        AlertDialog.Builder(this).setTitle("Proyecto de " + (session.title ?: "la reunión"))
            .setItems(choices.toTypedArray()) { _, index ->
                val project = projects.getOrNull(index)
                runNetwork({ client.updateSessionProject(session.id, project, session.revision) }) {
                    toast("Se actualizó el proyecto cifrado.")
                    refreshState()
                }
            }.setNegativeButton("Cancelar", null).show()
    }

    private fun currentDeviceId(state: SharedWorkspaceState): String? = client.currentDeviceId()

    private fun refreshState() {
        runNetwork({ client.state() }) { lastState = it; render() }
    }

    private fun refreshStateAndPoll() {
        mainHandler.removeCallbacks(poll)
        runNetwork(
            operation = { client.state() },
            onSuccess = { state ->
                lastState = state
                render()
                val delay = if (state.activeLease?.handoffRequestedDeviceId != null) 2_000L else 10_000L
                mainHandler.postDelayed(poll, delay)
            },
            onFailure = { mainHandler.postDelayed(poll, 2_000L) },
        )
    }

    private fun <T> runNetwork(
        operation: () -> T,
        onFailure: ((Throwable) -> Unit)? = null,
        errorMessage: (Throwable) -> String = { it.message ?: "No se pudo conectar con el coordinador del espacio compartido." },
        onSuccess: (T) -> Unit,
    ) {
        if (busy || !client.ownerActive()) return
        busy = true
        setControlsEnabled(false)
        executor.execute {
            val result = runCatching { check(client.ownerActive()); operation() }
            mainHandler.post {
                if (closed || !client.ownerActive()) return@post
                busy = false
                result.onSuccess(onSuccess).onFailure { error ->
                    toast(errorMessage(error))
                    onFailure?.invoke(error)
                }
                setControlsEnabled(true)
            }
        }
    }

    private fun setControlsEnabled(enabled: Boolean) {
        if (enabled) {
            buttonStatesBeforeBusy.forEach { (button, wasEnabled) -> button.isEnabled = wasEnabled }
            buttonStatesBeforeBusy.clear()
            return
        }
        buttonStatesBeforeBusy.clear()
        fun visit(view: android.view.View) {
            if (view is Button) {
                buttonStatesBeforeBusy[view] = view.isEnabled
                view.isEnabled = false
            }
            if (view is android.view.ViewGroup) {
                for (index in 0 until view.childCount) visit(view.getChildAt(index))
            }
        }
        visit(content)
    }

    private fun button(title: String, action: () -> Unit) = Button(this).apply {
        text = title
        setOnClickListener { if (client.ownerActive()) action() else finish() }
    }

    private fun label(value: String, size: Int, color: Int, bold: Boolean = false) = TextView(this).apply {
        text = value
        textSize = size.toFloat()
        setTextColor(if (size >= 17 || bold) OrbitaColors.TEXT else OrbitaColors.MUTED)
        if (bold) setTypeface(typeface, android.graphics.Typeface.BOLD)
        setPadding(dp(2), dp(6), dp(2), dp(6))
    }

    private fun space(height: Int) = TextView(this).apply {
        layoutParams = LinearLayout.LayoutParams(1, dp(height))
    }
    private fun dp(value: Int) = (value * resources.displayMetrics.density).toInt()
    private fun toast(value: String) = Toast.makeText(this, value, Toast.LENGTH_LONG).show()
}
