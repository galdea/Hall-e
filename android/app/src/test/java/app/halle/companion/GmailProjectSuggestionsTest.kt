package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class GmailProjectSuggestionsTest {
    private fun message(subject: String) = JSONObject().put("payload", JSONObject().put("headers", JSONArray()
        .put(JSONObject().put("name", "Subject").put("value", subject))
        .put(JSONObject().put("name", "From").put("value", "Owner <owner@example.com>"))
        .put(JSONObject().put("name", "To").put("value", "Ana <ANA@example.com>, Bob <bob@example.org>"))
        .put(JSONObject().put("name", "Bcc").put("value", "hidden@example.org"))))

    @Test fun matchesSubjectAndExcludesOwnerAndBcc() {
        assertEquals(mapOf("ana@example.com" to false, "bob@example.org" to false), GmailMetadataPeople.fromMessage(
            message("Proyecto Águila weekly"), GmailMetadataPeople.terms("Aguila"), "owner@example.com"))
    }
    @Test fun requiresAllProjectTermsAndDistinguishesSender() {
        val email = JSONObject().put("payload", JSONObject().put("headers", JSONArray()
            .put(JSONObject().put("name", "subject").put("value", "Riela research"))
            .put(JSONObject().put("name", "from").put("value", "a@example.com"))
            .put(JSONObject().put("name", "cc").put("value", "b@example.com"))))
        assertEquals(mapOf("a@example.com" to true, "b@example.com" to false),
            GmailMetadataPeople.fromMessage(email, GmailMetadataPeople.terms("Riela research"), "me@example.com"))
        assertTrue(GmailMetadataPeople.fromMessage(email, GmailMetadataPeople.terms("Riela planning"), "me@example.com").isEmpty())
    }
    @Test fun unrelatedOrEmptyProjectReturnsNoPeople() {
        assertTrue(GmailMetadataPeople.fromMessage(message("Other subject"), GmailMetadataPeople.terms("Aguila"), "owner@example.com").isEmpty())
        assertTrue(GmailMetadataPeople.fromMessage(message("Anything"), GmailMetadataPeople.terms("a"), "owner@example.com").isEmpty())
    }
}
