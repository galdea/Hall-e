package app.halle.companion

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Test
import java.io.File
import java.io.IOException
import java.util.UUID

class AccountProjectRegistryTest {
    private val version = "1234567890abcdef1234567890abcdef"
    private fun row(id: UUID, name: String?, rev: Int, archived: Boolean = false, deleted: Boolean = false) =
        JSONObject().put("id", id.toString()).put("name", name ?: JSONObject.NULL).put("revision", rev)
            .put("archived", archived).put("deleted", deleted)
    private fun list(vararg rows: JSONObject) = JSONObject().put("version", version).put("projects", JSONArray(rows.toList()))

    @Test fun firstSaveInvitesOnlyConfirmedNewIdAndRetriesOnlyIncompleteRecipients() {
        val registry = AccountProjectRegistry(MemoryCalendarStorage())
        val id = registry.createDistinct("Synthetic")
        val other = registry.createDistinct("Unrelated pending")
        assertThrows(IllegalStateException::class.java) { registry.createDistinct("synthetic") }
        val pending = mutableSetOf("one@example.test", "two@example.test", "three@example.test")
        val uncertain = mutableSetOf<String>()
        val posted = mutableListOf<String>()
        val grants = mutableMapOf<String, String>()
        var failSecond = true
        var ready = false
        var projectRevision = 1
        var approvedRevision = 0
        val request = { path: String, method: String, body: JSONObject?, _: ByteArray? ->
            when {
                path == "/auth/session" -> JSONObject().put("features", JSONObject().put("sharedProjects", true)
                    .put("projectSync", true).put("idempotentInvitations", true))
                path == "/projects/$id" && method == "PUT" -> { ready = true; JSONObject().put("project", row(id, "Synthetic", 1)) }
                path == "/projects" -> list(row(id, "Synthetic", projectRevision))
                path.endsWith("/memberships") -> JSONObject().put("ownerUserId", "owner").put("role", "owner").put("memberships", JSONArray())
                path.endsWith("/invitations") -> {
                    assertTrue(ready)
                    val email = requireNotNull(body).getString("targetEmail")
                    val grant = grants.getOrPut(email) { UUID.randomUUID().toString() }
                    if (email == "two@example.test" && failSecond) throw IOException("lost reply")
                    posted += email
                    JSONObject().put("ok", true).put("projectId", id.toString()).put("ownerUserId", "owner")
                        .put("targetEmail", email).put("role", "member").put("historicalScope", "from_join")
                        .put("invitationId", grant).put("token", "synthetic")
                        .put("expiresAt", System.currentTimeMillis() + 60_000)
                }
                else -> error("Unexpected request: $method $path")
            }
        }
        val batch = ProjectFirstInvitations(registry, "owner", request, { pending.toSet() },
            { pending.remove(it); uncertain.remove(it) }, { approvedRevision }, { approvedRevision = it },
            { uncertain.toSet() }, { uncertain.add(it) })
        batch.run(id, "Synthetic")
        assertEquals(setOf("two@example.test"), pending)
        assertEquals(setOf("two@example.test"), uncertain)
        // Simulate revocation after the response was lost. A retry must not create a new grant.
        assertNotNull(grants.remove("two@example.test"))
        pending.add("z@example.test")
        projectRevision = 2
        assertThrows(IllegalStateException::class.java) { batch.run(id, "Synthetic") }
        assertEquals(setOf("two@example.test", "z@example.test"), pending)
        projectRevision = 1
        failSecond = false
        batch.run(id, "Synthetic")
        assertEquals(setOf("two@example.test"), pending)
        assertEquals(listOf("one@example.test", "three@example.test", "z@example.test"), posted)
        assertEquals(3, grants.size)
        assertFalse(grants.containsKey("two@example.test"))
        assertTrue(registry.summary().objects().single { it.getString("id") == other.toString() }.optBoolean("pending"))
    }

