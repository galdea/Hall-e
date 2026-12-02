import Testing
import Foundation
@testable import HallE

/// The Recordings filter bar used to spell every filter out and truncated to
/// "Needs rev…", "Any proj…", "Anyo…" at the list column's 350pt minimum. The
/// copy that fixes it is a pure function, so what each control writes on itself
/// — in English and in Spanish, idle and chosen — is read here rather than off
/// a screenshot.
@Suite("Recordings filter bar")
struct RecordingsFilterBarTests {

    /// Renders `body` in one language without writing the shared preference.
    private func rendered<T>(_ language: String, _ body: () -> T) -> T {
        PublicUICopy.$languageOverride.withValue(language, operation: body)
    }

    /// What a control can write before four of them stop fitting a 350pt
    /// column. Idle labels are a single noun, so this is generous on purpose:
    /// it catches a sentence creeping back in, not a letter.
    private let idleCeiling = 10

    // MARK: - Idle controls are short, in both languages

    @Test func idleControlsStaySingleWordsInBothLanguages() {
        for language in ["en", "es"] {
            let labels = rendered(language) {
                RecordingsFilterCopy.all(for: RecordingsFilter(), projectName: nil, personName: nil)
            }
            #expect(labels.count == 4)
            for label in labels {
                #expect(!label.short.isEmpty)
                #expect(label.short.count <= idleCeiling, "\(language): \(label.short)")
                #expect(!label.isSet)
                // The wording the control dropped is still said somewhere.
                #expect(!label.full.isEmpty)
            }
        }
    }

    @Test func idleLabelsAreTheExpectedWords() {
        rendered("en") {
            #expect(RecordingsFilterCopy.project(named: nil).short == "Project")
            #expect(RecordingsFilterCopy.person(named: nil).short == "Person")
            #expect(RecordingsFilterCopy.period(.anyTime).short == "Date")
            #expect(RecordingsFilterCopy.needsReview(false).short == "Review")
        }
        rendered("es") {
            #expect(RecordingsFilterCopy.project(named: nil).short == "Proyecto")
            #expect(RecordingsFilterCopy.person(named: nil).short == "Persona")
            #expect(RecordingsFilterCopy.period(.anyTime).short == "Fecha")
            #expect(RecordingsFilterCopy.needsReview(false).short == "Revisar")
        }
    }

    /// Nothing is lost: an idle control still carries the sentence it replaced,
    /// which is what the menu row, the tooltip and VoiceOver say.
    @Test func theFullWordingSurvivesOnEveryIdleControl() {
        rendered("en") {
            #expect(RecordingsFilterCopy.project(named: nil).full == "Any project")
            #expect(RecordingsFilterCopy.person(named: nil).full == "Anyone")
            #expect(RecordingsFilterCopy.period(.anyTime).full == "Any date")
            #expect(RecordingsFilterCopy.needsReview(false).full == "Needs review")
        }
        rendered("es") {
            #expect(RecordingsFilterCopy.project(named: nil).full == "Cualquier proyecto")
            #expect(RecordingsFilterCopy.person(named: nil).full == "Cualquiera")
            #expect(RecordingsFilterCopy.period(.anyTime).full == "Cualquier fecha")
            #expect(RecordingsFilterCopy.needsReview(false).full == "Por revisar")
        }
    }

    // MARK: - A chosen filter shows its value

    @Test func aChosenProjectOrPersonReplacesTheNoun() {
        rendered("en") {
            let project = RecordingsFilterCopy.project(named: "Macul")
            #expect(project.short == "Macul")
            #expect(project.full == "Project: Macul")
            #expect(project.isSet)

            let person = RecordingsFilterCopy.person(named: "Ana Díaz")
            #expect(person.short == "Ana Díaz")
            #expect(person.full == "Person: Ana Díaz")
            #expect(person.isSet)
        }
        rendered("es") {
            #expect(RecordingsFilterCopy.project(named: "Macul").full == "Proyecto: Macul")
            #expect(RecordingsFilterCopy.person(named: "Ana Díaz").full == "Persona: Ana Díaz")
        }
    }

