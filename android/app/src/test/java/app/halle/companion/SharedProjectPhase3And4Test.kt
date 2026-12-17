package app.halle.companion

import android.app.Activity
import android.os.Looper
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
import org.robolectric.annotation.LooperMode
import java.io.File
import java.time.Instant
import java.util.ArrayDeque
import java.util.UUID
import java.util.concurrent.Executor

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
@LooperMode(LooperMode.Mode.PAUSED)
class SharedProjectPhase3And4Test {
    @Test fun teamActionsUseTheCurrentRoleAndRetainPendingInvitations() {
        val envelope = JSONObject().put("projectId", "p").put("ownerUserId", "o")
            .put("historicalScope", "from_join").put("pendingInvitationEmails", JSONArray().put("guest@example.test"))
        fun model(role: String) = SharedProjectMembershipsResponse.fromJson(envelope.put("role", role))
        assertFalse(model("guest").canContribute)
        assertFalse(model("unknown").canContribute)
        assertTrue(model("member").canContribute)
        assertFalse(model("admin").canInvite)
        assertTrue(model("owner").canInvite)
        envelope.put("historicalScope", "full_project")
        val admin = model("admin")
        assertTrue(admin.canInvite)
        assertEquals(listOf("guest@example.test"), SharedProjectMembershipsResponse.fromJson(admin.toJson()).pendingInvitationEmails)
    }

    private val app get() = RuntimeEnvironment.getApplication()

    private fun session(userId: String = "member-user") =
        AccountSession("https://account.example.test", userId, "tok-$userId", System.currentTimeMillis() + 3_600_000L, "$userId@example.test")

    @Test fun invitedMemberCanReviewAcceptAndReadOnlyTheSharedMeetingRoutes() {
        val account = session("pilot-member")
        val calendar = AccountCalendar(app, account)
        val calls = mutableListOf<Triple<String, String, JSONObject?>>()
        val repo = SharedProjectRepository(calendar) { path, method, body, _ ->
            calls += Triple(path, method, body)
            when {
                path == "/context/invitations/pending" -> JSONObject().put("invitations", JSONArray().put(
                    JSONObject().put("invitationId", "invite-1").put("projectId", "project-1")
                        .put("projectName", "Imba").put("ownerUserId", "owner-1")
                        .put("inviterName", "Gabriel").put("role", "member").put("sharesMeetings", true)
                ))
                path == "/context/invitations/accept" -> JSONObject().put("status", "active")
                path == "/context/memberships/mine" -> JSONObject().put("memberships", JSONArray().put(
                    JSONObject().put("projectId", "project-1").put("projectName", "Imba")
                        .put("ownerUserId", "owner-1").put("sharedByName", "Gabriel").put("status", "active").put("role", "member")
                ))
                path.endsWith("/meetings/shared?ownerUserId=owner-1") -> JSONObject().put("meetings", JSONArray().put(
                    JSONObject().put("meetingId", "meeting-1").put("title", "Plan piloto").put("startAt", "2026-12-12T12:00:00Z")
                ))
                path.endsWith("/meetings/shared/meeting-1?ownerUserId=owner-1") -> JSONObject().put("meeting",
                    JSONObject().put("meetingId", "meeting-1").put("title", "Plan piloto").put("transcriptText", "Transcripción autorizada."))
                else -> error("Unexpected shared-project route: $path")
            }
        }
        val invitation = repo.pendingInvitations().single()
        assertEquals("Imba · Gabriel", invitation.displayTitle)
        assertTrue(invitation.sharesMeetings)
        assertEquals("active", repo.acceptPendingInvitation(invitation.invitationId).getString("status"))
        val membership = repo.membershipsOfMine().single()
        assertEquals("owner-1", membership.ownerUserId)
        val meeting = repo.sharedMeetings(membership.projectId, membership.ownerUserId).single()
        assertEquals("Plan piloto", meeting.displayTitle)
        assertEquals("Transcripción autorizada.", repo.sharedMeeting(membership.projectId, membership.ownerUserId, meeting.meetingId).transcriptText)
        assertEquals("/context/invitations/accept", calls[1].first)
        assertEquals("POST", calls[1].second)
        assertEquals("invite-1", calls[1].third?.getString("invitationId"))
        assertTrue(calls.drop(2).all { it.second == "GET" })
    }

    @Test
    fun sharedProjectsFlagIsOffByDefaultAndLocalPreviewToggleControlsActivation() {
        assertFalse(AccountFeatures.NONE.sharedProjects)
        val fromEmpty = AccountFeatures.from(JSONObject().put("features", JSONObject().put("projectSync", true)))
        assertFalse(fromEmpty.sharedProjects)
        assertEquals(fromEmpty, AccountFeatures.from(JSONObject().put("features", fromEmpty.json())))

        val fromServerOn = AccountFeatures.from(JSONObject().put("features", JSONObject().put("sharedProjects", true)))
        assertTrue(fromServerOn.sharedProjects)
        assertEquals(fromServerOn, AccountFeatures.from(JSONObject().put("features", fromServerOn.json())))

        val owner = session("toggle-user")
        val localStore = LocalStore(app, owner.scope)
        assertFalse("Local preview must default to false", localStore.localSharedProjectsPreview)
        assertFalse("Effective flag must be OFF by default", fromEmpty.isSharedProjectsActive(localStore.localSharedProjectsPreview))

        localStore.localSharedProjectsPreview = true
        assertTrue(localStore.localSharedProjectsPreview)
        assertTrue(fromEmpty.isSharedProjectsActive(localStore.localSharedProjectsPreview))

        // Re-reading from a fresh LocalStore instance persists the local toggle.
        assertTrue(LocalStore(app, owner.scope).localSharedProjectsPreview)

        localStore.localSharedProjectsPreview = false
        assertFalse(LocalStore(app, owner.scope).localSharedProjectsPreview)
        assertFalse(fromEmpty.isSharedProjectsActive(LocalStore(app, owner.scope).localSharedProjectsPreview))
    }

    @Test
    fun membershipRevoked403PurgesThirdPartyCachesShareTokensAndRegistryWhilePreservingMobileMeetingStore() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val sessions = AccountSessions(activity, { it.toByteArray() }, { String(it) })
        val member = session("member-42")
        sessions.save(member)