    @Test fun firstSaveRejectsOldCapabilitiesAndDuplicateNameAdoptionBeforeInviting() {
        val registry = AccountProjectRegistry(MemoryCalendarStorage())
        val id = registry.createDistinct("Synthetic")
        var invitations = 0
        val pending = setOf("person@example.test")
        val old = ProjectFirstInvitations(registry, "owner", { _, _, _, _ ->
            JSONObject().put("features", JSONObject().put("sharedProjects", true).put("projectSync", true))
        }, { pending }, { invitations++ }, { 0 }, {}, { emptySet() }, {})
        assertThrows(IllegalStateException::class.java) { old.run(id, "Synthetic") }
        val conflict = ProjectFirstInvitations(registry, "owner", { path, _, _, _ ->
            if (path == "/auth/session") JSONObject().put("features", JSONObject().put("sharedProjects", true)
                .put("projectSync", true).put("idempotentInvitations", true))
            else throw AccountHttpError(409, "name_taken", row(UUID.randomUUID(), "Synthetic", 1))
        }, { pending }, { invitations++ }, { 0 }, {}, { emptySet() }, {})
        assertThrows(AccountHttpError::class.java) { conflict.run(id, "Synthetic") }
        assertEquals(0, invitations)
        val existing = row(UUID.randomUUID(), "Synthetic", 1)
        registry.sync { _, method, body, _ ->
            if (method == "PUT") {
                assertFalse(requireNotNull(body).has("strictCreate"))
                throw AccountHttpError(409, "name_taken", existing)
            }
            list(existing)
        }
        val strict = registry.summary().objects().single { it.getString("id") == id.toString() }
        assertEquals("name_taken", strict.getString("problem"))
        assertTrue(strict.optBoolean("pending"))
    }

    @Test fun createOfflineThenAdoptTheMacIdAndKeepAccountsAndCursorsSeparate() {
        val phone = MemoryCalendarStorage()
        phone.commit(mapOf("version" to version))
        val registry = AccountProjectRegistry(phone)
        val id = registry.create(" Órbita ")
        assertEquals(id, registry.create("ORBITA"))
        assertEquals("Órbita", registry.summary().getJSONObject(0).getString("name"))
        assertEquals(0, AccountProjectRegistry(MemoryCalendarStorage()).summary().length())
        val mac = row(UUID.randomUUID(), "Orbita", 2)
        val calls = mutableListOf<String>()
        AccountProjectRegistry(phone).sync { path, method, body, _ ->
            calls += "$method $path"
            if (method == "PUT") {
                assertEquals(0, body!!.getInt("baseRevision"))
                assertEquals("Órbita", body.getString("name"))
                throw AccountHttpError(409, "name_taken", mac)
            }
            list(mac)
        }
        assertEquals(listOf("PUT /projects/$id", "GET /projects"), calls)
        assertEquals(mac.getString("id"), registry.summary().getJSONObject(0).getString("id"))
        assertFalse(registry.summary().getJSONObject(0).getBoolean("pending"))
        registry.sync { path, _, _, _ ->
            assertEquals("/projects?since=$version", path)
            JSONObject().put("version", version).put("unchanged", true)
        }
    }

    @Test fun lostRenameAcknowledgementReplaysOriginalRevisionAndNeverOverwritesAnotherEdit() {
        val storage = MemoryCalendarStorage()
        val registry = AccountProjectRegistry(storage)
        val id = UUID.randomUUID()
        registry.sync { _, _, _, _ -> list(row(id, "Before", 1)) }
        registry.edit(id, 1, name = "Phone edit")
        assertThrows(IOException::class.java) {
            registry.sync { _, method, body, _ ->
                assertEquals("PUT", method)
                assertEquals(1, body!!.getInt("baseRevision"))
                assertFalse(body.has("previousName"))
                throw IOException("lost reply")
            }
        }
        val canonical = row(id, "Phone edit", 2)
        AccountProjectRegistry(storage).sync { _, method, body, _ ->
            if (method == "PUT") {
                assertEquals(1, body!!.getInt("baseRevision"))
                throw AccountHttpError(409, "revision_conflict", canonical)
            }
            list(canonical)
        }
        assertFalse(registry.summary().getJSONObject(0).getBoolean("pending"))

        val other = row(id, "Another Mac edit", 3)
        registry.edit(id, 2, name = "New phone spelling")
        registry.sync { _, method, _, _ ->
            if (method == "PUT") throw AccountHttpError(409, "revision_conflict", other)
            list(other)
        }
        val conflict = registry.summary().getJSONObject(0)
        assertEquals("revision_conflict", conflict.getString("problem"))
        assertEquals("Another Mac edit", conflict.getString("name"))
        registry.sync { _, method, _, _ -> assertEquals("GET", method); list(other) }
        registry.discardConflict(id)
        assertFalse(registry.summary().getJSONObject(0).getBoolean("pending"))
        assertThrows(IllegalStateException::class.java) { registry.edit(id, 2, name = "stale edit") }
    }

