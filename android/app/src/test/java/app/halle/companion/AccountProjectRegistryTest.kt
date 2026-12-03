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
