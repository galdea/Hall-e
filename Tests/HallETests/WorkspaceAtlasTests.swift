import Testing
import Foundation
import CoreGraphics
@testable import HallE

/// The pure parts of the Workspace map and catalogue: where a project sits,
/// which connections are suggested, what the local store keeps, how the table
/// filters and sorts, and when a click outside puts the window away.
@Suite("Workspace atlas")
struct WorkspaceAtlasTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func days(_ value: Double) -> Date { now.addingTimeInterval(value * 86_400) }

    // MARK: Rings

    @Test func aMeetingAheadOrRecentActivityIsNow() {
        #expect(AtlasLogic.ring(next: days(3), last: nil, now: now) == .now)
        #expect(AtlasLogic.ring(next: nil, last: days(-30), now: now) == .now)
        #expect(AtlasLogic.ring(next: days(-1), last: days(-2), now: now) == .now)
    }

    @Test func olderActivityIsRecentThenOnHold() {
        #expect(AtlasLogic.ring(next: nil, last: days(-31), now: now) == .recent)
        #expect(AtlasLogic.ring(next: nil, last: days(-120), now: now) == .recent)
        #expect(AtlasLogic.ring(next: nil, last: days(-121), now: now) == .paused)
        #expect(AtlasLogic.ring(next: nil, last: nil, now: now) == .paused)
    }

    // MARK: Suggested connections

    private let references = [
        AtlasLogic.Reference(id: "accurate", names: ["Accurate"]),
        AtlasLogic.Reference(id: "tamango", names: ["Tamango"]),
        AtlasLogic.Reference(id: "imba", names: ["Imba"]),
        AtlasLogic.Reference(id: "hall-e", names: ["Imba Context"]),
        AtlasLogic.Reference(id: "sup", names: ["SUP"]),
    ]

    @Test func aNoteThatNamesAnotherProjectSuggestsAConnection() {
        let notes = [
            AtlasLogic.Note(projectID: "accurate", text: "Revisamos el piloto con TAMANGO y su equipo."),
            AtlasLogic.Note(projectID: "accurate", text: "Tamango: segunda ronda."),
            AtlasLogic.Note(projectID: "tamango", text: "Nada que ver con otros."),
        ]
        let counts = AtlasLogic.mentionCounts(projects: references, notes: notes, reserved: ["Imba Context"])
        #expect(counts == ["accurate|tamango": 2])
    }

    @Test func ambiguousShortAndAppNamesAreNeverLookedFor() {
        let notes = [
            AtlasLogic.Note(projectID: "accurate", text: "Grabado con Imba Context. Imba dijo que sup, todo bien. Supongo."),
            AtlasLogic.Note(projectID: "accurate", text: "Tamangos no es Tamango… pero «Tamango» sí."),
        ]
        let counts = AtlasLogic.mentionCounts(projects: references, notes: notes, reserved: ["Imba Context"])
        // "Imba" lives inside "Imba Context", the app's own name is reserved, "SUP" is too short.
        #expect(counts == ["accurate|tamango": 1])
    }

    @Test func wordsAreMatchedWhole() {
        #expect(AtlasLogic.containsWord("tamango", in: "con tamango, hoy"))
        #expect(!AtlasLogic.containsWord("tamango", in: "tamangos"))
        #expect(!AtlasLogic.containsWord("tamango", in: "eltamango"))
    }

    @Test func aValueSharedByMostProjectsSaysNothing() {
        let everyone = "colega@example.test"
        var values: [String: Set<String>] = [:]
        for id in ["a", "b", "c", "d", "e", "f", "g", "h"] { values[id] = [everyone] }
        values["a"]?.insert("ana@example.test")
        values["b"]?.insert("ana@example.test")
        #expect(AtlasLogic.sharedCounts(values) == ["a|b": 1])
    }

    @Test func confirmedConnectionsStayAndDismissedSuggestionsGo() {
        let edges = AtlasLogic.edges(projectIDs: ["a", "b", "c"], mentions: ["a|b": 2, "a|c": 1], people: ["a|b": 1],
                                     repositories: [:], confirmed: ["b|c", "a|zz"], dismissed: ["a|c"])
        #expect(edges.map(\.id) == ["a|b", "b|c"])
        #expect(edges[0].confirmed == false)
        #expect(edges[0].reasons == [.mentions(2), .people(1)])
        #expect(edges[1].confirmed && edges[1].reasons.isEmpty)
        #expect(AtlasLogic.pairKey("b", "a") == "a|b")
    }

    // MARK: Layout

    @Test func theCameraCentresTheProjectInTheFreeSpace() {
        let free = CGRect(x: 0, y: 0, width: 800, height: 600)
        let alone = AtlasLogic.camera(focus: CGPoint(x: 700, y: 100), neighbours: [], free: free)
        #expect(abs(700 * alone.scale + alone.offset.width - 400) < 0.001)
        #expect(abs(100 * alone.scale + alone.offset.height - 300) < 0.001)

        let far = AtlasLogic.camera(focus: CGPoint(x: 400, y: 300), neighbours: [CGPoint(x: 1400, y: 300)], free: free)
        #expect(far.scale == 0.9)
        let near = AtlasLogic.camera(focus: CGPoint(x: 400, y: 300), neighbours: [CGPoint(x: 440, y: 320)], free: free)
        #expect(near.scale == 1.35)
    }

    @Test func untouchedProjectsSpreadEvenlyFromTheTop() {
        #expect(abs(AtlasLogic.defaultAngle(index: 0, count: 1) - Double.pi / 2) < 0.0001)
        let step = AtlasLogic.defaultAngle(index: 1, count: 4) - AtlasLogic.defaultAngle(index: 0, count: 4)
        #expect(abs(step - Double.pi / 2) < 0.0001)
        #expect(AtlasLogic.nodeRadius(weight: 0) < AtlasLogic.nodeRadius(weight: 30))
        #expect(AtlasLogic.nodeRadius(weight: 10_000) == 26)
    }

    // MARK: GitHub links

    @Test func gitHubLinksAreAcceptedInTheUsualShapes() {
        #expect(AtlasLogic.parseGitHub("github.com/estudio-sur/reservas")?.nameWithOwner == "estudio-sur/reservas")
        #expect(AtlasLogic.parseGitHub(" https://www.github.com/Estudio/App.git ")?.url == "https://github.com/Estudio/App")
        #expect(AtlasLogic.parseGitHub("https://github.com/a/b/tree/main/src")?.nameWithOwner == "a/b")
    }

    @Test func anythingElseIsRejected() {
        for input in ["", "reservas", "gitlab.com/a/b", "github.com/solo", "github.com/a/..", "github.com/a b/c",
                      "https://example.com/github.com/a/b", "github.com/a/b?x=<script>"] {
            #expect(AtlasLogic.parseGitHub(input) == nil, "\(input)")
        }
    }

    // MARK: Store

    @MainActor @Test func theStoreRemembersAcrossLaunches() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("atlas-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("workspace-atlas.json")
        let store = AtlasStore(file: file, logosDirectory: root.appendingPathComponent("logos"))
        store.setArea("  Clientes ", for: "a")
        store.setArea("clientes", for: "b")
        store.setAngle(1.25, for: "a")
        store.setPhrase("  Reservas para hoteles.  ", for: "a")
        store.confirm("b", "a")
        store.dismiss("a", "c")
        #expect(store.lastError == nil)

        let again = AtlasStore(file: file, logosDirectory: root.appendingPathComponent("logos"))
        #expect(again.data.areas == ["Clientes"])
        #expect(again.meta("a").area == "Clientes" && again.meta("b").area == "Clientes")
        #expect(again.meta("a").angle == 1.25)
        #expect(again.meta("a").phrase == "Reservas para hoteles.")
        #expect(again.data.confirmed == ["a|b"] && again.data.dismissed == ["a|c"])

        again.dismiss("a", "b")
        #expect(again.data.confirmed.isEmpty)
        again.confirm("a", "c")
        #expect(again.data.dismissed == ["a|b"] && again.data.confirmed == ["a|c"])
        again.removeArea("Clientes")
        again.setAngle(nil, for: "a"); again.setPhrase("", for: "a")
        #expect(again.data.areas.isEmpty && again.data.projects.isEmpty)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    @MainActor @Test func aCorruptFileStartsEmptyInsteadOfCrashing() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("atlas-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("workspace-atlas.json")
        try Data("{not json".utf8).write(to: file)
        #expect(AtlasStore(file: file, logosDirectory: root).data == AtlasData())
    }

    // MARK: Catalogue

    private var rows: [AtlasProject] {
        [AtlasProject(id: "a", name: "Árbol", meetings: 5, next: days(2), last: days(-1), area: "Clientes"),
         AtlasProject(id: "b", name: "Brisa", meetings: 0, last: days(-200), area: nil),
         AtlasProject(id: "c", name: "canela", meetings: 9, last: days(-10), area: "Productos")]
    }

    @Test func theCatalogueFiltersByTextAreaAndActivity() {
        typealias Catalog = AtlasCatalogView
        #expect(Catalog.filtered(rows, query: "arb", area: nil, activeThisMonth: false, now: now).map(\.id) == ["a"])
        #expect(Catalog.filtered(rows, query: "produ", area: nil, activeThisMonth: false, now: now).map(\.id) == ["c"])
        #expect(Catalog.filtered(rows, query: "", area: "Clientes", activeThisMonth: false, now: now).map(\.id) == ["a"])
        #expect(Catalog.filtered(rows, query: "", area: nil, activeThisMonth: true, now: now).map(\.id) == ["a", "c"])
    }

    @Test func sortingKeepsRowsWithoutAValueLast() {
        typealias Catalog = AtlasCatalogView
        #expect(Catalog.sorted(rows, by: .init(column: .meetings, ascending: false)).map(\.id) == ["c", "a", "b"])
        #expect(Catalog.sorted(rows, by: .init(column: .name, ascending: true)).map(\.id) == ["a", "b", "c"])
        #expect(Catalog.sorted(rows, by: .init(column: .next, ascending: true)).map(\.id) == ["a", "b", "c"])
        #expect(Catalog.sorted(rows, by: .init(column: .area, ascending: false)).map(\.id) == ["c", "a", "b"])
        #expect(Catalog.sorted(rows, by: .init(column: .last, ascending: true)).map(\.id) == ["b", "c", "a"])
    }

    @Test func aNarrowTableDropsItsLeastImportantColumnsFirst() {
        typealias Catalog = AtlasCatalogView
        #expect(Catalog.columns(fitting: 1200) == Catalog.Column.allCases)
        #expect(Catalog.columns(fitting: 1000) == Catalog.Column.allCases)
        #expect(Catalog.columns(fitting: 666) == [.name, .meetings, .actions, .next, .last])
        #expect(Catalog.columns(fitting: 200) == [.name])
    }

    // MARK: Window and popover

    @Test func aClickOutsideOnlyClosesAnIdleSignedInWindow() {
        func dismisses(sheet: Bool = false, child: Bool = false, modal: Bool = false, own: Bool = false,
                       signedIn: Bool = true, visible: Bool = true) -> Bool {
            WorkspaceWindowController.shouldDismissOnOutsideClick(
                visible: visible, miniaturized: false, hasSheet: sheet, hasChildWindows: child,
                modalRunning: modal, keyBelongsToWindow: own, signedIn: signedIn)
        }
        #expect(dismisses())
        #expect(!dismisses(sheet: true))      // new project, settings
        #expect(!dismisses(child: true))      // one of its own popovers
        #expect(!dismisses(modal: true))      // choosing a logo file
        #expect(!dismisses(own: true))        // a menu of its own took the keyboard
        #expect(!dismisses(signedIn: false))  // the browser has to take over to sign in
        #expect(!dismisses(visible: false))
    }

    @Test func emptyDaysOfTheWeekFoldIntoOneLine() {
        let week = (0..<7).map { days(Double($0)) }
        let busy: Set<Date> = [week[0], week[3]]
        let groups = PopoverWeekGroup.make(days: week) { !busy.contains($0) }
        #expect(groups.map(\.days.count) == [1, 2, 1, 3])
        #expect(groups.map(\.isEmpty) == [false, true, false, true])
        #expect(groups[3].first == week[4] && groups[3].last == week[6])
    }

    @Test func aCompanyDomainIsStoredTheWayTheClassifierReadsIt() {
        #expect(ProjectEditorView.cleanDomain(" EstudioSur.CL ") == "estudiosur.cl")
        #expect(ProjectEditorView.cleanDomain("ana@estudiosur.cl") == "estudiosur.cl")
        #expect(ProjectEditorView.cleanDomain("https://www.estudiosur.cl/equipo") == "estudiosur.cl")
        for input in ["", "estudio", "estudio sur.cl", ".cl", "a..cl", "sur.cl.", "gmail.com", "ana@Outlook.com"] {
            #expect(ProjectEditorView.cleanDomain(input) == nil, "\(input)")
        }
    }

    @Test func initialsStandInForAMissingLogo() {
        #expect(AtlasLogo.initials("Accurate") == "AC")
        #expect(AtlasLogo.initials("Viña Cousiño Macul") == "VC")
        #expect(AtlasLogo.initials("CIM UC") == "CU")
    }
}
