package app.halle.companion

import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.os.Looper
import android.view.View
import android.view.ViewGroup
import android.webkit.WebView
import android.widget.Button
import android.widget.EditText
import android.widget.TextView
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowAlertDialog
import java.util.concurrent.TimeUnit

internal class FixtureSignedInMainActivity : MainActivity() {
    override fun accountSessions() = testSessions(this)
    companion object {
        fun testSessions(context: Context) = AccountSessions(context, { it.toByteArray() }, { String(it) })
        fun seed(context: Context): AccountSession {
            val session = AccountSession("https://accounts.example.test", "fixture-owner", "test-only", Long.MAX_VALUE)
            testSessions(context).save(session)
            return session
        }
    }
}

internal class FixtureHallELoginActivity : AccountCalendarActivity() {
    val calls = mutableListOf<String>()
    val rosterCalls = mutableListOf<String>()
    val methodReads = mutableListOf<String>()
    val writes = mutableListOf<String>()
    val consent = mutableListOf<String>()
    private val remote by lazy { intent.getStringArrayExtra("fixtureRemoteEmails").orEmpty().toMutableSet() }
    override fun accountSessions() = FixtureSignedInMainActivity.testSessions(this)
    override fun regularLoginOrigin(): String? = if (intent.getBooleanExtra("fixtureEmptyPackagedOrigin", false))
        accountSessions().loginOrigin("") else "https://accounts.example.test"
    override fun requestAuthMethods(origin: String): JSONObject {
        methodReads += origin
        when (intent.getStringExtra("fixtureDiscoveryFailure")) {
            "legacy" -> throw AccountHttpError(404, "not_found")
            "offline" -> throw java.io.IOException("Fixture offline")
        }
        return JSONObject().put("email", intent.getBooleanExtra("fixtureEmail", true))
            .put("google", intent.getBooleanExtra("fixtureGoogle", true))
            .put("microsoft", intent.getBooleanExtra("fixtureMicrosoft", false))
    }
    override fun authenticate(origin: String, path: String, body: JSONObject, linked: AccountSession?): JSONObject {
        calls += path
        require(origin == regularLoginOrigin() && linked == null)
        if (path == "/auth/browser/start" && intent.getBooleanExtra("fixtureGoogleUnavailable", false)) {
            throw AccountHttpError(503, "google_unavailable")
        }
        intent.getStringExtra("fixtureFinishFailure")?.takeIf { path == "/auth/browser/finish" }?.let {
            throw AccountHttpError(intent.getIntExtra("fixtureFinishStatus", 401), it)
        }
        return when (path) {
            "/auth/email/start" -> { require(body.getString("email") == "owner@example.test"); JSONObject().put("challengeId", "test") }
            "/auth/email/verify" -> {
                require(body.getString("code") == "12345678")
                JSONObject().put("userId", "fixture-owner").put("token", "test-only").put("expiresAt", Long.MAX_VALUE).put("email", "owner@example.test")
            }
            "/auth/browser/start" -> JSONObject().put("url", if (body.optString("provider") == "microsoft")
                "https://login.microsoftonline.com/common/oauth2/v2.0/authorize?state=fixture"
                else "https://accounts.google.com/o/oauth2/v2/auth?state=fixture").put("pollToken", "test-poll")
            "/auth/browser/finish" -> {
                require(body.getString("pollToken") == "test-poll" && body.getString("confirmationCode") == "12345678")
                JSONObject().put("userId", "fixture-owner").put("token", "test-only").put("expiresAt", Long.MAX_VALUE)
                    .put("email", "fixture@gmail.test")
            }
            else -> error("Unexpected request")
        }
    }
    override fun authorizeLink(email: String) {
        consent += email
        finishLink(email, "test-only", GoogleEventGrants(this).version(email))
    }
    override fun readable(email: String, token: String): List<LinkedCalendar> {
        check(token == "test-only" && email in consent)
        return listOf(LinkedCalendar(email, "Primary $email"), LinkedCalendar("shared-$email", "Work"))
    }
    override fun requestRoster(session: AccountSession, method: String, email: String?): JSONObject {
        rosterCalls += method
        require(session.userId == "fixture-owner")
        when (method) {
            "GET" -> require(email == null)
            "PUT" -> { writes += requireNotNull(email); remote.add(email) }
            "DELETE" -> remote.remove(requireNotNull(email))
            else -> error(method)
        }
        return JSONObject().put("emails", JSONArray(remote))
    }
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AccountOnboardingTest {
    private val app get() = RuntimeEnvironment.getApplication()
    private fun views(v: View): List<View> = listOf(v) + if (v is ViewGroup) (0 until v.childCount).flatMap { views(v.getChildAt(it)) } else emptyList()
    private fun drainUntil(check: () -> Boolean) {
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
        while (!check() && System.nanoTime() < deadline) {
            shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
        assertTrue(check())
    }
    private fun buttons(screen: android.app.Activity) = views(screen.window.decorView).filterIsInstance<Button>()
    private fun waitForButton(screen: android.app.Activity, label: String): Button {
        drainUntil { buttons(screen).any { it.text == label } }
        return buttons(screen).single { it.text == label }
    }

    @Test fun regularSignInWithoutAConfiguredOrVerifiedOriginExplainsTheUpdateAndKeepsLocalData() {
        FixtureSignedInMainActivity.testSessions(app).lastOrigin = "https://old-unverified.example.test"
        val intent = Intent(app, AccountCalendarActivity::class.java)
            .putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true)
            .putExtra("fixtureEmptyPackagedOrigin", true)
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        val screen = ctrl.get()
        val elements = views(screen.window.decorView)
        val labels = elements.filterIsInstance<Button>().map { it.text.toString().lowercase() }
        assertFalse(labels.any { "entrar con" in it || "reintent" in it || "intentar" in it || "volver a comprobar" in it })
        assertTrue(elements.filterIsInstance<EditText>().isEmpty())
        val copy = elements.filterIsInstance<TextView>().joinToString(" ") { it.text }.lowercase()
        assertTrue(copy, "actualiz" in copy && "datos" in copy && "teléfono" in copy)
        assertTrue(screen.calls.isEmpty())
        assertTrue(screen.methodReads.isEmpty())
        assertTrue(screen.rosterCalls.isEmpty())
        assertTrue(screen.consent.isEmpty())
        assertNull(shadowOf(screen).nextStartedActivity)
        assertNull(screen.accountSessions().current())
        ctrl.pause().stop().destroy()
    }

    @Test fun loginAndIdentityLinkChoicesUseTheServicesAdvertisedMethods() {
        for (google in listOf(false, true)) {
            val intent = AccountCalendarActivity.accountsIntent(app)
                .putExtra("fixtureGoogle", google).putExtra("fixtureEmail", !google)
            val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
            val screen = ctrl.get()
            val enabled = if (google) "Continuar con Google" else "Entrar con correo"
            val disabled = if (google) "Entrar con correo" else "Continuar con Google"
            waitForButton(screen, enabled)
            assertFalse(buttons(screen).any { it.text == disabled })
            assertTrue(screen.calls.isEmpty())
            assertEquals(listOf("https://accounts.example.test"), screen.methodReads)
            ctrl.pause().stop().destroy()

            val signed = FixtureSignedInMainActivity.seed(app)
            val calendar = "still-linked@example.test"
            val links = LinkedGoogleCalendars(app, signed.scope)
            links.link(calendar, listOf(LinkedCalendar(calendar, "Primary")), listOf(calendar))
            intent.putExtra("fixtureRemoteEmails", arrayOf(calendar))
            val settings = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
            val manager = settings.get()
            waitForButton(manager, "Vincular otro método de inicio…").performClick()
            val choices = ShadowAlertDialog.getLatestAlertDialog()
            assertEquals(listOf(if (google) "Google" else "Código por correo"),
                (0 until choices.listView.count).map { choices.listView.getItemAtPosition(it).toString() })
            assertEquals(signed, manager.accountSessions().current())
            assertEquals(listOf(calendar), links.emails())
            assertTrue(manager.calls.isEmpty())
            choices.dismiss()
            settings.pause().stop().destroy()
            assertTrue(manager.accountSessions().logout(signed, false))
        }
    }

    @Test fun aLegacyOrOfflineMethodsEndpointKeepsTheExistingSignInOptions() {
        for (failure in listOf("legacy", "offline")) {
            val intent = AccountCalendarActivity.accountsIntent(app).putExtra("fixtureDiscoveryFailure", failure)
            val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
            val screen = ctrl.get()
            waitForButton(screen, "Continuar con Google")
            assertTrue(buttons(screen).any { it.text == "Usar otro correo" })
            assertTrue(screen.calls.isEmpty())
            ctrl.pause().stop().destroy()
        }
    }

    @Test fun googleUnavailableOffersEmailAndWaitsForTheUserToRequestACode() {
        val intent = AccountCalendarActivity.accountsIntent(app).putExtra("fixtureGoogleUnavailable", true)
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        val screen = ctrl.get()
        waitForButton(screen, "Continuar con Google").performClick()
        drainUntil { views(screen.window.decorView).filterIsInstance<TextView>().any {
            "Google no está disponible" in it.text && "Entrar con correo" in it.text
        } }
        assertFalse(buttons(screen).any { it.text == "Continuar con Google" })
        assertEquals(listOf("/auth/browser/start"), screen.calls)
        assertNull(shadowOf(screen).nextStartedActivity)
        assertNull(screen.accountSessions().current())
        waitForButton(screen, "Entrar con correo").performClick()
        val dialog = ShadowAlertDialog.getLatestAlertDialog()
        assertEquals(listOf("/auth/browser/start"), screen.calls)
        views(dialog.window!!.decorView).filterIsInstance<EditText>().single().setText("owner@example.test")
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainUntil { dialog !== ShadowAlertDialog.getLatestAlertDialog() }
        assertEquals(listOf("/auth/browser/start", "/auth/email/start"), screen.calls)
        ctrl.pause().stop().destroy()
    }

    @Test fun localTranscriptionRequiresConfirmationFromBothRecordingEntryPoints() {
        val owner = FixtureSignedInMainActivity.seed(app)
        val cal = AccountCalendar(app, owner)
        cal.refreshFeatures { _, _, _, _ -> JSONObject().put("userId", owner.userId)
            .put("features", JSONObject().put("transcriptArchive", true).put("audioStorage", false).put("transcriptImportQuota", true)) }
        fun record(store: MobileMeetingStore, meetingId: String? = null): String {
            val id = store.createDraft("Grabación sintética", sourceEventKey = meetingId).id
            val file = requireNotNull(store.claimRecording(id))
            assertTrue(store.markRecordingStarted(id))
            file.writeBytes(byteArrayOf(1, 2, 3))
            assertTrue(store.completeRecording(id, file, 25_000))
            return id
        }
        fun choose(label: String, choices: List<String> = listOf(label)) {
            var dialog: AlertDialog? = null
            drainUntil {
                dialog = ShadowAlertDialog.getLatestAlertDialog()
                dialog?.isShowing == true && dialog?.listView?.adapter?.count == choices.size
            }
            val list = requireNotNull(dialog).listView
            assertEquals(choices, (0 until list.count).map { list.getItemAtPosition(it).toString() })
            val index = choices.indexOf(label)
            list.performItemClick(null, index, list.getItemIdAtPosition(index))
        }
        val personal = record(MobileMeetingStore(app, personalOwnerScope = owner.scope))
        val main = Robolectric.buildActivity(FixtureSignedInMainActivity::class.java).setup()
        val web = views(main.get().window.decorView).filterIsInstance<WebView>().single()
        val host = shadowOf(web)
        host.webViewClient.onPageFinished(web, web.url)
        val bridge = host.getJavascriptInterface("HallENative") as MainActivity.Bridge
        bridge.dispatch("personalTranscription", JSONObject().put("id", personal).toString())
        val languageChoices = listOf("Español", "Inglés")
        choose("En este teléfono")
        choose("Español", languageChoices)
        assertNull(cal.phoneTranscripts.state(personal))
        val confirm = ShadowAlertDialog.getLatestAlertDialog()
        assertTrue(views(confirm.window!!.decorView).filterIsInstance<TextView>().any { it.text.contains("modelo de voz") })
        confirm.getButton(AlertDialog.BUTTON_NEGATIVE).performClick()
        assertNull(cal.phoneTranscripts.state(personal))
        bridge.dispatch("personalTranscription", JSONObject().put("id", personal).toString())
        choose("En este teléfono")
        choose("Inglés", languageChoices)
        ShadowAlertDialog.getLatestAlertDialog().getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainUntil { cal.phoneTranscripts.state(personal) != null }
        assertEquals(personalMeetingID(personal), cal.phoneTranscripts.state(personal)?.getString("meeting"))
        assertEquals("en-US", cal.phoneTranscripts.state(personal)?.getString("locale"))
        assertNull(cal.upload(personal))
        val defaultChoices = listOf("En este teléfono", "Desactivar transcripción automática")
        bridge.dispatch("personalTranscription", "{}")
        choose(defaultChoices.first(), defaultChoices)
        choose("Español", languageChoices)
        assertNull(cal.personalTranscriptions.consent())
        ShadowAlertDialog.getLatestAlertDialog().getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainUntil { cal.personalTranscriptions.consent()?.provider == ON_DEVICE_TRANSCRIPTION }
        assertEquals("es-ES", AccountCalendar(app, owner).personalTranscriptions.recognitionLocale().toLanguageTag())
        assertEquals("en-US", cal.phoneTranscripts.state(personal)?.getString("locale"))
        bridge.dispatch("personalTranscription", "{}")
        choose(defaultChoices.last(), defaultChoices)
        drainUntil { cal.personalTranscriptions.consent() == null }
        main.pause().stop().destroy()

        val mid = java.util.UUID.randomUUID().toString()
        val linked = record(cal.media, mid)
        val row = JSONObject().put("id", mid).put("title", "Reunión sintética").put("revision", 1)
            .put("startAt", "2021-01-01T10:00:00Z").put("endAt", "2021-01-01T11:00:00Z").put("recordings", JSONArray())
        app.getSharedPreferences("private-calendar-${owner.scope}", Context.MODE_PRIVATE)
            .edit().putString("snapshot", JSONArray().put(row).toString()).commit()
        val direct = Intent(app, FixtureHallELoginActivity::class.java)
            .putExtra(AccountCalendarActivity.EXTRA_ACCOUNT_MEETING_ID, mid)
            .putExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE, owner.scope)
            .putExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP, FixtureSignedInMainActivity.testSessions(app).activeStamp())
        val account = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, direct).setup()
        waitForButton(account.get(), "Transcribir en este teléfono…").performClick()
        choose("Transcribir en este teléfono y sincronizar el texto")
        choose("Español", languageChoices)
        assertNull(cal.phoneTranscripts.state(linked))
        ShadowAlertDialog.getLatestAlertDialog().getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainUntil { cal.phoneTranscripts.state(linked) != null }
        assertEquals(mid, cal.phoneTranscripts.state(linked)?.getString("meeting"))
        assertEquals("es-ES", cal.phoneTranscripts.state(linked)?.getString("locale"))
        assertNull(cal.upload(linked))
        account.pause().stop().destroy()
    }

    @Test fun documentExportWritesTheCompleteOversizedTextAndCancelsWhenTheSignedInUserChanges() {
        val owner = FixtureSignedInMainActivity.seed(app)
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        val cal = AccountCalendar(app, owner)
        val id = java.util.UUID.randomUUID().toString()
        val wholeText = "Texto sintético.\n".repeat(34_000)
        assertTrue(cal.phoneTranscripts.enqueue(id, personalMeetingID(id), true))
        cal.phoneTranscripts.recognize(id, app.cacheDir, { true }) { _, _ -> wholeText }
        assertEquals("too_large", cal.phoneTranscripts.state(id)?.getString("problem"))
        val controller = Robolectric.buildActivity(android.app.Activity::class.java).setup()
        val activity = controller.get()
        val messages = mutableListOf<String>()
        val export = PhoneTranscriptExport(activity, sessions, java.util.concurrent.Executor { it.run() }) { messages += it }
        val uri = android.net.Uri.parse("content://fixture.example.test/transcript")
        fun pick(): Int {
            export.choose(cal, id)
            val request = shadowOf(activity).nextStartedActivityForResult
            assertEquals(Intent.ACTION_CREATE_DOCUMENT, request.intent.action)
            assertEquals("text/plain", request.intent.type)
            assertEquals(setOf(Intent.EXTRA_TITLE), request.intent.extras?.keySet())
            return request.requestCode
        }
        val copy = java.io.ByteArrayOutputStream()
        shadowOf(activity.contentResolver).registerOutputStream(uri, copy)
        assertTrue(export.result(pick(), android.app.Activity.RESULT_OK, Intent().setData(uri)))
        assertEquals(wholeText, copy.toString("UTF-8"))
        assertEquals(listOf("Transcripción exportada."), messages)
        val otherCopy = java.io.ByteArrayOutputStream()
        shadowOf(activity.contentResolver).registerOutputStream(uri, otherCopy)
        val request = pick()
        val restored = android.os.Bundle().also(export::save)
        export.restore(restored)
        sessions.save(owner.copy(userId = "another-test-user", token = "other-test-session"))
        assertTrue(export.result(request, android.app.Activity.RESULT_OK, Intent().setData(uri)))
        assertEquals(0, otherCopy.size())
        assertEquals(1, messages.size)
        controller.pause().stop().destroy()
    }

    @Test fun transcriptActionPinsTheNativeReaderToTheCurrentOwnerAndLoginGeneration() {
        val app = RuntimeEnvironment.getApplication()
        val owner = FixtureSignedInMainActivity.seed(app)
        val controller = Robolectric.buildActivity(FixtureSignedInMainActivity::class.java).create()
        val main = controller.get()
        val web = views(main.window.decorView).filterIsInstance<WebView>().single()
        val host = shadowOf(web)
        host.webViewClient.onPageFinished(web, web.url)
        val bridge = host.getJavascriptInterface("HallENative") as MainActivity.Bridge
        bridge.dispatch("accountTranscripts", "{}")
        val reader = shadowOf(main).nextStartedActivity
        assertEquals(AccountCalendarActivity::class.java.name, reader.component?.className)
        assertTrue(reader.getBooleanExtra(AccountCalendarActivity.EXTRA_TRANSCRIPTS, false))
        assertEquals(owner.scope, reader.getStringExtra(AccountCalendarActivity.EXTRA_PROJECT_SCOPE))
        assertEquals(main.accountSessions().activeStamp(), reader.getStringExtra(AccountCalendarActivity.EXTRA_PROJECT_STAMP))
        controller.destroy()
    }

    @Test fun firstLaunchRequiresLoginAndEmailCodeLeadsBackToOrbita() {
        val main = Robolectric.buildActivity(FixtureSignedInMainActivity::class.java).create().get()
        val web = views(main.window.decorView).filterIsInstance<WebView>().single()
        val host = shadowOf(web)
        host.webViewClient.onPageFinished(web, web.url)
        val bridge = host.getJavascriptInterface("HallENative") as MainActivity.Bridge
        bridge.dispatch("createGoogleEvent", """{"date":"2027-02-03"}""")
        assertNull(shadowOf(main).nextStartedActivity)
        bridge.dispatch("manageHallEAccount", "{}")
        val signIn = shadowOf(main).nextStartedActivity
        assertTrue(signIn.getBooleanExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, false))
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, signIn).setup()
        val login = ctrl.get()
        waitForButton(login, "Usar otro correo").performClick()
        val start = ShadowAlertDialog.getLatestAlertDialog()
        val inputs = views(start.window!!.decorView).filterIsInstance<EditText>()
        assertEquals(1, inputs.size)
        inputs.single().setText("owner@example.test")
        start.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainUntil { start !== ShadowAlertDialog.getLatestAlertDialog() }
        val verify = ShadowAlertDialog.getLatestAlertDialog()
        views(verify.window!!.decorView).filterIsInstance<EditText>().single().setText("12345678")
        verify.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        val matching = login.getString(R.string.cal_link_matching, "owner@example.test")
        drainUntil { views(login.window.decorView).filterIsInstance<Button>().any { it.text == matching } }
        assertTrue(login.consent.isEmpty())
        assertNull(shadowOf(login).nextStartedActivity)
        views(login.window.decorView).filterIsInstance<Button>().single { it.text == matching }.performClick()
        val signed = requireNotNull(login.accountSessions().current())
        val links = LinkedGoogleCalendars(app, signed.scope)
        fun continueButton() = views(login.window.decorView).filterIsInstance<Button>().single { it.text == "Continuar a Hall-e" }
        drainUntil { links.emails() == listOf("owner@example.test") && continueButton().isEnabled }
        assertEquals(listOf("owner@example.test"), login.consent)
        assertEquals(listOf("owner@example.test"), login.writes)
        assertNull(shadowOf(login).nextStartedActivity)
        assertFalse(login.isFinishing)
        continueButton().performClick()
        assertTrue(login.isFinishing)
        assertEquals(listOf("/auth/email/start", "/auth/email/verify"), login.calls)
        assertEquals("fixture-owner", login.accountSessions().current()?.userId)
        ctrl.pause().stop().destroy()
    }

    @Test fun googleLoginUsesTheConfiguredServiceThenOffersSeparateCalendarConsent() {
        val intent = Intent(app, AccountCalendarActivity::class.java).putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true)
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        val login = ctrl.get()
        fun button(label: String) = views(login.window.decorView).filterIsInstance<Button>().single { it.text == label }
        waitForButton(login, "Continuar con Google").performClick()
        drainUntil { shadowOf(login).peekNextStartedActivity() != null }
        val browser = shadowOf(login).nextStartedActivity
        assertEquals(Intent.ACTION_VIEW, browser.action)
        assertEquals("accounts.google.com", browser.data?.host)
        ctrl.pause().resume()
        button("¿No volviste a Hall-e? Ingresa el código").performClick()
        val verify = ShadowAlertDialog.getLatestAlertDialog()
        views(verify.window!!.decorView).filterIsInstance<EditText>().single().setText("12345678")
        verify.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        drainUntil { views(login.window.decorView).filterIsInstance<Button>().any { it.text == "Continuar a Hall-e" } }
        assertEquals(listOf("/auth/browser/start", "/auth/browser/finish"), login.calls)
        assertEquals("fixture@gmail.test", login.accountSessions().current()?.email)
        assertNull(shadowOf(login).nextStartedActivity)
        button("Continuar a Hall-e").performClick()
        assertTrue(login.consent.isEmpty())
        assertTrue(login.writes.isEmpty())
        assertTrue(login.isFinishing)
        ctrl.pause().stop().destroy()
    }

    /** Walks a Microsoft sign-in up to the confirmation code, which the fixture then refuses. */
    private fun microsoftFinish(reason: String, status: Int = 401):
        Pair<FixtureHallELoginActivity, org.robolectric.android.controller.ActivityController<FixtureHallELoginActivity>> {
        val intent = AccountCalendarActivity.accountsIntent(app)
            .putExtra("fixtureMicrosoft", true).putExtra("fixtureFinishFailure", reason)
            .putExtra("fixtureFinishStatus", status)
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        val login = ctrl.get()
        waitForButton(login, "Continuar con Microsoft").performClick()
        drainUntil { shadowOf(login).peekNextStartedActivity() != null }
        assertEquals("login.microsoftonline.com", shadowOf(login).nextStartedActivity.data?.host)
        ctrl.pause().resume()
        waitForButton(login, "¿No volviste a Hall-e? Ingresa el código").performClick()
        val verify = ShadowAlertDialog.getLatestAlertDialog()
        views(verify.window!!.decorView).filterIsInstance<EditText>().single().setText("12345678")
        verify.getButton(AlertDialog.BUTTON_POSITIVE).performClick()
        return login to ctrl
    }

    private fun screenText(screen: android.app.Activity) =
        views(screen.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }

    @Test fun aSignInMicrosoftNeverCompletedEndsTheAttemptAndSaysSo() {
        val (login, ctrl) = microsoftFinish("microsoft_exchange_failed")
        drainUntil { screenText(login).any { "Microsoft no terminó de confirmar tu identidad" in it } }
        // The attempt is over: its code card is gone, and nothing was signed in.
        assertFalse(buttons(login).any { it.text == "¿No volviste a Hall-e? Ingresa el código" })
        assertNull(login.accountSessions().browserPending())
        assertNull(login.accountSessions().current())
        ctrl.pause().stop().destroy()
    }

    @Test fun aRefusedConsentPageIsExplainedAndAMistypedCodeIsNot() {
        val (denied, deniedCtrl) = microsoftFinish("microsoft_denied", status = 403)
        drainUntil { screenText(denied).any { "No diste permiso a Hall-e en Microsoft" in it } }
        assertNull(denied.accountSessions().browserPending())
        deniedCtrl.pause().stop().destroy()

        // A wrong code is the one failure that leaves the attempt standing, to be typed again.
        val (mistyped, ctrl) = microsoftFinish("invalid_confirmation")
        drainUntil { screenText(mistyped).any { "El código de confirmación no es correcto" in it } }
        assertNotNull(mistyped.accountSessions().browserPending())
        assertTrue(buttons(mistyped).any { it.text == "¿No volviste a Hall-e? Ingresa el código" })
        ctrl.pause().stop().destroy()
    }

    @Test fun twoGoogleAccountsCanBeAddedFromTheUnifiedManagerForOnlyThisOwner() {
        val signed = FixtureSignedInMainActivity.seed(app)
        val intent = Intent(app, AccountCalendarActivity::class.java).putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true)
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        val links = LinkedGoogleCalendars(app, signed.scope)
        val access = ctrl.get()
        val emails = listOf("team@example.test", "work@example.test")
        fun addButton() = views(access.window.decorView).filterIsInstance<Button>().single { it.text == access.getString(R.string.cal_link_add) }
        emails.forEachIndexed { i, email ->
            drainUntil { addButton().isEnabled }
            addButton().performClick()
            assertEquals(i, access.writes.size)
            val picker = shadowOf(access).nextStartedActivityForResult
            shadowOf(access).receiveResult(picker.intent, android.app.Activity.RESULT_OK,
                Intent().putExtra(android.accounts.AccountManager.KEY_ACCOUNT_TYPE, "com.google")
                    .putExtra(android.accounts.AccountManager.KEY_ACCOUNT_NAME, email))
            drainUntil { links.emails().size == i + 1 && addButton().isEnabled }
        }
        assertEquals(emails, access.writes)
        assertEquals(emails, access.consent)
        assertEquals(emails, links.roster())
        assertEquals(listOf("Primary team@example.test", "Work"), links.calendars("TEAM@example.test").map { it.name })
        val labels = views(access.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
        emails.forEach { assertTrue(it in labels) }
        assertEquals(2, labels.count { it == access.resources.getQuantityString(R.plurals.cal_link_count, 2, 2) })
        assertTrue(LinkedGoogleCalendars(app, signed.copy(userId="someone-else").scope).emails().isEmpty())
        ctrl.pause().stop().destroy()
    }

    @Test fun existingSessionWithoutEmailCanReconnectARemoteRosterEntryInTheSameAccount() {
        val signed = FixtureSignedInMainActivity.seed(app)
        assertNull(signed.email)
        val email = "from-another-phone@example.test"
        val intent = Intent(app, AccountCalendarActivity::class.java)
            .putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true)
            .putExtra("fixtureRemoteEmails", arrayOf(email))
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        val screen = ctrl.get()
        val links = LinkedGoogleCalendars(app, signed.scope)
        fun labels() = views(screen.window.decorView).filterIsInstance<TextView>().map { it.text.toString() }
        drainUntil { email in labels() && screen.getString(R.string.cal_link_reconnect_phone) in labels() }
        assertTrue(links.emails().isEmpty())
        assertTrue(screen.consent.isEmpty())
        assertTrue(screen.getString(R.string.cal_link_add) in labels())
        assertFalse("Entrar con correo" in labels() || "Usar otro correo" in labels())
        views(screen.window.decorView).filterIsInstance<Button>()
            .single { it.text == screen.getString(R.string.cal_link_reconnect) }.performClick()
        drainUntil { links.emails() == listOf(email) }
        assertEquals(signed.scope, screen.accountSessions().current()?.scope)
        assertEquals(listOf(email), screen.writes)
        assertNull(shadowOf(screen).nextStartedActivity)
        ctrl.pause().stop().destroy()
    }

    @Test fun changingHallEOwnerWhileAndroidChooserIsOpenCannotLinkTheReturnedEmail() {
        val former = FixtureSignedInMainActivity.seed(app)
        val intent = Intent(app, AccountCalendarActivity::class.java).putExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, true)
        val ctrl = Robolectric.buildActivity(FixtureHallELoginActivity::class.java, intent).setup()
        val screen = ctrl.get()
        views(screen.window.decorView).filterIsInstance<Button>().single { it.text == screen.getString(R.string.cal_link_add) }.performClick()
        val launched = shadowOf(screen).nextStartedActivityForResult
        ctrl.pause().stop()
        val next = former.copy(userId = "next-owner", token = "new-fixture-token")
        screen.accountSessions().save(next)
        shadowOf(screen).receiveResult(launched.intent, android.app.Activity.RESULT_OK,
            Intent().putExtra(android.accounts.AccountManager.KEY_ACCOUNT_TYPE, "com.google")
                .putExtra(android.accounts.AccountManager.KEY_ACCOUNT_NAME, "late@example.test"))
        ctrl.restart().start().resume()
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(screen.isFinishing)
        assertTrue(screen.consent.isEmpty())
        assertTrue(screen.writes.isEmpty())
        assertTrue(LinkedGoogleCalendars(app, former.scope).emails().isEmpty())
        assertTrue(LinkedGoogleCalendars(app, next.scope).emails().isEmpty())
        ctrl.pause().stop().destroy()
    }

    @Test fun readOnlyCalendarCanLinkOnlyAfterTheGooglePrimaryMatches() {
        val data = JSONArray()
            .put(JSONObject().put("id", "owner@example.test").put("primary", true).put("accessRole", "owner"))
            .put(JSONObject().put("id", "shared").put("summary", "Equipo").put("accessRole", "reader"))
        val calendar = GoogleEventApi(CalendarHttp { _, _, body ->
            assertNull(body)
            GoogleReply(200, JSONObject().put("items", data))
        })
        assertThrows(GoogleRejected::class.java) { calendar.readableCalendars("other@example.test", "fixture") }
        assertEquals(listOf("owner@example.test", "shared"),
            calendar.readableCalendars("owner@example.test", "fixture").map { it.id })
        assertEquals(listOf("owner@example.test"), calendar.targets("owner@example.test", "fixture").map { it.id })
    }

    @Test fun anUnverifiedSavedServerCannotConfigureRegularSignIn() {
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        sessions.lastOrigin = "https://unverified.example.test"
        assertNull(sessions.loginOrigin(""))
        assertEquals("https://packaged.example.test", sessions.loginOrigin("https://packaged.example.test"))
        val signed = FixtureSignedInMainActivity.seed(app)
        assertEquals(signed.origin, sessions.loginOrigin(""))
        assertTrue(sessions.logout(signed, false))
        assertEquals(signed.origin, sessions.loginOrigin(""))
    }

    @Test fun remoteRosterChangesClearOnlyTheRetiredOwnersLocalCalendarCache() {
        val owner = FixtureSignedInMainActivity.seed(app)
        val links = LinkedGoogleCalendars(app, owner.scope)
        val first = "one@example.test"
        val added = "two@example.test"
        val remote = "remote@example.test"
        links.link(first, listOf(LinkedCalendar(first, "One")), listOf(first, remote))
        assertEquals(listOf(first), links.emails())
        assertTrue(remote in links.roster().orEmpty())
        val cache = app.getSharedPreferences("orbita-agenda-" + owner.scope, Context.MODE_PRIVATE)
        val other = app.getSharedPreferences("orbita-agenda-" + owner.copy(userId = "other").scope, Context.MODE_PRIVATE)
        assertTrue(cache.edit().putString("events", "first account").commit())
        assertTrue(other.edit().putString("events", "other account").commit())
        links.link(added, listOf(LinkedCalendar(added, "Two")), listOf(added, remote))
        assertEquals(listOf(added), links.emails())
        assertTrue(links.calendars(first).isEmpty())
        assertTrue(cache.all.isEmpty())
        assertEquals("other account", other.getString("events", null))
    }

    @Test fun offlineOrExpiredAccessUsesOnlyThePreviouslyAuthenticatedIdentity() {
        val signed = AccountSession("https://fixture.test", "user", "token", 20)
        assertFalse(loginState(null, 10, false).signedIn)
        assertTrue(loginState(null, 10, false).json().getBoolean("needsSignIn"))
        assertEquals(signed.scope, loginState(signed, 10, false).identity?.scope)
        assertFalse(loginState(signed, 21, false).signedIn)
        assertEquals(signed.scope, loginState(signed, 21, false).identity?.scope)
        assertNull(loginState(signed, 21, true).identity)
    }

    @Test fun notesAndProjectLabelsFollowOnlyTheOwnerWhoConfirmedRecovery() {
        val original = app.getSharedPreferences("halle-local", Context.MODE_PRIVATE)
        original.edit().putString("note:meeting", "previous note").putString("project:meeting", "previous project")
            .putStringSet("projects", setOf("previous project")).commit()
        val first = LocalStore(app, "first-owner")
        val second = LocalStore(app, "other-owner")
        assertEquals("", first.noteFor("meeting"))
        assertTrue(second.projects().isEmpty())
        first.addProject("new label")
        first.saveNote("meeting", "newer note")
        first.importLegacyMetadata()
        assertEquals("newer note", first.noteFor("meeting"))
        assertEquals("previous project", first.projectFor("meeting"))
        assertEquals(listOf("new label", "previous project"), first.projects())
        assertFalse(second.canImportLegacyMetadata())
        assertThrows(IllegalStateException::class.java) { second.importLegacyMetadata() }
        assertEquals("", second.noteFor("meeting"))
        assertNull(second.projectFor("meeting"))
        assertEquals("previous note", original.getString("note:meeting", null))
    }
}
