import Testing
import Foundation
@testable import HallE

/// The project detail went from eight sections to four tabs in December 2026.
/// These pin where each old section went, that a stored selection written by
/// any earlier build still opens something, and that the labels are bilingual.
@Suite("Project detail · four tabs")
struct ProjectDetailTabTests {
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    /// A defaults domain of its own, so a suite running beside others never
    /// reads or writes the preference the app ships with.
    private func scratchDefaults() -> (defaults: UserDefaults, suite: String) {
        let suite = "cl.gabriel.hall-e.tests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test func fourTabsInOneStableOrder() {
        #expect(ProjectDetailTab.allCases.map(\.rawValue) == ["overview", "recordings", "knowledge", "settings"])
        for tab in ProjectDetailTab.allCases {
            #expect(!tab.title.isEmpty)
            #expect(!tab.symbol.isEmpty)
        }
    }

    @Test func everyPreviousSectionLandsInExactlyOneTab() {
        let destinations = Dictionary(uniqueKeysWithValues: LegacyProjectSection.allCases.map { ($0, $0.destination) })
        #expect(destinations.count == 8)
        #expect(destinations[.overview] == .overview)
        #expect(destinations[.activity] == .overview)
        #expect(destinations[.actions] == .overview)
        #expect(destinations[.meetings] == .recordings)
        #expect(destinations[.notes] == .recordings)
        #expect(destinations[.assistant] == .knowledge)
        #expect(destinations[.sources] == .knowledge)
        #expect(destinations[.rules] == .settings)
    }

    @Test func noTabIsLeftWithoutSections() {
        let covered = Set(LegacyProjectSection.allCases.map(\.destination))
        #expect(covered == Set(ProjectDetailTab.allCases))
    }

    @Test func storedSectionNamesFromEarlierBuildsStillOpenSomething() {
        for section in LegacyProjectSection.allCases {
            #expect(ProjectDetailTab(stored: section.rawValue) == section.destination)
            #expect(ProjectDetailTab(stored: section.rawValue.lowercased()) == section.destination)
            #expect(ProjectDetailTab(stored: "  \(section.rawValue)  ") == section.destination)
        }
    }

    @Test func storedCurrentValuesRoundTrip() {
        for tab in ProjectDetailTab.allCases {
            #expect(ProjectDetailTab(stored: tab.rawValue) == tab)
            #expect(ProjectDetailTab(stored: tab.rawValue.uppercased()) == tab)
        }
    }

    @Test func unreadableStoredValuesFallBackToOverview() {
        for value in [nil, "", "   ", "Follow-ups", "tab3", "{\"tab\":\"notes\"}"] as [String?] {
            #expect(ProjectDetailTab(stored: value) == .overview)
        }
    }

    @Test func storeWritesAndReadsWithoutTouchingSharedDefaults() {
        let (defaults, suite) = scratchDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProjectDetailTabStore(defaults: defaults)
        #expect(store.load() == .overview)
        store.save(.knowledge)
        #expect(defaults.string(forKey: ProjectDetailTabStore.defaultsKey) == "knowledge")
        #expect(store.load() == .knowledge)
    }

    @Test func storeMigratesASelectionWrittenBeforeTheRestructure() {
        let (defaults, suite) = scratchDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(LegacyProjectSection.rules.rawValue, forKey: ProjectDetailTabStore.defaultsKey)
        #expect(ProjectDetailTabStore(defaults: defaults).load() == .settings)
    }

    @Test func tabTitlesAreBilingual() {
        let english = rendered("en") { ProjectDetailTab.allCases.map(\.title) }
        #expect(english == ["Overview", "Recordings", "Knowledge", "Settings"])
        let spanish = rendered("es") { ProjectDetailTab.allCases.map(\.title) }
        #expect(spanish == ["Resumen", "Grabaciones", "Conocimiento", "Ajustes"])
    }

    @Test func englishDataValuesAreTranslatedBeforeTheyAreShown() {
        #expect(rendered("en") { ProjectDetailCopy.health("on-track") } == "On track")
        #expect(rendered("es") { ProjectDetailCopy.health("on-track") } == "En marcha")
        #expect(rendered("es") { ProjectDetailCopy.health("at-risk") } == "En riesgo")
        #expect(rendered("es") { ProjectDetailCopy.health("blocked") } == "Bloqueado")
        // An unknown health string from a generated brief is still readable.
        #expect(rendered("es") { ProjectDetailCopy.health("needs-review") } == "Needs Review")

        #expect(rendered("en") { ProjectDetailCopy.aliasKind(.personName) } == "Person")
        #expect(rendered("es") { ProjectDetailCopy.aliasKind(.personName) } == "Persona")
        #expect(rendered("en") { ProjectDetailCopy.aliasStrength(.weak) } == "Weak")
        #expect(rendered("es") { ProjectDetailCopy.aliasStrength(.weak) } == "Débil")
    }
}