        val cal = AccountCalendar(activity, member)
        val localStore = LocalStore(activity, member.scope)
        val personalStore = MobileMeetingStore(activity, personalOwnerScope = member.scope)
        val accountMediaStore = MobileMeetingStore(activity, accountScope = member.scope)

        // Create own local recording in MobileMeetingStore with real audio file on disk.
        val ownDraft = personalStore.createDraft("Mi grabación local", adHoc = true)
        val ownPartial = requireNotNull(personalStore.claimRecording(ownDraft.id))
        assertTrue(personalStore.markRecordingStarted(ownDraft.id))
        ownPartial.writeBytes(byteArrayOf(1, 2, 3, 4, 5))
        assertTrue(personalStore.completeRecording(ownDraft.id, ownPartial, 6_000L))
        val ownAudioFile = requireNotNull(personalStore.completedAudio(ownDraft.id))
        assertTrue(ownAudioFile.isFile)

        // Create an account-scoped MobileMeetingStore recording too.
        val ownLinkedDraft = accountMediaStore.createDraft("Mi nota vinculada")
        val ownLinkedPartial = requireNotNull(accountMediaStore.claimRecording(ownLinkedDraft.id))
        assertTrue(accountMediaStore.markRecordingStarted(ownLinkedDraft.id))
        ownLinkedPartial.writeBytes(byteArrayOf(9, 8, 7))
        assertTrue(accountMediaStore.completeRecording(ownLinkedDraft.id, ownLinkedPartial, 4_000L))

        val revokedProjectId = UUID.randomUUID().toString()
        val keptProjectId = UUID.randomUUID().toString()
        val thirdPartyMeetingId = UUID.randomUUID().toString()
        val ownMeetingId = personalMeetingID(ownDraft.id)
        val ownCalendarMeetingId = UUID.randomUUID().toString()
        val ownCalendarRecordingId = UUID.randomUUID().toString()
        val unknownOwnerMeetingId = UUID.randomUUID().toString()
        val thirdPartyRecId = UUID.randomUUID().toString()
        val keptShareMeetingId = UUID.randomUUID().toString()
        val keptRecId = UUID.randomUUID().toString()

        // Seed AccountProjectRegistry with both projects.
        val registryRows = JSONArray()
            .put(JSONObject().put("id", revokedProjectId).put("name", "Proyecto Compartido").put("revision", 2).put("archived", false).put("deleted", false))
            .put(JSONObject().put("id", keptProjectId).put("name", "Proyecto Propio").put("revision", 1).put("archived", false).put("deleted", false))
        assertTrue(cal.calendarStorage.commit(mapOf(
            "registry-projects" to registryRows.toString(),
            "registry-version" to "0123456789abcdef0123456789abcdef",
            "shared-bundle-$revokedProjectId" to """{"projectId":"$revokedProjectId"}""",
            "shared-memberships-$revokedProjectId" to """{"projectId":"$revokedProjectId"}""",
            "shared-context-$revokedProjectId" to """{"items":[]}""",
            "shared-autoshare-$revokedProjectId" to """{"autoShareProjectMeetings":true}""",
            "shared-visibility-$revokedProjectId-$thirdPartyMeetingId" to """{"visibilityMode":"project_shared"}""",
            "snapshot" to JSONArray()
                .put(JSONObject()
                    .put("id", thirdPartyMeetingId)
                    .put("title", "Reunión de tercero")
                    .put("ownerUserId", "owner-other")
                    .put("sharedProject", true)
                    .put("startAt", Instant.now().toString())
                    .put("endAt", Instant.now().plusSeconds(1800).toString())
                    .put("project", JSONObject().put("id", revokedProjectId).put("name", "Proyecto Compartido"))
                    .put("recordings", JSONArray().put(JSONObject().put("id", thirdPartyRecId).put("transcriptAvailable", true))))
                .put(JSONObject()
                    .put("id", ownMeetingId)
                    .put("kind", "capture")
                    .put("title", "Mi grabación local")
                    .put("ownerUserId", member.userId)
                    .put("startAt", Instant.now().toString())
                    .put("endAt", Instant.now().plusSeconds(1800).toString())
                    .put("project", JSONObject().put("id", revokedProjectId).put("name", "Proyecto Compartido")))
                .put(JSONObject().put("id", ownCalendarMeetingId).put("ownerUserId", member.userId)
                    .put("sharedProject", true).put("title", "Mi reunión")
                    .put("project", JSONObject().put("id", revokedProjectId).put("name", "Proyecto Compartido"))
                    .put("recordings", JSONArray().put(JSONObject().put("id", ownCalendarRecordingId))))
                .put(JSONObject().put("id", unknownOwnerMeetingId).put("sharedProject", true)
                    .put("project", JSONObject().put("id", revokedProjectId).put("name", "Proyecto Compartido")))
                .toString(),
        )))
        cal.transcriptCache!!.write(thirdPartyRecId, "Texto compartido de tercero") { true }
        assertTrue(cal.transcriptCache!!.contains(thirdPartyRecId))
        cal.transcriptCache!!.write(ownCalendarRecordingId, "Mi transcripción") { true }

        // Seed share links: one revoked token, one unrelated kept link.
        val token43 = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG"
        cal.shareLinks.create(thirdPartyMeetingId, thirdPartyRecId, "UTC") { _, _, _, _ ->
            JSONObject().put("shareId", "sh_revoked_1").put("url", "https://share.example.test/s/$token43")
        }
        cal.shareLinks.create(keptShareMeetingId, keptRecId, "UTC") { _, _, _, _ ->
            JSONObject().put("shareId", "sh_keep_1").put("url", "https://share.example.test/s/$token43")
        }

        // Seed LocalStore shared metadata + personal notes.
        localStore.cacheSharedProjectMeta(revokedProjectId, """{"name":"Proyecto Compartido"}""")
        localStore.cacheMeetingVisibility(revokedProjectId, thirdPartyMeetingId, """{"visibilityMode":"project_shared"}""")
        localStore.saveNote("mobile:${ownDraft.id}", "Nota personal privada")
        localStore.addProject("Etiqueta local personal")