    @Test func everyPeriodHasAShortLabelAndKeepsItsMenuWording() {
        rendered("en") {
            #expect(RecordingsFilter.Period.allCases.map(\.shortTitle)
                == ["Date", "7 days", "30 days", "1 year"])
            #expect(RecordingsFilter.Period.allCases.map(\.title)
                == ["Any date", "Last 7 days", "Last 30 days", "Last year"])
        }
        rendered("es") {
            #expect(RecordingsFilter.Period.allCases.map(\.shortTitle)
                == ["Fecha", "7 días", "30 días", "1 año"])
            #expect(RecordingsFilter.Period.allCases.map(\.title)
                == ["Cualquier fecha", "Últimos 7 días", "Últimos 30 días", "Último año"])
        }
        // Only "any date" counts as no filter.
        for period in RecordingsFilter.Period.allCases {
            #expect(RecordingsFilterCopy.period(period).isSet == (period != .anyTime))
        }
    }

    @Test func theReviewToggleSaysTheSameThingOnAndOff() {
        rendered("en") {
            #expect(RecordingsFilterCopy.needsReview(true).full == "Needs review")
            #expect(RecordingsFilterCopy.needsReview(true).short == "Review")
            #expect(RecordingsFilterCopy.needsReview(true).isSet)
            #expect(!RecordingsFilterCopy.needsReview(false).isSet)
        }
    }

    // MARK: - Names that would steal the row

    @Test func aLongNameIsShortenedRatherThanAllowedToPushTheOtherFilters() {
        let long = "Municipalidad de Macul — obras"
        let short = RecordingsFilterCopy.shortened(long)
        #expect(short.count <= RecordingsFilterCopy.nameLimit)
        #expect(short.hasSuffix("…"))
        #expect(long.hasPrefix(String(short.dropLast())))
        // The control shows the shortened name; the tooltip shows all of it.
        rendered("en") {
            let label = RecordingsFilterCopy.project(named: long)
            #expect(label.short == short)
            #expect(label.full.contains(long))
        }
    }

    @Test func aNameThatAlreadyFitsIsLeftAlone() {
        #expect(RecordingsFilterCopy.shortened("Macul") == "Macul")
        // Exactly at the limit is still untouched.
        let exact = String(repeating: "a", count: RecordingsFilterCopy.nameLimit)
        #expect(RecordingsFilterCopy.shortened(exact) == exact)
    }

    @Test func theEllipsisNeverFloatsAfterASpace() {
        #expect(RecordingsFilterCopy.shortened("Proyecto grande x", limit: 10) == "Proyecto…")
    }

    // MARK: - A filter that no longer resolves

    /// A project or person deleted since it was chosen resolves to no name. The
    /// control then reads as "any", rather than as a filter with a blank value.
    @Test func aDeletedProjectOrPersonReadsAsNoFilter() {
        rendered("en") {
            for missing in [nil, "", "   "] {
                #expect(RecordingsFilterCopy.project(named: missing).short == "Project")
                #expect(!RecordingsFilterCopy.project(named: missing).isSet)
                #expect(RecordingsFilterCopy.person(named: missing).short == "Person")
                #expect(!RecordingsFilterCopy.person(named: missing).isSet)
            }
        }
    }

    // MARK: - The bar as a whole

    @Test func theBarReadsLeftToRightAndMarksOnlyTheFiltersThatNarrowTheList() {
        var filter = RecordingsFilter()
        filter.needsReviewOnly = true
        filter.projectID = "macul"
        filter.period = .week
        rendered("en") {
            let labels = RecordingsFilterCopy.all(for: filter, projectName: "Macul", personName: nil)
            #expect(labels.map(\.short) == ["Review", "Macul", "Person", "7 days"])
            #expect(labels.map(\.isSet) == [true, true, false, true])
        }
    }
}