    @Test fun archiveKeepsLinkedMeetingsAndAnInUseProjectCannotBeDeleted() {
        val registry = AccountProjectRegistry(MemoryCalendarStorage())
        val id = UUID.randomUUID()
        registry.sync { _, _, _, _ -> list(row(id, "Work", 1)) }
        registry.edit(id, 1, archived = true)
        val archived = row(id, "Work", 2, archived = true)
        registry.sync { _, method, body, _ ->
            if (method == "PUT") {
                assertTrue(body!!.getBoolean("archived")); assertFalse(body.has("deleted"))
                JSONObject().put("project", archived)
            } else list(archived)
        }
        val legacy = listOf(AccountProject(id, "Old meeting label"))
        assertTrue(registry.selectable(legacy).isEmpty())
        registry.edit(id, 2, delete = true)
        registry.sync { _, method, _, _ ->
            if (method == "PUT") throw AccountHttpError(409, "project_in_use", meetings = 1)
            list(archived)
        }
        assertEquals(1, registry.summary().getJSONObject(0).getInt("meetings"))
        registry.discardConflict(id)
        registry.edit(id, 2, delete = true)
        val tombstone = row(id, null, 3, deleted = true)
        registry.sync { _, method, body, _ ->
            if (method == "PUT") {
                assertTrue(body!!.getBoolean("deleted")); JSONObject().put("project", tombstone)
            } else list(tombstone)
        }
        assertEquals(0, registry.summary().length())
        assertTrue(registry.selectable(legacy).isEmpty())
    }

    @Test fun creatingAgainstAnArchivedNameRequiresAnExplicitDecision() {
        val registry = AccountProjectRegistry(MemoryCalendarStorage())
        val pending = registry.create("Trabajo")
        val archived = row(UUID.randomUUID(), "Trabajo", 4, archived = true)
        registry.sync { _, method, _, _ ->
            if (method == "PUT") throw AccountHttpError(409, "name_taken", archived)
            list(archived)
        }
        assertTrue(registry.selectable(emptyList()).isEmpty())
        val rows = registry.summary().objects()
        assertEquals("archived_project", rows.single { it.getString("id") == pending.toString() }.getString("problem"))
        assertTrue(rows.single { it.getString("id") == archived.getString("id") }.getBoolean("archived"))
    }

    @Test fun aMissingDeleteReceiptNeedsAFullListBeforeTheQueueCanClear() {
        val registry = AccountProjectRegistry(MemoryCalendarStorage())
        val id = UUID.randomUUID()
        registry.sync { _, _, _, _ -> list(row(id, "Old", 3)) }
        registry.edit(id, 3, delete = true)
        assertThrows(IOException::class.java) {
            registry.sync { _, method, _, _ ->
                if (method == "PUT") throw AccountHttpError(404, "not_found")
                throw IOException("lost project listing")
            }
        }
        assertEquals("not_found", registry.summary().getJSONObject(0).getString("problem"))
        registry.sync { path, method, _, _ -> assertEquals("GET", method); assertEquals("/projects", path); list() }
        assertEquals(0, registry.summary().length())
    }

    @Test fun pendingCreateMatchesTheSharedUnicodeProjectNameVectors() {
        val file = listOf(File("../../docs/project-name-vectors.json"), File("../docs/project-name-vectors.json"),
            File("docs/project-name-vectors.json")).first { it.isFile }
        for (v in JSONObject(file.readText()).getJSONArray("vectors").objects()) {
            assertEquals(v.getString("name"), v.getString("key"), AccountProjectRegistry.nameKey(v.getString("name")))
        }
        assertThrows(IllegalArgumentException::class.java) { AccountProjectRegistry.validName("\u0301") }
        val change = JSONObject().put("project", AccountProject(UUID.randomUUID(), "Órbita").json())
        val received = JSONObject().put("project", AccountProject(UUID.randomUUID(), "ORBITA").json())
        assertFalse(projectSelectionAccepted(change, received))
        assertTrue(projectSelectionAccepted(change, received, allowNameAdoption = true))
    }
}