        // Attach OrbitaAccountProjects listener to verify live refresh on purge.
        val work = ArrayDeque<Runnable>()
        val emitted = mutableListOf<JSONObject>()
        val projectsHost = OrbitaAccountProjects(
            activity,
            Executor { work.add(it) },
            { emitted.add(it.getJSONObject("accountProjects")) },
            sessions,
            { _, _, done -> done(null) },
        )
        fun drain() {
            shadowOf(Looper.getMainLooper()).idle()
            while (work.isNotEmpty()) {
                work.removeFirst().run()
                shadowOf(Looper.getMainLooper()).idle()
            }
        }

        try {
            projectsHost.visibility(true)
            projectsHost.open(1)
            drain()
            assertEquals(2, emitted.last().getJSONArray("rows").length())

            val repo = SharedProjectRepository(cal, localStore) { _, _, _, _ ->
                throw AccountHttpError(
                    status = 403,
                    reason = "membership_revoked",
                    purgeCaches = true,
                    projectId = revokedProjectId,
                    revokedShareTokens = listOf("sh_revoked_1"),
                )
            }

            val err = assertThrows(AccountHttpError::class.java) {
                repo.getBundle(revokedProjectId)
            }
            assertEquals("membership_revoked", err.reason)
            assertTrue(err.purgeCaches)

            // Verify third-party caches, share links, and registry entry were purged.
            assertFalse(cal.transcriptCache!!.contains(thirdPartyRecId))
            assertNull(cal.shareLinks.link(thirdPartyMeetingId, thirdPartyRecId))
            assertNotNull("Unrelated share link must remain intact", cal.shareLinks.link(keptShareMeetingId, keptRecId))
            assertNull(cal.calendarStorage.getString("shared-bundle-$revokedProjectId"))
            assertNull(cal.calendarStorage.getString("shared-memberships-$revokedProjectId"))
            assertNull(cal.calendarStorage.getString("shared-context-$revokedProjectId"))
            assertNull(cal.calendarStorage.getString("shared-autoshare-$revokedProjectId"))
            assertNull(cal.calendarStorage.getString("shared-visibility-$revokedProjectId-$thirdPartyMeetingId"))
            assertNull(localStore.cachedSharedProjectMeta(revokedProjectId))
            assertNull(localStore.cachedMeetingVisibility(revokedProjectId, thirdPartyMeetingId))

            val snapshotIds = cal.cached().map { it.getString("id") }
            assertFalse(thirdPartyMeetingId in snapshotIds)
            assertTrue("Own meeting row must remain in snapshot", ownMeetingId in snapshotIds)
            assertTrue("Own shared-flagged calendar row must remain", ownCalendarMeetingId in snapshotIds)
            assertTrue("A shared flag without ownership is not third-party proof", unknownOwnerMeetingId in snapshotIds)
            assertTrue("Own transcript cache must remain", cal.transcriptCache!!.contains(ownCalendarRecordingId))

            val remainingProjects = cal.projectSummary().objects().map { it.getString("id") }
            assertEquals(listOf(keptProjectId), remainingProjects)

            // Personal notes and local projects in LocalStore remain intact.
            assertEquals("Nota personal privada", localStore.noteFor("mobile:${ownDraft.id}"))
            assertTrue("Etiqueta local personal" in localStore.projects())

            // CRITICAL: MobileMeetingStore own local recordings and audio files are completely intact.
            val reloadedPersonal = MobileMeetingStore(activity, personalOwnerScope = member.scope)
            assertNotNull(reloadedPersonal.find(ownDraft.id))
            assertTrue(reloadedPersonal.completedAudio(ownDraft.id)?.isFile == true)
            val reloadedAccount = MobileMeetingStore(activity, accountScope = member.scope)
            assertNotNull(reloadedAccount.find(ownLinkedDraft.id))
            assertTrue(reloadedAccount.completedAudio(ownLinkedDraft.id)?.isFile == true)

            // OrbitaAccountProjects received the purge notification and refreshed its emitted list.
            drain()
            val latestRows = emitted.last().getJSONArray("rows").objects().map { it.getString("id") }
            assertEquals(listOf(keptProjectId), latestRows)
        } finally {
            projectsHost.close()
        }
    }

    @Test
    fun outboxMembershipRevokedEventTriggersPurgeWithRevokedShareTokens() {
        val owner = session("member-outbox")
        val cal = AccountCalendar(app, owner)
        val localStore = LocalStore(app, owner.scope)
        val personalStore = MobileMeetingStore(app, personalOwnerScope = owner.scope)
        val ownDraft = personalStore.createDraft("Grabación propia")

        val projectId = UUID.randomUUID().toString()
        val meetingId = UUID.randomUUID().toString()
        val recId = UUID.randomUUID().toString()
        val token43 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklm0123"
        cal.shareLinks.create(meetingId, recId, "UTC") { _, _, _, _ ->
            JSONObject().put("shareId", "sh_outbox_1").put("url", "https://share.example.test/s/$token43")
        }
        localStore.cacheSharedProjectMeta(projectId, """{"projectId":"$projectId"}""")

        val repo = SharedProjectRepository(cal, localStore) { path, method, _, _ ->
            assertEquals("GET", method)
            assertEquals("/context/sync/$projectId/outbox?since=3", path)
            JSONObject()
                .put("ok", true)
                .put("scopeId", projectId)
                .put("ownerUserId", "owner-1")
                .put("historicalScope", "from_join")
                .put("sinceRevision", 3)
                .put("latestRevision", 4)
                .put("events", JSONArray().put(
                    JSONObject()
                        .put("id", "evt-1")
                        .put("event_type", "membership_revoked")
                        .put("revision", 4)
                        .put("payload", JSONObject()
                            .put("projectId", projectId)
                            .put("memberUserId", owner.userId)
                            .put("purgeCaches", true)
                            .put("revokedShareTokens", JSONArray().put(token43))),
                ))
        }

        val pull = repo.pullOutbox(projectId, sinceRevision = 3)
        assertEquals(4, pull.latestRevision)
        assertTrue(pull.events.single().triggersCachePurge)
        assertNull("Token matched via URL path must be purged", cal.shareLinks.link(meetingId, recId))
        assertNull(localStore.cachedSharedProjectMeta(projectId))
        assertNotNull("Own recording in MobileMeetingStore must remain intact", personalStore.find(ownDraft.id))
    }

    @Test
    fun queuedSharedActionCannotUseNewLoginWithOldScreenStamp() {
        val sessions = AccountSessions(app, { it.toByteArray() }, { String(it) })
        val first = session("session-a")
        val second = session("session-b")
        sessions.save(first)
        val oldStamp = sessions.activeStamp()
        sessions.save(second)
        val project = UUID.randomUUID().toString()
        val oldStore = LocalStore(app, first.scope)
        val newStore = LocalStore(app, second.scope)
        oldStore.cacheSharedProjectMeta(project, "old")
        newStore.cacheSharedProjectMeta(project, "new")
        var calls = 0
        val repo = boundSharedProjectRepository(app, sessions, second, oldStamp) { _, _, _, _ ->
            calls++
            throw AccountHttpError(403, "membership_revoked", purgeCaches = true, projectId = project)
        }
        try { repo.getBundle(project); fail("Old screen must not use a new login") } catch (_: java.io.IOException) { }
        assertEquals(0, calls)
        assertEquals("old", oldStore.cachedSharedProjectMeta(project))
        assertEquals("new", newStore.cachedSharedProjectMeta(project))
    }

    @Test
    fun currentSharedActionWritesOnlyItsOwnAccountStore() {
        val sessions = AccountSessions(app, { it.toByteArray() }, { String(it) })
        val first = session("store-a")
        val second = session("store-b")
        val project = UUID.randomUUID().toString()
        val oldStore = LocalStore(app, first.scope)
        val newStore = LocalStore(app, second.scope)
        oldStore.cacheSharedProjectMeta(project, "old")
        sessions.save(second)
        val repo = boundSharedProjectRepository(app, sessions, second, sessions.activeStamp()) { _, _, _, _ ->
            JSONObject().put("projectId", project).put("ownerUserId", "shared-owner")
        }
        repo.getBundle(project)
        assertEquals("old", oldStore.cachedSharedProjectMeta(project))
        assertEquals(project, JSONObject(newStore.cachedSharedProjectMeta(project)!!).getString("projectId"))
    }

    @Test
    fun revocationResponseAfterAccountSwitchCannotPurgeEitherAccount() {
        val sessions = AccountSessions(app, { it.toByteArray() }, { String(it) })
        val first = session("response-a")
        val second = session("response-b")
        sessions.save(first)
        val stamp = sessions.activeStamp()
        val project = UUID.randomUUID().toString()
        val oldStore = LocalStore(app, first.scope)
        val newStore = LocalStore(app, second.scope)
        oldStore.cacheSharedProjectMeta(project, "old")
        newStore.cacheSharedProjectMeta(project, "new")
        val repo = boundSharedProjectRepository(app, sessions, first, stamp) { _, _, _, _ ->
            sessions.save(second)
            throw AccountHttpError(403, "membership_revoked", purgeCaches = true, projectId = project)
        }
        try { repo.getBundle(project); fail("Stale revocation must fail") } catch (_: java.io.IOException) { }
        assertEquals("old", oldStore.cachedSharedProjectMeta(project))
        assertEquals("new", newStore.cachedSharedProjectMeta(project))
    }

    @Test
    fun responseStartedBeforePurgeCannotRepopulateSharedCache() {
        val member = session("race-member")
        val cal = AccountCalendar(app, member)
        val store = LocalStore(app, member.scope)
        val project = UUID.randomUUID().toString()
        val repo = SharedProjectRepository(cal, store) { _, _, _, _ ->
            SharedProjectCachePurger.purge(cal, store, project)
            JSONObject().put("projectId", project).put("ownerUserId", "owner")
        }
        try { repo.listMemberships(project); fail("A stale response must not restore a purged cache") }
        catch (_: java.io.IOException) { }
        assertNull(cal.calendarStorage.getString("shared-memberships-$project"))
        assertNull(cal.calendarStorage.getString("shared-reconcile-$project"))
    }

    @Test
    fun cachedProjectsRetryOfflineAndPurgeOnlyConfirmedRevocations() {
        val member = session("reconcile-member")
        val cal = AccountCalendar(app, member)
        val store = LocalStore(app, member.scope)
        val project = UUID.randomUUID().toString()
        val owner = "other-owner"
        val legacy = JSONObject().put("projectId", project).put("ownerUserId", owner)
        check(cal.calendarStorage.commit(mapOf("shared-memberships-$project" to legacy.toString())))
        store.cacheSharedProjectMeta(project, "{}")
        val offline = SharedProjectRepository(cal, store) { _, _, _, _ -> throw java.io.IOException("offline") }
        try { offline.reconcileCachedProjects(); fail("Offline reconciliation must retry") } catch (_: java.io.IOException) { }
        assertNotNull(cal.calendarStorage.getString("shared-memberships-$project"))
        assertNotNull(store.cachedSharedProjectMeta(project))
        val revoked = SharedProjectRepository(cal, store) { path, _, _, _ ->
            assertTrue(path.contains("ownerUserId=other-owner"))
            throw AccountHttpError(403, "membership_revoked", purgeCaches = true, projectId = project)
        }
        revoked.reconcileCachedProjects()
        assertNull(cal.calendarStorage.getString("shared-memberships-$project"))
        assertNull(store.cachedSharedProjectMeta(project))
    }

    @Test
    fun optionalReconciliationSkipsDisabledSharingAndIsolatesProjectFailures() {
        val member = session("optional-shared-reconnect")
        val calendar = AccountCalendar(app, member)
        val owner = "other-owner"
        val ids = List(2) { UUID.randomUUID().toString() }
        for (id in ids) {
            val snapshot = JSONObject().put("projectId", id).put("ownerUserId", owner)
            check(calendar.calendarStorage.commit(mapOf("shared-memberships-$id" to snapshot.toString())))
        }
        val calls = mutableListOf<String>()
        var expired = false
        val repository = SharedProjectRepository(calendar) { path, _, _, _ ->
            val id = ids.single { path.contains(it) }
            calls.add(id)
            if (expired) throw AccountHttpError(401, "unauthorized")
            if (calls.size == 1) throw AccountHttpError(503, "unavailable")
            throw AccountHttpError(403, "membership_revoked", purgeCaches = true, projectId = id)
        }
        val deferred = mutableListOf<Exception>()
        repository.reconcileCachedProjects(false) { deferred.add(it) }
        assertTrue(calls.isEmpty())
        repository.reconcileCachedProjects(true) { deferred.add(it) }
        assertEquals(503, (deferred.single() as AccountHttpError).status)
        assertEquals(ids.toSet(), calls.toSet())
        assertNotNull(repository.cachedMemberships(calls.first()))
        assertNull(repository.cachedMemberships(calls.last()))

        expired = true
        try {
            repository.reconcileCachedProjects(true) { fail("Session expiry must reach the account sync") }
            fail("Expected session expiry")
        } catch (error: AccountHttpError) {
            assertEquals(401, error.status)
        }
    }

    @Test
    fun reconnectRetiresCacheAfterNarrowingAndAfterOfflineGrantReplacement() {
        val member = session("grant-reconcile")
        val cal = AccountCalendar(app, member)
        val store = LocalStore(app, member.scope)
        val project = UUID.randomUUID().toString()
        val owner = "grant-owner"
        var version = "full"
        val repo = SharedProjectRepository(cal, store) { path, _, _, _ ->
            val reply = JSONObject().put("projectId", project).put("ownerUserId", owner)
            if (path.contains("/outbox")) reply.put("scopeId", project).put("cacheGrantVersion", version)
            reply
        }
        repo.listMemberships(project, owner)
        for (grant in listOf("full", "narrow", "replacement")) {
            version = grant
            store.cacheSharedProjectMeta(project, "{}")
            val generation = SharedProjectCachePurger.generation(member.scope, project)
            repo.reconcileCachedProjects()
            assertNull(repo.cachedMemberships(project))
            assertNull(store.cachedSharedProjectMeta(project))
            assertEquals(generation + 1, SharedProjectCachePurger.generation(member.scope, project))

            repo.listMemberships(project, owner)
            repo.reconcileCachedProjects()
            assertNotNull(repo.cachedMemberships(project))
            assertEquals(generation + 1, SharedProjectCachePurger.generation(member.scope, project))
        }
    }

    @Test
    fun cachedReconciliationIgnoresOwnAndUnprovenLegacyEntries() {
        val member = session("reconcile-owner")
        val cal = AccountCalendar(app, member)
        val project = UUID.randomUUID().toString()
        check(cal.calendarStorage.commit(mapOf(
            "shared-bundle-$project" to JSONObject().put("projectId", project).put("ownerUserId", member.userId).toString(),
            "shared-memberships-unproven" to JSONObject().put("projectId", "different").put("ownerUserId", "other").toString()
        )))
        val repo = SharedProjectRepository(cal) { _, _, _, _ -> fail("Unproven projects must not be queried"); JSONObject() }
        repo.reconcileCachedProjects()
        assertNotNull(cal.calendarStorage.getString("shared-bundle-$project"))
    }

    @Test
    fun cachedFallbackDoesNotHideLiveAccessDenials() {
        val revoked = AccountHttpError(403, "membership_revoked", purgeCaches = true, projectId = "project-1")
        var loaded = false
        try {
            sharedProjectCachedFallback(revoked) { loaded = true; "cached" }
            fail("Revocation must stop the dialog")
        } catch (error: AccountHttpError) {
            assertSame(revoked, error)
        }
        assertFalse(loaded)
        try {
            sharedProjectCachedFallback(SharedProjectAccessChanged()) { loaded = true; "cached" }
            fail("A stale response must stop the dialog")
        } catch (_: SharedProjectAccessChanged) { }
        assertFalse(loaded)
        for (denial in listOf(
            AccountHttpError(401, "unauthorized"),
            AccountHttpError(403, "shared_projects_disabled"),
            AccountHttpError(404, "project_not_found"),
            AccountHttpError(404, "not_found"),
        )) {
            try {
                sharedProjectCachedFallback(denial) { loaded = true; "cached" }
                fail("Live denial must stop the dialog")
            } catch (error: AccountHttpError) {
                assertSame(denial, error)
            }
        }
        assertFalse(loaded)
        assertEquals("cached", sharedProjectCachedFallback(IllegalStateException("offline")) { "cached" })
    }

    @Test
    fun revocationsOnlyPurgeTheCurrentMemberAndRequestedProject() {
        val account = session("actor")
        val calendar = AccountCalendar(app, account)
        val store = LocalStore(app, account.scope)
        val project = UUID.randomUUID().toString()
        store.cacheSharedProjectMeta(project, "{}")
        fun event(member: String?, namedProject: String?) = OutboxEvent(
            "event", "membership_revoked", JSONObject().put("purgeCaches", true)
                .put("memberUserId", member).put("projectId", namedProject), 1, null
        )
        assertTrue(SharedProjectCachePurger.purgeFromOutboxEvents(calendar, store, project,
            listOf(event("other", project), event(null, project), event("actor", "other-project"))).isEmpty())
        assertNotNull(store.cachedSharedProjectMeta(project))
        val repo = SharedProjectRepository(calendar, store) { _, _, _, _ -> JSONObject().put("purgeCaches", true) }
        repo.revokeMembership(project, "other")
        assertNotNull(store.cachedSharedProjectMeta(project))
        assertEquals(1, SharedProjectCachePurger.purgeFromOutboxEvents(calendar, store, project,
            listOf(event("actor", project))).size)
        assertNull(store.cachedSharedProjectMeta(project))
    }

    @Test
    fun phase2To4RoutesSerializeAndParseVisibilityAutoShareRolesScopeAndEpistemicContext() {
        val owner = session("owner-1")
        val cal = AccountCalendar(app, owner)
        val localStore = LocalStore(app, owner.scope)
        val projectId = UUID.randomUUID().toString()
        val upperMeetingUuid = UUID.randomUUID().toString().uppercase()
        val lowerMeetingUuid = upperMeetingUuid.lowercase()

        val calls = mutableListOf<Triple<String, String, JSONObject?>>()
        val repo = SharedProjectRepository(cal, localStore) { path, method, body, _ ->
            calls += Triple(path, method, body)
            when {
                path == "/context/status" && method == "GET" -> JSONObject()
                    .put("sharedProjects", true)
                    .put("versionedSync", true)
                    .put("plannerReview", true)
                    .put("explicitPublication", true)
                    .put("mcpReadOnlyByDefault", true)

                path == "/context/projects/$projectId/invitations" && method == "POST" -> JSONObject()
                    .put("ok", true)
                    .put("invitationId", "inv-1")
                    .put("token", "tok-invite-123")
                    .put("ownerUserId", owner.userId)
                    .put("projectId", projectId)
                    .put("targetEmail", body!!.getString("targetEmail"))
                    .put("role", body.getString("role"))
                    .put("historicalScope", body.getString("historicalScope"))
                    .put("explicitItemIds", JSONArray())
                    .put("requiresApproval", false)
                    .put("expiresAt", 1_800_000_000_000L)

                path == "/context/projects/$projectId/memberships" && method == "GET" -> JSONObject()
                    .put("projectId", projectId)
                    .put("ownerUserId", owner.userId)
                    .put("role", "owner")
                    .put("historicalScope", "full_project")
                    .put("memberships", JSONArray()
                        .put(JSONObject()
                            .put("memberUserId", owner.userId)
                            .put("memberEmail", "owner@example.test")
                            .put("role", "owner")
                            .put("status", "active")
                            .put("historicalScope", "full_project")
                            .put("explicitItemIds", JSONArray())
                            .put("revision", 1))
                        .put(JSONObject()
                            .put("memberUserId", "guest-1")
                            .put("memberEmail", "guest@example.test")
                            .put("role", "guest")
                            .put("status", "active")
                            .put("historicalScope", "explicit_subset")
                            .put("explicitItemIds", JSONArray().put("item-1"))
                            .put("revision", 1)))

                path == "/context/projects/$projectId/auto-share" && method == "PUT" -> JSONObject()
                    .put("ok", true)
                    .put("projectId", projectId)
                    .put("ownerUserId", owner.userId)
                    .put("userId", owner.userId)
                    .put("autoShareProjectMeetings", body!!.getBoolean("autoShareProjectMeetings"))
                    .put("internalDomains", body.optJSONArray("internalDomains") ?: JSONArray())
                    .put("updatedAt", "2026-12-10T18:00:00Z")

                path == "/context/projects/$projectId/meetings/$lowerMeetingUuid/visibility" && method == "PUT" -> JSONObject()
                    .put("ok", true)
                    .put("ownerUserId", owner.userId)
                    .put("projectOwnerUserId", owner.userId)
                    .put("projectId", projectId)
                    .put("meetingId", lowerMeetingUuid)
                    .put("visibilityMode", body!!.getString("visibilityMode"))
                    .put("audienceNature", "external")
                    .put("calendarInvitedEmails", JSONArray().put("cliente@externo.test"))
                    .put("confirmedAttendees", JSONArray().put("owner@example.test"))
                    .put("updatedAt", "2026-12-10T18:05:00Z")

                path == "/context/projects/$projectId/bundle" && method == "GET" -> JSONObject()
                    .put("ok", true)
                    .put("projectId", projectId)
                    .put("projectName", "Proyecto Demo")
                    .put("ownerUserId", owner.userId)
                    .put("role", "owner")
                    .put("historicalScope", "full_project")
                    .put("publicationsCount", 2)
                    .put("implementationVerified", true)
                    .put("stakeholder_interviews", JSONArray().put(JSONObject()
                        .put("id", "ci-1").put("ownerUserId", owner.userId).put("projectId", projectId)
                        .put("artifactKind", "stakeholder_interview").put("claimStatus", "observed_need")
                        .put("title", "Entrevista inicial").put("excerptQuote", "Necesitamos exportar PDF")
                        .put("sourceType", "meeting").put("sourceId", lowerMeetingUuid).put("authorUserId", owner.userId)))
                    .put("technical_decisions", JSONArray().put(JSONObject()
                        .put("id", "ci-2").put("ownerUserId", owner.userId).put("projectId", projectId)
                        .put("artifactKind", "technical_decision").put("claimStatus", "accepted")
                        .put("title", "Usar caché local").put("excerptQuote", "Acordamos caché cifrada")
                        .put("sourceType", "meeting").put("sourceId", lowerMeetingUuid).put("authorUserId", owner.userId)))
                    .put("technical_evidence", JSONArray().put(JSONObject()
                        .put("id", "ci-3").put("ownerUserId", owner.userId).put("projectId", projectId)
                        .put("artifactKind", "technical_evidence").put("claimStatus", "implemented_verified")
                        .put("title", "PR #12").put("repoFullName", "org/repo").put("sourceRef", "PR #12")
                        .put("excerptQuote", "Tests verdes").put("sourceType", "github").put("sourceId", "pr-12")
                        .put("authorUserId", owner.userId)))
                    .put("contextMarkdown", "# Proyecto Demo")
                    .put("tasksMarkdown", "")
                    .put("decisionsMarkdown", "")
                    .put("projectMarkdown", "")

                else -> JSONObject().put("ok", true)
            }
        }

        val status = repo.status()
        assertTrue(status.sharedProjects)
        assertTrue(status.explicitPublication)

        val invite = repo.createInvitation(
            SharedProjectInvitationRequest(
                projectId = projectId,
                targetEmail = "Colaborador@Ejemplo.Test",
                role = SharedProjectRole.ADMIN,
                historicalScope = HistoricalScope.FULL_PROJECT,
            ),
        )
        assertEquals("colaborador@ejemplo.test", invite.targetEmail)
        assertEquals(SharedProjectRole.ADMIN, invite.role)
        assertEquals(HistoricalScope.FULL_PROJECT, invite.historicalScope)

        val memberships = repo.listMemberships(projectId)
        assertEquals(2, memberships.memberships.size)
        assertTrue(memberships.isLastAdminWithOtherMembers(owner.userId))
        assertEquals(SharedProjectRole.GUEST, memberships.memberships[1].role)
        assertEquals(HistoricalScope.EXPLICIT_SUBSET, memberships.memberships[1].historicalScope)

        val autoShare = repo.setAutoShare(projectId, autoShareProjectMeetings = true, internalDomains = listOf("Example.Test"))
        assertTrue(autoShare.autoShareProjectMeetings)
        assertEquals(listOf("example.test"), autoShare.internalDomains)
        assertEquals("example.test", calls.last().third!!.getJSONArray("internalDomains").getString(0))

        // Uppercase meeting UUID is normalized to lowercase in path and response.
        val visibility = repo.setMeetingVisibility(
            projectId = projectId,
            meetingId = upperMeetingUuid,
            visibilityMode = MeetingVisibilityMode.PRIVATE_OVERRIDE,
            calendarSignal = CalendarSignal(
                invitedEmails = listOf("Cliente@Externo.Test"),
                confirmedAttendees = listOf("Owner@Example.Test"),
            ),
        )
        assertEquals(lowerMeetingUuid, visibility.meetingId)
        assertEquals(MeetingVisibilityMode.PRIVATE_OVERRIDE, visibility.visibilityMode)
        assertTrue(visibility.isPrivateOverride)
        assertEquals(CalendarAudienceNature.EXTERNAL, visibility.audienceNature)
        assertEquals("Externa", visibility.audienceNature.labelEs)
        val sentSignal = calls.last().third!!.getJSONObject("calendarSignal")
        assertEquals("cliente@externo.test", sentSignal.getJSONArray("invitedEmails").getString(0))

        val bundle = repo.getBundle(projectId)
        assertTrue(bundle.implementationVerified)
        assertEquals("Entrevista", bundle.stakeholderInterviews.single().badgeLabel())
        assertEquals("Decisión", bundle.technicalDecisions.single().badgeLabel())
        assertEquals("Evidencia técnica · GitHub", bundle.technicalEvidence.single().badgeLabel())

        // Verify GitHub share-evidence and membership mutations hit expected paths.
        repo.shareGitHubEvidence(projectId, "bind-1", title = "Commit verificado", sourceRef = "sha-abc")
        assertEquals("/context/projects/$projectId/adapters/github/bindings/bind-1/share-evidence", calls.last().first)
        repo.updateMembership(projectId, "guest-1", role = SharedProjectRole.MEMBER, historicalScope = HistoricalScope.FROM_JOIN)
        assertEquals("PATCH", calls.last().second)
        assertEquals("member", calls.last().third!!.getString("role"))
        assertEquals("from_join", calls.last().third!!.getString("historicalScope"))
        repo.transferOwnership(projectId, "guest-1")
        assertEquals("/context/projects/$projectId/transfer-ownership", calls.last().first)
    }

    @Test
    fun theSharedProjectsPreviewBelongsToOneAccountAndCannotBeSetLoggedOut() {
        val first = session("preview-a")
        val second = session("preview-b")
        LocalStore(app, first.scope).localSharedProjectsPreview = true
        assertTrue(LocalStore(app, first.scope).localSharedProjectsPreview)
        assertFalse("Another account must not inherit the preview", LocalStore(app, second.scope).localSharedProjectsPreview)

        val loggedOut = LocalStore(app, null)
        assertFalse("Logged out there is no account to preview", loggedOut.localSharedProjectsPreview)
        assertThrows(IllegalStateException::class.java) { loggedOut.localSharedProjectsPreview = true }
        assertTrue("A refusal must not disturb the signed-in account", LocalStore(app, first.scope).localSharedProjectsPreview)
    }

    @Test
    fun aSharedProjectNothingCouldAnswerForIsReportedUnavailableInsteadOfOwned() {
        val unavailable = sharedProjectPayload(
            projectId = "p-1", currentUserId = "member-42", ownerUserId = null,
            memberships = null, autoShare = null, bundle = null, items = emptyList(),
        ).getJSONObject("sharedProject")
        assertTrue(unavailable.optBoolean("unavailable"))
        // None of the owner-shaped defaults may be invented from a failed load.
        assertFalse(unavailable.has("role"))
        assertFalse(unavailable.has("historicalScope"))
        assertFalse(unavailable.has("ownerUserId"))

        val known = sharedProjectPayload(
            projectId = "p-1", currentUserId = "member-42", ownerUserId = "owner-7",
            memberships = null, autoShare = null,
            bundle = SharedProjectBundle(
                projectId = "p-1", projectName = "Proyecto", ownerUserId = "owner-7",
                role = SharedProjectRole.MEMBER, historicalScope = HistoricalScope.FROM_JOIN,
                publicationsCount = 0, implementationVerified = false,
                technicalEvidence = emptyList(), technicalDecisions = emptyList(), stakeholderInterviews = emptyList(),
                contextMarkdown = "", tasksMarkdown = "", decisionsMarkdown = "", projectMarkdown = "",
            ),
            items = emptyList(),
        ).getJSONObject("sharedProject")
        assertFalse(known.optBoolean("unavailable"))
        assertEquals("member", known.getString("role"))
        assertEquals("from_join", known.getString("historicalScope"))
    }

    @Test
    fun v2BundleAllowsNullMarkdownForGuestAndParsesStructuredEntities() {
        val v2GuestJson = JSONObject()
            .put("schema", "imba.project_context.v2")
            .put("project", JSONObject()
                .put("id", "proj_imba")
                .put("name", "Imba-Context")
                .put("org", "Imba")
                .put("role", "guest")
                .put("historicalScope", "from_join"))
            .put("ownerUserId", "owner-1")
            .put("implementationVerified", true)
            .put("capabilities", JSONObject().put("export", false))
            .put("counts", JSONObject().put("blocked", 1).put("openTasks", 2))
            .put("entities", JSONObject()
                .put("tasks", JSONArray().put(JSONObject().put("id", "tsk_1").put("title", "Check Android")))
                .put("decisions", JSONArray().put(JSONObject()
                    .put("id", "dec_1")
                    .put("kind", "technical_decision")
                    .put("claimStatus", "accepted")
                    .put("title", "Use project_context.v2")
                    .put("source", JSONObject().put("type", "meeting").put("id", "mtg_1"))))
                .put("evidence", JSONArray().put(JSONObject()
                    .put("id", "ev_1")
                    .put("claimStatus", "implemented_verified")
                    .put("title", "Verified in tests")
                    .put("excerptQuote", "passes")
                    .put("untrusted", true)))
                .put("interviews", JSONArray()))
            .put("contextMarkdown", JSONObject.NULL)
            .put("tasksMarkdown", JSONObject.NULL)
            .put("decisionsMarkdown", JSONObject.NULL)
            .put("projectMarkdown", JSONObject.NULL)

        val parsed = SharedProjectBundle.fromJson(v2GuestJson)
        assertEquals("imba.project_context.v2", parsed.schema)
        assertEquals("proj_imba", parsed.projectId)
        assertEquals("Imba-Context", parsed.projectName)
        assertEquals(SharedProjectRole.GUEST, parsed.role)
        assertEquals(HistoricalScope.FROM_JOIN, parsed.historicalScope)
        assertFalse(parsed.canExport)
        assertNull(parsed.contextMarkdown)
        assertNull(parsed.tasksMarkdown)
        assertNull(parsed.decisionsMarkdown)
        assertNull(parsed.projectMarkdown)
        assertEquals(1, parsed.technicalDecisions.size)
        assertEquals(1, parsed.technicalEvidence.size)
        assertTrue(parsed.technicalEvidence.single().untrustedEvidence)
        assertEquals(1, parsed.tasks.size)

        val roundTripped = SharedProjectBundle.fromJson(parsed.toJson())
        assertNull(roundTripped.contextMarkdown)
        assertFalse(roundTripped.canExport)
    }

    @Test
    fun confirmContextSegmentPostsCorrectionAndMarksCachedSegmentConfirmed() {
        val owner = session("ctx-owner")
        val calendar = AccountCalendar(app, owner)
        val meetingId = UUID.randomUUID().toString()
        val calls = mutableListOf<Triple<String, String, JSONObject?>>()
        val request: (String, String, JSONObject?, ByteArray?) -> JSONObject = { path, method, body, _ ->
            calls += Triple(path, method, body)
            when {
                path == "/context/meetings/$meetingId" && method == "GET" -> JSONObject()
                    .put("meetingId", meetingId)
                    .put("segments", JSONArray().put(JSONObject()
                        .put("id", "seg_1")
                        .put("segment_kind", "project_topic")
                        .put("routing_status", "needs_review")
                        .put("title", "Demo hackathon")
                        .put("initiative_tag", "hack")
                        .put("project_id", "proj-a")
                        .put("confidence", 0.78)))
                path == "/context/corrections" && method == "POST" -> JSONObject()
                    .put("ok", true)
                    .put("segments_updated", 1)
                    .put("target_project_id", body?.getString("targetProjectId"))
                else -> JSONObject()
            }
        }

        val fetched = calendar.refreshMeetingContextSegments(meetingId, request)
        assertEquals(1, fetched.length())
        assertEquals("needs_review", calendar.cachedContextSegments(meetingId)!!.getJSONObject(0).getString("routing_status"))

        val reply = calendar.confirmContextSegment(
            meetingId = meetingId,
            targetProjectId = "proj-b",
            segmentIds = listOf("seg_1"),
            initiativeTag = "hack",
            matchPhrases = listOf("Demo hackathon"),
            request = request,
        )
        assertTrue(reply.getBoolean("ok"))
        assertEquals("/context/corrections", calls.last().first)
        assertEquals("POST", calls.last().second)
        assertEquals("proj-b", calls.last().third!!.getString("targetProjectId"))
        assertEquals("seg_1", calls.last().third!!.getJSONArray("segmentIds").getString(0))

        val cachedAfter = calendar.cachedContextSegments(meetingId)!!.getJSONObject(0)
        assertEquals("user_confirmed", cachedAfter.getString("routing_status"))
        assertEquals("proj-b", cachedAfter.getString("project_id"))
        assertEquals(1.0, cachedAfter.getDouble("confidence"), 0.001)
    }

    @Test
    fun contextSegmentsEvictedOnSnapshotDeletionAndSharedRevocationWhilePreservingOwnRecordings() {
        val member = session("member-h20")
        val calendar = AccountCalendar(app, member)
        val localStore = LocalStore(app, member.scope)

        val sharedProjectId = "shared-proj-1"
        val sharedMeetingId = UUID.randomUUID().toString()
        val deletedOwnMeetingId = UUID.randomUUID().toString()
        val activeOwnMeetingId = UUID.randomUUID().toString()

        // Cache segments for a third-party shared meeting, a deleted own meeting, and an active own recording.
        calendar.cacheContextSegments(
            meetingId = sharedMeetingId,
            segments = JSONArray().put(JSONObject().put("id", "seg-shared").put("project_id", sharedProjectId)),
            ownerUserId = "owner-other",
            projectId = sharedProjectId,
        )
        calendar.cacheContextSegments(
            meetingId = deletedOwnMeetingId,
            segments = JSONArray().put(JSONObject().put("id", "seg-del").put("project_id", "own-proj")),
            ownerUserId = member.userId,
            projectId = "own-proj",
        )
        calendar.cacheContextSegments(
            meetingId = activeOwnMeetingId,
            segments = JSONArray().put(JSONObject().put("id", "seg-own").put("project_id", sharedProjectId)),
            ownerUserId = member.userId,
            projectId = sharedProjectId,
        )

        // 1. Shared project revocation purges third-party shared segments, but preserves member's own recording segments.
        SharedProjectCachePurger.purge(
            calendar = calendar,
            localStore = localStore,
            projectId = sharedProjectId,
            revokedMeetingIds = listOf(sharedMeetingId),
        )
        assertNull(calendar.cachedContextSegments(sharedMeetingId))
        assertNotNull(calendar.cachedContextSegments(activeOwnMeetingId))

        // 2. Authoritative snapshot sync evicts deleted or removed meetings, preserving active meetings.
        calendar.sync(request = { path, _, _, _ ->
            when {
                path.startsWith("/meetings") -> JSONObject()
                    .put("version", "00000000000000000000000000000002")
                    .put("meetings", JSONArray()
                        .put(JSONObject()
                            .put("id", deletedOwnMeetingId)
                            .put("title", "Deleted")
                            .put("startAt", "2026-12-17T00:00:00Z")
                            .put("endAt", "2026-12-17T01:00:00Z")
                            .put("revision", 2)
                            .put("deleted", true))
                        .put(JSONObject()
                            .put("id", activeOwnMeetingId)
                            .put("title", "Active")
                            .put("startAt", "2026-12-17T02:00:00Z")
                            .put("endAt", "2026-12-17T03:00:00Z")
                            .put("revision", 1)
                            .put("deleted", false)))
                else -> JSONObject()
            }
        })
        assertNull(calendar.cachedContextSegments(deletedOwnMeetingId))
        assertNotNull(calendar.cachedContextSegments(activeOwnMeetingId))
    }
}
