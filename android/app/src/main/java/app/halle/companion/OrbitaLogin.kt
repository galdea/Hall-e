package app.halle.companion

import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import org.json.JSONObject

/** Reuse the authenticated local identity offline, but never use an expired credential for Google or Imba-Context writes. */
internal class OrbitaLogin(private val context: Context, private val sessions: AccountSessions) {
    private var cachedStamp: String? = null
    private var cachedIdentity: AccountSession? = null

    @Synchronized fun identity(): AccountSession? {
        val stamp = sessions.activeStamp()
        if (stamp != cachedStamp || (stamp != null && cachedIdentity == null)) {
            cachedIdentity = if (stamp == null) null else sessions.stored()
            cachedStamp = stamp
        }
        return cachedIdentity
    }

    fun state(): LoginState {
        val identity = identity()
        val online = context.getSystemService(ConnectivityManager::class.java)?.let { manager ->
            manager.getNetworkCapabilities(manager.activeNetwork)?.hasCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
        } == true
        return loginState(identity, System.currentTimeMillis(), online)
    }
}

internal data class LoginState(val identity: AccountSession?, val signedIn: Boolean) {
    fun json() = JSONObject().put("signedIn", signedIn).put("needsSignIn", identity == null)
        .apply { identity?.let { put("scope", it.scope); it.email?.let { address -> put("email", address) } } }
}

internal fun loginState(identity: AccountSession?, now: Long, online: Boolean): LoginState {
    val signedIn = identity != null && identity.expiresAt > now
    return LoginState(identity?.takeIf { signedIn || !online }, signedIn)
}
