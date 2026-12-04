package app.halle.companion

import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.net.ConnectException
import java.net.NoRouteToHostException
import java.net.SocketTimeoutException
import java.net.UnknownHostException
import javax.net.ssl.SSLHandshakeException

/** Which failures are the phone's connection, and which are only the service being out of reach. */
class OfflineFailureTest {
    @Test fun theOnesThatReallyMeanNoConnection() {
        for (error in listOf(UnknownHostException("account.invalid"), ConnectException("refused"),
                SocketTimeoutException("timeout"), NoRouteToHostException("no route"))) {
            assertTrue(error.toString(), isOfflineFailure(error))
        }
        // The cause is what the transport usually wraps, so it counts too.
        assertTrue(isOfflineFailure(IOException("sync failed", UnknownHostException("account.invalid"))))
    }

    @Test fun everythingElseIsTheServiceOrTheConnectionInBetween() {
        for (error in listOf(SSLHandshakeException("bad certificate"), IOException("Unexpected transcript media type"),
                AccountHttpError(500, null), IllegalStateException("Phone storage is unavailable"))) {
            assertFalse(error.toString(), isOfflineFailure(error))
        }
        assertFalse(isOfflineFailure(null))
    }

    @Test fun aCauseThatPointsAtItselfDoesNotLoop() {
        val looping = object : IOException("looping") {
            override val cause: Throwable get() = this
        }
        assertFalse(isOfflineFailure(looping))
    }
}
