import Testing
import Foundation
@testable import HallE

/// Settings went from six groups to four. These pin the move itself: every pane
/// that existed still has exactly one home, every identifier that used to open
/// one still opens one, and the account rules never leave a blank detail.
@Suite("Settings · four places")
struct SettingsNavigationTests {

    /// The identifiers the six-group build used, written out rather than read
    /// from `allCases`: a list derived from the new model could not catch a
    /// pane that quietly lost its home.
    private static let legacySectionIdentifiers = [
        "general", "recording", "transcription", "accounts", "calendars", "notifications",
        "devices", "browserCalls", "aiOrchestrator", "obsidian", "privacy", "about",
    ]

    private static let legacyGroupIdentifiers = [
        "general", "capture", "meetings", "intelligence", "storagePrivacy", "about",
    ]

    // MARK: - The group model

    @Test func settingsHasExactlyFourPlaces() {
        #expect(SettingsGroup.allCases.count == 4)
        #expect(SettingsGroup.allCases.map(\.rawValue)
                == ["general", "transcription", "accountsDevices", "privacyData"])
    }

    @Test func everyPaneBelongsToExactlyOnePlace() {
        let filed = SettingsGroup.allCases.flatMap(\.sections)
        // No pane is missing, and none is filed twice.
        #expect(Set(filed) == Set(SettingsSection.allCases))
        #expect(filed.count == SettingsSection.allCases.count)
        for section in SettingsSection.allCases {
            let owners = SettingsGroup.allCases.filter { $0.sections.contains(section) }
            #expect(owners == [section.group])
        }
    }

    @Test func everyPlaceHoldsPanes() {
        for group in SettingsGroup.allCases {
            #expect(!group.sections.isEmpty, "\(group.rawValue) has no panes")
        }
    }

    // MARK: - Nothing was dropped on the way

    @Test func everyLegacyIdentifierStillResolvesToOnePane() {
        for identifier in Self.legacySectionIdentifiers {
            let section = SettingsSection.resolve(identifier: identifier)
            #expect(section != nil, "\(identifier) no longer resolves")
            // Exactly one group claims whatever it resolved to.
            let owners = SettingsGroup.allCases.filter { $0.sections.contains(section!) }
            #expect(owners.count == 1, "\(identifier) is filed \(owners.count) times")
        }
    }

    @Test func legacyGroupIdentifiersResolveToo() {
        for identifier in Self.legacyGroupIdentifiers {
            #expect(SettingsSection.resolve(identifier: identifier) != nil,
                    "old group id \(identifier) no longer resolves")
        }
    }

    /// The merges and renames, named one by one, so a later edit cannot move a
    /// pane without this test saying so.
    @Test func renamedAndMergedPanesLandWhereTheRestructurePutThem() {
        for identifier in ["account", "accounts", "calendarAccounts", "accountsDevices", "meetings"] {
            #expect(SettingsNavigation.route(to: identifier, visibility: .firstRun).section == .account)
        }
        #expect(SettingsGroup.accountsDevices.visibleSections(.firstRun) == [.account, .devices])
        #expect(SettingsSection.resolve(identifier: "notifications") == .reminders)
        #expect(SettingsSection.resolve(identifier: "browserCalls") == .calls)
        #expect(SettingsSection.resolve(identifier: "aiOrchestrator") == .ai)
        #expect(SettingsSection.resolve(identifier: "obsidian") == .notes)
        // "About & support" was a pane of three rows; it is the tail of General.
        #expect(SettingsSection.resolve(identifier: "about") == .general)
        // "accounts" (calendars) and "account" (the private account) stay apart.
        #expect(SettingsSection.resolve(identifier: "account") == .account)
    }

    @Test func identifiersIgnoreCaseSeparatorsAndSpacing() {
        for spelling in ["browserCalls", "browser-calls", "browser_calls", "BROWSER CALLS", "BrowserCalls"] {
            #expect(SettingsSection.resolve(identifier: spelling) == .calls, "\(spelling) failed")
        }
    }

    @Test func unknownAndEmptyIdentifiersResolveToNothing() {
        #expect(SettingsSection.resolve(identifier: "does-not-exist") == nil)
        #expect(SettingsSection.resolve(identifier: "") == nil)
        #expect(SettingsSection.resolve(identifier: "   ") == nil)
    }

    // MARK: - Hidden until there is something to show

    @Test func calendarsPaneIsHiddenUntilACalendarAccountExists() {
        #expect(SettingsSection.calendars.isVisible(.firstRun) == false)
        #expect(SettingsSection.calendars
            .isVisible(SettingsVisibility(hasCalendarAccount: true)))
    }

    /// Hiding the account pane would remove the only way to connect one, so the
    /// pane stays and its *contents* are what the rule hides.
    @Test func accountPaneStaysListedAndOffersOneWayIn() {
        #expect(SettingsSection.account.isVisible(.firstRun))
        #expect(SettingsSection.accountPane(hasAccount: false) == .connect)
        #expect(SettingsSection.accountPane(hasAccount: true) == .details)
    }

    @Test func aFirstRunMacHidesOnlyTheAccountDependentPane() {
        let hidden = SettingsSection.allCases.filter { !$0.isVisible(.firstRun) }
        #expect(hidden == [.calendars])
    }

    @Test func connectingAnAccountRevealsNothingElseByItself() {
        let connected = SettingsVisibility(hasAccount: true, hasCalendarAccount: true)
        let visible = SettingsSection.allCases.filter { $0.isVisible(connected) }
        #expect(visible.count == SettingsSection.allCases.count)
    }

    // MARK: - Deep links

    @Test func aDeepLinkCarriesItsOwnPlace() {
        for section in SettingsSection.allCases {
            let route = SettingsRoute(section)
            #expect(route.group == section.group)
        }
    }

    @Test func everyLegacyDeepLinkLandsOnAVisiblePane() {
        for visibility in [SettingsVisibility.firstRun,
                           SettingsVisibility(hasAccount: true, hasCalendarAccount: true)] {
            for identifier in Self.legacySectionIdentifiers + Self.legacyGroupIdentifiers {
                let route = SettingsNavigation.route(to: identifier, visibility: visibility)
                #expect(route.section.isVisible(visibility),
                        "\(identifier) landed on a hidden pane")
                #expect(route.group == route.section.group)
            }
        }
    }

    /// A link saved while an account existed must not open an empty detail
    /// after it is removed; it falls back inside the same place.
    @Test func aLinkToAHiddenPaneFallsBackWithinItsOwnPlace() {
        let route = SettingsNavigation.route(to: "calendars", visibility: .firstRun)
        #expect(route.section != .calendars)
        #expect(route.group == SettingsSection.calendars.group)
        #expect(route.section == .account)
    }

    @Test func anUnknownLinkOpensGeneral() {
        #expect(SettingsNavigation.route(to: "nope", visibility: .firstRun) == .default)
        #expect(SettingsRoute.default.section == .general)
        #expect(SettingsRoute.default.group == .general)
    }

    @Test func aVisiblePaneIsNeverRedirected() {
        let connected = SettingsVisibility(hasAccount: true, hasCalendarAccount: true)
        #expect(SettingsNavigation.route(to: "calendars", visibility: connected).section == .calendars)
        #expect(SettingsNavigation.route(to: "obsidian", visibility: .firstRun).section == .notes)
    }

    // MARK: - Visibility changing under an open pane

    @Test func removingTheLastAccountMovesTheSelectionOffTheHiddenPane() {
        let open = SettingsRoute(.calendars)
        let reconciled = SettingsNavigation.reconcile(open, visibility: .firstRun)
        #expect(reconciled.section == .account)
        #expect(reconciled.group == .accountsDevices)
    }

    @Test func reconcileLeavesAStillVisibleSelectionAlone() {
        let open = SettingsRoute(.notes)
        #expect(SettingsNavigation.reconcile(open, visibility: .firstRun) == open)
        let connected = SettingsVisibility(hasAccount: true, hasCalendarAccount: true)
        #expect(SettingsNavigation.reconcile(SettingsRoute(.calendars), visibility: connected)
                == SettingsRoute(.calendars))
    }

    @Test func calendarSetupCompletionBelongsToOneAccountOnThisMac() throws {
        let suite = "hall-e-test-account-setup-" + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let one = AccountSetupPreference.key("owner-one")
        let two = AccountSetupPreference.key("owner-two")
        #expect(!defaults.bool(forKey: one))
        defaults.set(true, forKey: one)
        #expect(UserDefaults(suiteName: suite)?.bool(forKey: one) == true)
        #expect(!defaults.bool(forKey: two))
    }

    // MARK: - Search

    @Test func searchFindsPanesByWhatTheyDoInEitherLanguage() {
        func found(_ query: String) -> [SettingsSection] {
            SettingsNavigation.search(query, visibility: .firstRun)
        }
        #expect(found("obsidian") == [.notes])
        #expect(found("mis notas") == [.notes])
        #expect(found("quiet hours") == [.reminders])
        #expect(found("deepgram") == [.transcription])
        #expect(found("teléfono") == [.devices])
        #expect(found("keychain").isEmpty)
    }

    /// Words the six-group build answered to. They are not in any title, so a
    /// pane only answers to them while its synonym list carries them.
    @Test func theOldSynonymsStillFindTheirPane() {
        func found(_ query: String) -> [SettingsSection] {
            SettingsNavigation.search(query, visibility: .firstRun)
        }
        #expect(found("microsoft") == [.account])
        #expect(found("preferences").contains(.general))
        #expect(found("star").contains(.general))
        #expect(found("coffee").contains(.general))
        #expect(found("café").contains(.general))
        #expect(found("meeting").contains(.devices))
    }

    @Test func anEmptySearchKeepsEveryVisiblePane() {
        let all = SettingsNavigation.search("", visibility: .firstRun)
        #expect(all == SettingsSection.allCases.filter { $0.isVisible(.firstRun) })
        #expect(!all.contains(.calendars))
    }

    @Test func searchNeverReturnsAHiddenPane() {
        #expect(SettingsNavigation.search("calendar", visibility: .firstRun).contains(.calendars) == false)
        #expect(SettingsNavigation.search("calendar",
                                          visibility: SettingsVisibility(hasCalendarAccount: true))
            .contains(.calendars))
    }

    // MARK: - Copy

    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    @Test func everyPlaceAndPaneIsWrittenInBothLanguages() {
        for language in ["en", "es"] {
            for group in SettingsGroup.allCases {
                let title = rendered(language) { group.title }
                #expect(!title.trimmingCharacters(in: .whitespaces).isEmpty,
                        "\(group.rawValue) has no \(language) title")
                #expect(!rendered(language) { group.symbol }.isEmpty)
            }
            for section in SettingsSection.allCases {
                let title = rendered(language) { section.title }
                #expect(!title.trimmingCharacters(in: .whitespaces).isEmpty,
                        "\(section.rawValue) has no \(language) title")
            }
        }
    }

    /// Spanish is a translation, not the English string shipped twice. Checked
    /// on the titles that genuinely differ — "General" is the same word in both.
    @Test func spanishTitlesAreTranslatedNotCopied() {
        let translated: [(SettingsSection, String)] = [
            (.recording, "Grabación"), (.calls, "Llamadas"), (.reminders, "Recordatorios"),
            (.transcription, "Transcripción"), (.ai, "IA"), (.calendars, "Calendarios"),
            (.account, "Cuenta Imba-Context"), (.devices, "Dispositivos"), (.notes, "Notas"),
            (.privacy, "Privacidad"),
        ]
        for (section, spanish) in translated {
            #expect(rendered("es") { section.title } == spanish)
            #expect(rendered("en") { section.title } != spanish)
        }
        #expect(rendered("es") { SettingsGroup.transcription.title } == "Transcripción e IA")
        #expect(rendered("es") { SettingsGroup.accountsDevices.title } == "Cuenta")
        #expect(rendered("es") { SettingsGroup.privacyData.title } == "Privacidad y datos")
    }

    /// Two panes in one place must not read as the same row.
    @Test func panesInOnePlaceHaveDistinctTitles() {
        for language in ["en", "es"] {
            for group in SettingsGroup.allCases {
                let titles = rendered(language) { group.sections.map(\.title) }
                #expect(Set(titles).count == titles.count,
                        "\(group.rawValue) repeats a title in \(language)")
            }
        }
    }

    /// A place can hold four panes, and they share one segmented picker at the
    /// 820pt minimum width. Characters are a proxy for pixels, so this only
    /// catches a label growing back past the longest one the narrow window was
    /// written for; it is not a measurement.
    @Test func paneTitlesStayShortEnoughForTheSegmentedPicker() {
        for language in ["en", "es"] {
            for section in SettingsSection.allCases {
                let title = rendered(language) { section.title }
                #expect(title.count <= 17,
                        "\(section.rawValue) is \(title.count) characters in \(language): \(title)")
            }
        }
    }

    // MARK: - What the privacy pane says about the account

    /// "What leaves this Mac" stays quiet about the account until there is one,
    /// and then says what that account holds.
    @Test func theAccountDisclosureAppearsOnlyOnceAnAccountIsConnected() {
        let none = SettingsSection.accountDisclosure(hasAccount: false)
        let connected = SettingsSection.accountDisclosure(hasAccount: true)
        #expect(none.count == 1)
        #expect(connected.count > none.count)
        #expect(Set(none).isDisjoint(with: Set(connected)))
    }

    @Test func theAccountDisclosureIsWrittenInBothLanguages() {
        for hasAccount in [false, true] {
            let english = rendered("en") { SettingsSection.accountDisclosure(hasAccount: hasAccount) }
            let spanish = rendered("es") { SettingsSection.accountDisclosure(hasAccount: hasAccount) }
            #expect(english.count == spanish.count)
            #expect(english != spanish)
            for line in english + spanish {
                #expect(!line.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    /// The Mac sends the account no audio, and nothing in this repository
    /// implements a cloud retention window, so the copy must not invent one.
    @Test func theAccountDisclosureClaimsNoAudioUploadAndNoRetentionWindow() {
        let english = rendered("en") { SettingsSection.accountDisclosure(hasAccount: true) }
            .joined(separator: " ")
        #expect(english.localizedCaseInsensitiveContains("no audio"))
        for invented in ["7 days", "seven days", "days after"] {
            #expect(english.localizedCaseInsensitiveContains(invented) == false,
                    "the disclosure claims a retention window: \(invented)")
        }
    }

    @Test func identifiersNeverMoveWithTheLanguage() {
        func ids(_ language: String) -> [String] {
            rendered(language) { SettingsSection.allCases.map(\.rawValue) + SettingsGroup.allCases.map(\.id) }
        }
        #expect(ids("en") == ids("es"))
        #expect(rendered("es") { SettingsSection.resolve(identifier: "obsidian") } == .notes)
    }
}
