import Foundation
import GRDB

/// Coordinates windowed calendar sync across all accounts, writes the raw cache,
/// and rebuilds the deduplicated `unified_event` table. Coalesces overlapping
/// requests so timers/wakes/manual refresh never pile up.
actor SyncCoordinator {
    static let shared = SyncCoordinator()

    private var running = false
    private var rerunRequested = false

    /// Sync all accounts over the default near-term window. Coalesces.
    func syncAll() async {
        if running { rerunRequested = true; return }
        running = true
        defer { running = false }
        repeat {
            rerunRequested = false
            let (min, max) = Self.window()
            await performSync(timeMin: min, timeMax: max, isPrimaryWindow: true)
        } while rerunRequested
    }

    /// Fetch + rebuild an arbitrary range for the week/month browser. Does not run
    /// AI classification or notification reconciliation (near-term concerns only).
    func syncRange(_ min: Date, _ max: Date) async {
        await performSync(timeMin: min, timeMax: max, isPrimaryWindow: false)
    }

    /// Refresh the organizer/calendar and civil dates that were submitted, including events outside the default window.
    func refreshCreatedEvent(_ request: GoogleEventRequest) async {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: request.timeZoneID) ?? .current
        let from = calendar.startOfDay(for: request.start)
        let until = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: request.end))!
        guard let currentOwner = await AccountAgendaModel.shared.partition, currentOwner == request.ownerPartition else { return }
        let selection = try? await AppDatabase.shared.dbQueue.read { db -> (ConnectedAccount, CalendarSource)? in
            guard let account = try ConnectedAccount.fetchOne(db, key: request.email),
                  let source = try CalendarSource.fetchOne(db, key: ["accountEmail": request.email, "calendarId": request.calendarID]),
                  account.ownerPartition == currentOwner, source.isSelected else { return nil }
            return (account, source)
        }
        guard let (account, source) = selection else { return }
        await rebuildUnifiedEvents(timeMin: from, timeMax: until)
        _ = await syncAccount(account, calendars: [source], timeMin: from, timeMax: until, fetchedAt: Date(),
                              justCreatedID: request.eventID)
        await rebuildUnifiedEvents(timeMin: from, timeMax: until)
    }

    /// Rebuild local derived state immediately after an account/calendar toggle,
    /// without requiring a network request.
    func rebuildAfterSourceChange() async {
        let (min, max) = Self.window()
        await rebuildUnifiedEvents(timeMin: min, timeMax: max)
        let agenda = await AppState.shared.agenda
        await NotificationScheduler.shared.reconcile(events: agenda) { $0.winnerAccountEmail }
        await ProjectSourceImportCoordinator.shared.refreshLinkedCodexSources()
        await ProjectIntelligenceService.shared.scheduleRefreshAll()
    }

    private func performSync(timeMin: Date, timeMax: Date, isPrimaryWindow: Bool) async {
        guard let owner = await AccountAgendaModel.shared.partition else { return }
        let directory = await AccountAgendaModel.shared.cache.linkedCalendarEmails.map(Set.init)
        do { try await MacCalendarProvider.shared.refreshSources() }
        catch { Log.sync.error("Could not refresh Mac calendars: \(error.localizedDescription, privacy: .public)") }
        let db = AppDatabase.shared.dbQueue
        let accounts: [ConnectedAccount]
        let sources: [CalendarSource]
        do {
            (accounts, sources) = try await db.read { db in
                (try ConnectedAccount.fetchAll(db).filter { $0.ownerPartition == owner && ($0.email == MacCalendarProvider.accountID || directory?.contains($0.email.lowercased()) != false) },
                 try CalendarSource.filter(CalendarSource.Columns.isSelected == true).fetchAll(db))
            }
        } catch {
            Log.sync.error("sync read failed: \(error, privacy: .public)")
            return
        }
        guard !accounts.isEmpty else {
            await rebuildAfterSourceChange()
            return
        }

        await MainActor.run { AppState.shared.updateSyncStatus(isSyncing: true, error: nil) }
        defer { Task { @MainActor in AppState.shared.updateSyncStatus(isSyncing: false) } }

        let fetchedAt = Date()

        // Per-account isolation via a task group; one failure never blocks others.
        var accountErrors: [String: String] = [:]
        var occupancy: [CalendarOccupancy] = []
        await withTaskGroup(of: (String, String?, [CalendarOccupancy]).self) { group in
            for account in accounts {
                let accountCalendars = sources.filter { $0.accountEmail == account.email }
                group.addTask {
                    await self.syncAccount(account, calendars: accountCalendars,
                                           timeMin: timeMin, timeMax: timeMax, fetchedAt: fetchedAt)
                }
            }
            for await (email, errorMessage, intervals) in group {
                occupancy += intervals
                if let errorMessage { accountErrors[email] = errorMessage }
                try? await db.write { db in
                    if var acct = try ConnectedAccount.fetchOne(db, key: email), acct.ownerPartition == owner {
                        acct.lastSyncAt = fetchedAt
                        acct.lastSyncError = errorMessage
                        if errorMessage == nil { acct.needsReauth = false }
                        try acct.save(db)
                    }
                }
            }
        }

        await rebuildUnifiedEvents(timeMin: timeMin, timeMax: timeMax)

        // AI classification + notifications are near-term concerns — only the
        // primary window triggers them; browsing far weeks/months does not.
        guard isPrimaryWindow else { return }

        await MainActor.run {
            AppState.shared.updateSyncStatus(isSyncing: false, lastSyncAt: fetchedAt,
                                              error: accountErrors.values.first,
                                              accountErrors: accountErrors)
        }

        // Schedule time-sensitive reminders before optional network/AI work.
        let agenda = await AppState.shared.agenda
        await NotificationScheduler.shared.reconcile(events: agenda) { $0.winnerAccountEmail }
        let declined = await CalendarProtectionManager.shared.refresh(owner: owner, now: Date())
        if accountErrors.isEmpty {
            await CalendarOccupancy.notify(occupancy.filter { !declined.contains($0.key) }, owner: owner)
        }
        await runAIClassificationIfEnabled()
    }

    /// When AI is enabled, ask the LLM about a bounded number of still-unclassified
    /// upcoming events. Deterministic results are never overridden.
    private func runAIClassificationIfEnabled() async {
        let provider = LLMProviderFactory.make()
        if provider is DisabledLLMProvider { return }
        let classifier = MeetingClassifier()

        let candidates: [UnifiedEvent] = (try? await AppDatabase.shared.dbQueue.read { db in
            try UnifiedEvent
                .filter(UnifiedEvent.Columns.startTs > Date())
                .filter(sql: "projectId IS NULL")
                .filter(sql: "dedupKey NOT IN (SELECT dedupKey FROM event_project_assignment)")
                .filter(sql: "NOT EXISTS (SELECT 1 FROM recurring_project_assignment r WHERE r.seriesId = unified_event.iCalUID AND r.effectiveFrom <= unified_event.startTs)")
                .order(UnifiedEvent.Columns.startTs)
                .limit(8)
                .fetchAll(db)
        }) ?? []
        guard !candidates.isEmpty else { return }

        for event in candidates {
            guard let result = await classifier.aiClassify(event, provider: provider),
                  let project = result.project else { continue }
            try? await AppDatabase.shared.dbQueue.write { db in
                if var u = try UnifiedEvent.fetchOne(db, key: event.dedupKey) {
                    let assignments = Dictionary(uniqueKeysWithValues: try EventProjectAssignment.fetchAll(db).map { ($0.dedupKey, $0) })
                    let recurring = try RecurringProjectAssignment.fetchAll(db)
                    guard case .none = ProjectAssignmentResolver.decision(for: u, occurrenceAssignments: assignments, recurringAssignments: recurring), u.projectId == nil else { return }
                    u.projectId = project
                    u.projectConfidence = result.confidence
                    try u.update(db)
                }
            }
            Log.intel.info("LLM classified an event → \(project, privacy: .public)")
        }
    }

    /// Returns (email, errorMessage?) — errorMessage nil means success.
    private func syncAccount(_ account: ConnectedAccount, calendars: [CalendarSource],
                             timeMin: Date, timeMax: Date, fetchedAt: Date,
                             justCreatedID: String? = nil) async -> (String, String?, [CalendarOccupancy]) {
        var occupancy: [CalendarOccupancy] = []
        let api = GoogleCalendarAPI(email: account.email, tokenStore: .shared)
        var lastError: String?
        for cal in calendars {
            guard await AccountAgendaModel.shared.partition == account.ownerPartition, account.ownerPartition != nil else { break }
            do {
                let mapped: [CalendarEvent]
                if account.email == MacCalendarProvider.accountID {
                    let entries = try await MacCalendarProvider.shared.events(calendarID: cal.calendarId, from: timeMin, to: timeMax, fetchedAt: fetchedAt)
                    mapped = entries.map { $0.0 }
                    occupancy += entries.compactMap { CalendarOccupancy($0.0, free: $0.1) }
                } else {
                    let gevents = try await api.events(calendarId: cal.calendarId, timeMin: timeMin, timeMax: timeMax)
                        .filter { !$0.isProtectionBlock }
                    await AccountAgendaModel.shared.observeGoogleEvents(gevents, email: account.email, calendarID: cal.calendarId, owner: account.ownerPartition, window: timeMin..<timeMax)
                    mapped = gevents.compactMap { event in
                        guard let row = EventMapper.map(event, accountEmail: account.email, calendarId: cal.calendarId,
                                                        fetchedAt: fetchedAt) else { return nil }
                        if let interval = CalendarOccupancy(row, free: event.transparency == "transparent") {
                            occupancy.append(interval)
                        }
                        return row
                    }
                }
                // Transactional window replace for this (account, calendar).
                try await AppDatabase.shared.dbQueue.write { db in
                    guard let current = try ConnectedAccount.fetchOne(db, key: account.email), current.addedAt == account.addedAt,
                          current.ownerPartition == account.ownerPartition else { return }
                    try Self.replaceFetchedWindow(in: db, accountEmail: account.email, calendarID: cal.calendarId,
                                                 timeMin: timeMin, timeMax: timeMax, fetchedAt: fetchedAt,
                                                 events: mapped, justCreatedID: justCreatedID)
                }
            } catch let GoogleOAuthClient.OAuthError.invalidGrant {
                try? await AppDatabase.shared.dbQueue.write { db in
                    if var acct = try ConnectedAccount.fetchOne(db, key: account.email), acct.ownerPartition == account.ownerPartition {
                        acct.needsReauth = true
                        try acct.save(db)
                    }
                }
                return (account.email, "Needs reconnect", [])
            } catch {
                lastError = error.localizedDescription
                Log.sync.error("sync \(account.email, privacy: .private) cal \(cal.calendarId, privacy: .private): \(error, privacy: .public)")
            }
        }
        return (account.email, lastError, occupancy)
    }

    /// A list response can arrive after a newer refresh or an acknowledged insert.
    /// Its snapshot can replace only the rows it was fresh enough to observe.
    static func replaceFetchedWindow(in db: Database, accountEmail: String, calendarID: String,
                                     timeMin: Date, timeMax: Date, fetchedAt: Date,
                                     events: [CalendarEvent], justCreatedID: String? = nil) throws {
        let key = ["accountEmail": accountEmail, "calendarId": calendarID]
        guard try CalendarSource.fetchOne(db, key: key)?.isSelected == true else { return }

        let source = CalendarEvent.filter(CalendarEvent.Columns.accountEmail == accountEmail &&
                                          CalendarEvent.Columns.calendarId == calendarID)
        let newer = try Set(String.fetchAll(db, source.select(CalendarEvent.Columns.eventId)
            .filter(CalendarEvent.Columns.fetchedAt > fetchedAt)))
        var removable = source.filter(CalendarEvent.Columns.endTs > timeMin && CalendarEvent.Columns.startTs < timeMax)
                              .filter(CalendarEvent.Columns.fetchedAt <= fetchedAt)
        if let justCreatedID {
            // The first list read after insertion may lag behind Google's insert receipt.
            removable = removable.filter(CalendarEvent.Columns.eventId != justCreatedID)
        }
        try removable.deleteAll(db)
        for event in events where !newer.contains(event.eventId) {
            try event.save(db)
        }
    }

    private func rebuildUnifiedEvents(timeMin: Date, timeMax: Date) async {
        let db = AppDatabase.shared.dbQueue
        do {
            let sources = try await db.read { try CalendarSource.fetchAll($0) }
            let colorMap = Dictionary(sources.map { (("\($0.accountEmail)\u{1F}\($0.calendarId)"), $0.colorHex) },
                                      uniquingKeysWith: { a, _ in a })
            let accountColor = try await db.read { db -> [String: String] in
                Dictionary(try ConnectedAccount.fetchAll(db).map { ($0.email, $0.colorHex) },
                           uniquingKeysWith: { a, _ in a })
            }
            let owner = await AccountAgendaModel.shared.partition
            let primary = AppPreferences.primaryAccountEmail
            // One directory snapshot, taken here rather than on GRDB's writer
            // queue: both stores are plain locked caches owned by the main actor,
            // and reading them from inside `db.write` raced every project edit.
            let directory = AliasStore.shared.projects
            let classifier = MeetingClassifier(
                projects: AliasStore.classificationProjects(in: directory, people: PeopleStore.shared.people))

            try await db.write { db in
                try Self.rebuildDerivedEvents(in: db, timeMin: timeMin, timeMax: timeMax,
                                              primaryEmail: primary,
                                              classifier: classifier, directory: directory, visibleAccounts: Set(try ConnectedAccount.fetchAll(db).filter { owner != nil && $0.ownerPartition == owner }.map(\.email))) { email, calId in
                    colorMap["\(email)\u{1F}\(calId)"].flatMap { $0 } ?? accountColor[email]
                }
            }
        } catch {
            Log.sync.error("rebuild unified failed: \(error, privacy: .public)")
        }
    }

    /// The derived-table rebuild as one transaction body. Everything it needs
    /// from outside the database is passed in, so no shared store is read on
    /// GRDB's writer queue and the rebuild can be exercised against a test
    /// database.
    static func rebuildDerivedEvents(in db: Database, timeMin: Date, timeMax: Date,
                                     primaryEmail: String?,
                                     classifier: MeetingClassifier,
                                     directory: [Project], visibleAccounts: Set<String>? = nil,
                                     colorFor: (String, String) -> String?) throws {
        let raw = try CalendarEvent
            .filter(CalendarEvent.Columns.endTs > timeMin && CalendarEvent.Columns.startTs < timeMax)
            .fetchAll(db)
        let visible = visibleAccounts.map { emails in raw.filter { emails.contains($0.accountEmail) } } ?? raw
        let unified = EventDeduplicator.deduplicate(visible, primaryEmail: primaryEmail, colorFor: colorFor)
        let assignments = Dictionary(uniqueKeysWithValues: try EventProjectAssignment.fetchAll(db).map {
            ($0.dedupKey, $0)
        })
        let recurringAssignments = try RecurringProjectAssignment.fetchAll(db)
        // Range-additive: only replace unified events in this window, so other
        // browsed periods (week/month navigation) stay cached. The filter has to
        // use the same overlap test as the raw fetch above — a narrower
        // `startTs >= timeMin` never touched a row that began before the window
        // (a multi-day all-day event, or anything still running from further
        // back), so cancelling it upstream left a zombie nothing could clear.
        try UnifiedEvent
            .filter(UnifiedEvent.Columns.endTs > timeMin && UnifiedEvent.Columns.startTs < timeMax)
            .deleteAll(db)
        for var u in unified {
            if case let .assigned(pinned) = ProjectAssignmentResolver.decision(for: u, occurrenceAssignments: assignments, recurringAssignments: recurringAssignments) {
                u.projectId = pinned.map { AliasStore.project(resolving: $0, in: directory)?.name ?? $0 }
                u.projectConfidence = pinned == nil ? nil : 1
            } else {
                let result = classifier.classify(u)
                // Only confidently-classified events get a project (chip + filed
                // to the project folder); the rest stay unclassified → Inbox.
                u.projectId = result.requires_user_confirmation ? nil : result.project
                u.projectConfidence = result.confidence
            }
            try u.insert(db, onConflict: .replace)
        }
        try purgeOrphanedDerivedEvents(in: db)
    }

    /// Drops calendar-derived rows whose backing `calendar_event` rows are all
    /// gone — a deselected calendar, a removed account, an event cancelled
    /// upstream. The window rebuild above cannot reach them, because they sit in
    /// a month the user browsed earlier. Synthetic agenda rows (local calls,
    /// shared meetings, imported audio, debug fixtures) are left alone.
    static func purgeOrphanedDerivedEvents(in db: Database) throws {
        let backed = Set(try CalendarEvent.fetchAll(db).map(EventDeduplicator.dedupKey(for:)))
        let orphans = try UnifiedEvent.fetchAll(db)
            .map(\.dedupKey)
            .filter { EventDeduplicator.isCalendarDerived($0) && !backed.contains($0) }
        // In batches: the first run after this fix can find a long backlog, and
        // one `IN (…)` per key would run into SQLite's bound-parameter limit.
        for batch in stride(from: 0, to: orphans.count, by: 400) {
            let keys = Array(orphans[batch..<min(batch + 400, orphans.count)])
            _ = try UnifiedEvent.filter(keys.contains(UnifiedEvent.Columns.dedupKey)).deleteAll(db)
        }
    }

    /// Local-today − pastDays … local-today + futureDays.
    static func window(now: Date = Date()) -> (Date, Date) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .current
        let startOfToday = cal.startOfDay(for: now)
        let min = cal.date(byAdding: .day, value: -AppPreferences.windowPastDays, to: startOfToday)!
        let max = cal.date(byAdding: .day, value: AppPreferences.windowFutureDays, to: startOfToday)!
        return (min, max)
    }
}
