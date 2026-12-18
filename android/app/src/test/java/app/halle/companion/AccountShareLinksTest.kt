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
    private val links = AccountShareLinks(storage)
    private val meeting = UUID.randomUUID().toString()
    private val recording = UUID.randomUUID().toString()
    private val token = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"
    private val url = "$origin/s/$token"

    private class Call(val path: String, val method: String, val body: JSONObject?)

    private fun service(reply: (Call) -> JSONObject): Pair<MutableList<Call>, (String, String, JSONObject?, ByteArray?) -> JSONObject> {
        val calls = mutableListOf<Call>()
        return calls to { path, method, body, _ ->
            Call(path, method, body).also { calls += it }.let(reply)
        }
    }

    @Test fun creatingTheLinkSendsTheExpiryAndTheZoneAndKeepsWhatCameBack() {
        val (calls, request) = service { JSONObject().put("shareId", "sh_1").put("url", url).put("expiresAt", 1_799_000_000_000L) }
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

    @Test fun aUrlThatIsNotAShapedSharePageIsRefusedAndNothingIsKept() {
        for (bad in listOf("http://account.invalid/s/$token", "$origin/account/v1/meetings", "$origin/s/",
                "https://user@account.invalid/s/$token", "$origin/s/${token.drop(1)}", "$origin/s/$token/more",
                "$origin/s/$token?x=1", "$origin/s/$token#x", "$origin/s/not a token", "not a url", "")) {
            val (_, request) = service { JSONObject().put("shareId", "sh_1").put("url", bad) }
            assertThrows(bad, IOException::class.java) { links.create(meeting, recording, "UTC", request = request) }
            assertNull(bad, links.link(meeting, recording))
        }
        // The page is served from the operator's public origin, which may be another name than the
        // one the app calls: the shape is what is checked, not the host.
        val elsewhere = "https://notas.example/s/$token"
        val (_, other) = service { JSONObject().put("shareId", "sh_1").put("url", elsewhere) }
        assertEquals(elsewhere, links.create(meeting, recording, "UTC", request = other).getString("url"))
    }

    @Test fun theExpiryIsKeptAsTheEpochMillisecondsTheServiceSends() {
        val (_, request) = service { JSONObject().put("shareId", "sh_1").put("url", url).put("expiresAt", 1_799_000_000_000L) }
        assertEquals(1_799_000_000_000L, links.create(meeting, recording, "UTC", request = request).getLong("expiresAt"))
        val (_, none) = service { JSONObject().put("shareId", "sh_1").put("url", url) }
        assertFalse(links.create(meeting, recording, "UTC", request = none).has("expiresAt"))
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

    @Test fun resolvePlanReusesActiveLocalAndDetectsRemoteLinksWithoutDuplicating() {
        val now = 1_799_000_000_000L
        // 1. Expired local copy is dropped and falls back to remote check.
        val (_, createExpired) = service { JSONObject().put("shareId", "sh_old").put("url", url).put("expiresAt", now - 1_000L) }
        links.create(meeting, recording, "UTC", request = createExpired)
        assertNull(links.activeLink(meeting, recording, now))

        // 2. Active remote share (ignoring revoked and expired entries) triggers ReplaceRemote instead of duplicating.
        val remoteCalls = mutableListOf<Call>()
        val plan = links.resolvePlan(meeting, recording, now) { path, method, body, _ ->
            remoteCalls += Call(path, method, body)
            JSONObject().put("shares", org.json.JSONArray()
                .put(JSONObject().put("shareId", "sh_revoked").put("revokedAt", now - 10).put("expiresAt", now + 10_000))
                .put(JSONObject().put("shareId", "sh_expired").put("revokedAt", JSONObject.NULL).put("expiresAt", now - 10))
                .put(JSONObject().put("shareId", "sh_live").put("revokedAt", JSONObject.NULL).put("expiresAt", now + 60_000)))
        }
        assertEquals(1, remoteCalls.size)
        assertEquals("GET", remoteCalls[0].method)
        assertEquals(ShareLinkPlan.ReplaceRemote(listOf("sh_live")), plan)

        // 3. replaceRemoteAndCreate revokes remote share (even if 404) and creates one new share link, which resolvePlan then reuses locally.
        val replaceCalls = mutableListOf<Call>()
        val created = links.replaceRemoteAndCreate(meeting, recording, "America/Santiago", listOf("sh_live", "sh_gone")) { path, method, body, _ ->
            replaceCalls += Call(path, method, body)
            when {
                method == "DELETE" && path.endsWith("/sh_gone") -> throw AccountHttpError(404, "gone")
                method == "DELETE" -> JSONObject()
                method == "POST" -> JSONObject().put("shareId", "sh_new").put("url", url).put("expiresAt", now + 86_400_000L)
                else -> error("unexpected $method $path")
            }
        }
        assertEquals(3, replaceCalls.size)
        assertEquals("DELETE", replaceCalls[0].method)
        assertEquals("DELETE", replaceCalls[1].method)
        assertEquals("POST", replaceCalls[2].method)
        assertEquals(url, created.getString("url"))

        val reuseCalls = mutableListOf<Call>()
        val reused = links.resolvePlan(meeting, recording, now) { path, method, body, _ ->
            reuseCalls += Call(path, method, body)
            JSONObject()
        }
        assertEquals(ShareLinkPlan.Reuse(url), reused)
        assertTrue("Reusing active local link must not hit network", reuseCalls.isEmpty())
    }

    @Test fun encryptedShareLinksNeverStorePlaintextTokenAndSurvivePurgeRevoked() {
        val sealedStorage = MemoryCalendarStorage()
        val encryptedLinks = AccountShareLinks(
            sealedStorage,
            encrypt = { bytes -> java.util.Base64.getEncoder().encodeToString(bytes.reversedArray()) },
            decrypt = { encoded -> java.util.Base64.getDecoder().decode(encoded).reversedArray() },
        )
        val (_, request) = service { JSONObject().put("shareId", "sh_enc").put("url", url) }
        encryptedLinks.create(meeting, recording, "UTC", request = request)

        val storedKey = sealedStorage.keys("share-").single()
        val rawStored = sealedStorage.getString(storedKey)!!
        assertTrue(rawStored.startsWith("v1:"))
        assertFalse("Raw share token must not appear in storage", rawStored.contains(token))
        assertEquals(url, encryptedLinks.link(meeting, recording)!!.getString("url"))
        assertEquals(1, encryptedLinks.purgeRevoked(revokedShareTokens = listOf("sh_enc")))
        assertNull(encryptedLinks.link(meeting, recording))
    }
}
