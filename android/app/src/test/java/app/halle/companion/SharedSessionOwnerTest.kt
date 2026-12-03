package app.halle.companion

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Looper
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config

internal class FixturePairingActivity : SharedSessionActivity() {
    override fun accountSessions() = FixtureSignedInMainActivity.testSessions(this)
}

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SharedSessionOwnerTest {
    private val app get() = RuntimeEnvironment.getApplication()

    @Test fun externalPairingLinkRequiresHallELoginBeforeShowingTheWorkspace() {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse("halle://pair?fixture=inert"))
        val controller = Robolectric.buildActivity(FixturePairingActivity::class.java, intent).setup()
        val activity = controller.get()
        val signIn = shadowOf(activity).nextStartedActivityForResult
        assertEquals(AccountCalendarActivity::class.java.name, signIn.intent.component?.className)
        assertTrue(signIn.intent.getBooleanExtra(AccountCalendarActivity.EXTRA_MANAGE_ACCOUNT, false))
        shadowOf(activity).receiveResult(signIn.intent, android.app.Activity.RESULT_CANCELED, null)
        assertTrue(activity.isFinishing)
        controller.pause().stop().destroy()
    }

    @Test fun oldPairingsStayUnclaimedAndSignedInOwnersCannotUseEachOthersWorkspace() {
        val sessions = FixtureSignedInMainActivity.testSessions(app)
        val legacy = app.getSharedPreferences("shared-session-credentials", Context.MODE_PRIVATE)
        assertTrue(legacy.edit().putString("credentials", "sealed-legacy-fixture").commit())
        val first = FixtureSignedInMainActivity.seed(app)
        val oldClient = SharedSessionClient(app, sessions)
        assertTrue(oldClient.hasUnassignedPairing())
        assertFalse(oldClient.hasStoredEntry())
        val scoped = app.getSharedPreferences("shared-session-credentials-" + first.scope, Context.MODE_PRIVATE)
        assertTrue(scoped.edit().putString("credentials", "opaque-test-record").commit())
        assertTrue(oldClient.hasStoredEntry())
        val controller = Robolectric.buildActivity(FixturePairingActivity::class.java).setup()
        sessions.save(first.copy(userId = "second-owner", token = "different-test-token"))
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(controller.get().isFinishing)
        assertFalse(oldClient.hasStoredEntry())
        assertThrows(IllegalStateException::class.java) { oldClient.state() }
        assertFalse(SharedSessionClient(app, sessions).hasStoredEntry())
        sessions.save(first)
        assertTrue(SharedSessionClient(app, sessions).hasStoredEntry())
        assertEquals("sealed-legacy-fixture", legacy.getString("credentials", null))
        controller.pause().stop().destroy()
    }
}
