package app.halle.companion

import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.IOException
import java.util.UUID

/** The public link for one transcript: what is sent, what is kept, and what is refused. */
class AccountShareLinksTest {
    private val origin = "https://account.invalid"
    private val storage = MemoryCalendarStorage()
    private val links = AccountShareLinks(storage, origin)
    private val meeting = UUID.randomUUID().toString()
    private val recording = UUID.randomUUID().toString()
    private val url = "$origin/s/0123456789abcdef"

    private class Call(val path: String, val method: String, val body: JSONObject?)

    private fun service(reply: (Call) -> JSONObject): Pair<MutableList<Call>, (String, String, JSONObject?, ByteArray?) -> JSONObject> {
        val calls = mutableListOf<Call>()
        return calls to { path, method, body, _ ->
            Call(path, method, body).also { calls += it }.let(reply)
        }
    }

    @Test fun creatingTheLinkSendsTheExpiryAndTheZoneAndKeepsWhatCameBack() {
        val (calls, request) = service { JSONObject().put("shareId", "sh_1").put("url", url).put("expiresAt", "2027-01-03T10:00:00Z") }
        val stored = links.create(meeting, recording, "America/Santiago", request = request)
        assertEquals(1, calls.size)
        assertEquals("/meetings/$meeting/recordings/$recording/shares", calls[0].path)
        assertEquals("POST", calls[0].method)
        assertEquals(30, calls[0].body?.getInt("expiresInDays"))
        assertEquals("America/Santiago", calls[0].body?.getString("timeZone"))
        assertEquals(url, stored.getString("url"))
        // The service shows the URL once; the phone keeps it so it can be copied again.
        assertEquals(stored.toString(), links.link(meeting, recording)!!.toString())
        assertNull(links.link(meeting, UUID.randomUUID().toString()))
    }

    @Test fun aUrlThatIsNotThisServicesPublicPageIsRefusedAndNothingIsKept() {
        for (bad in listOf("https://evil.example/s/abc", "http://account.invalid/s/abc", "$origin/account/v1/meetings",
                "$origin/s/", "https://user@account.invalid/s/abc", "https://account.invalid:8443/s/abc", "not a url")) {
            val (_, request) = service { JSONObject().put("shareId", "sh_1").put("url", bad) }
            assertThrows(bad, IOException::class.java) { links.create(meeting, recording, "UTC", request = request) }
            assertNull(bad, links.link(meeting, recording))
        }
        // A port written out is the same service, not another one.
        val (_, explicit) = service { JSONObject().put("shareId", "sh_1").put("url", "https://account.invalid:443/s/abc") }
        assertEquals("https://account.invalid:443/s/abc",
            links.create(meeting, recording, "UTC", request = explicit).getString("url"))
    }

    @Test fun aReplyWithoutAUsableIdentifierIsRefused() {
        for (bad in listOf(JSONObject().put("url", url), JSONObject().put("url", url).put("shareId", ""),
                JSONObject().put("url", url).put("shareId", "../../meetings"))) {
            val (_, request) = service { bad }
            assertThrows(bad.toString(), IOException::class.java) { links.create(meeting, recording, "UTC", request = request) }
            assertNull(links.link(meeting, recording))
        }
    }

    @Test fun revokingDeletesTheShareAndForgetsTheLocalCopy() {
        val (_, create) = service { JSONObject().put("shareId", "sh_1").put("url", url) }
        links.create(meeting, recording, "UTC", request = create)
        val (calls, request) = service { JSONObject() }
        assertTrue(links.revoke(meeting, recording, request))
        assertEquals("/meetings/$meeting/recordings/$recording/shares/sh_1", calls.single().path)
        assertEquals("DELETE", calls.single().method)
        assertNull(links.link(meeting, recording))
        // Nothing to revoke is not an error, and sends nothing.
        val (none, second) = service { JSONObject() }
        assertFalse(links.revoke(meeting, recording, second))
        assertTrue(none.isEmpty())
    }

    @Test fun aLinkTheServiceNoLongerHoldsIsOffHereToo() {
        for (status in listOf(404, 410)) {
            val (_, create) = service { JSONObject().put("shareId", "sh_1").put("url", url) }
            links.create(meeting, recording, "UTC", request = create)
            assertTrue(links.revoke(meeting, recording) { _, _, _, _ -> throw AccountHttpError(status, "gone") })
            assertNull(links.link(meeting, recording))
        }
    }

    @Test fun aRefusalTheServiceWillNotRepeatKeepsTheLocalCopyForAnotherTry() {
        val (_, create) = service { JSONObject().put("shareId", "sh_1").put("url", url) }
        val stored = links.create(meeting, recording, "UTC", request = create)
        assertThrows(AccountHttpError::class.java) {
            links.revoke(meeting, recording) { _, _, _, _ -> throw AccountHttpError(503, null) }
        }
        assertEquals(stored.toString(), links.link(meeting, recording)!!.toString())
    }

    @Test fun onlyAnExpiryTheContractAllowsIsSent() {
        val (_, request) = service { JSONObject().put("shareId", "sh_1").put("url", url) }
        for (days in listOf(0, -1, 366)) {
            assertThrows(days.toString(), IllegalArgumentException::class.java) {
                links.create(meeting, recording, "UTC", days, request)
            }
        }
        links.create(meeting, recording, "UTC", 1, request)
    }

    @Test fun onlyRealIdentifiersReachAPath() {
        assertThrows(IllegalArgumentException::class.java) { sharesPath(meeting, "../audio") }
        assertThrows(IllegalArgumentException::class.java) { sharesPath("not-a-uuid", recording) }
        assertEquals("/meetings/$meeting/recordings/$recording/shares", sharesPath(meeting, recording))
    }

    @Test fun theFeatureFlagsSurviveTheCapabilityCacheRoundTrip() {
        val all = AccountFeatures.from(JSONObject().put("features", JSONObject()
            .put("shareLinks", true).put("meetingPhotos", true).put("lazyTranscripts", true)))
        assertTrue(all.shareLinks && all.meetingPhotos)
        assertEquals(all, AccountFeatures.from(JSONObject().put("features", all.json())))
        val none = AccountFeatures.from(JSONObject().put("features", JSONObject()))
        assertFalse(none.shareLinks || none.meetingPhotos)
        assertEquals(none, AccountFeatures.from(JSONObject().put("features", none.json())))
    }
}
