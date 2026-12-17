import SwiftUI

/// The second view: every project in a sortable table, with the numbers that
/// tell how alive each one is. A row opens the same sheet as the map.
struct AtlasCatalogView: View {
    let board: AtlasBoard
    let selectedID: String?
    let onSelect: (String?) -> Void
    @State private var query = ""
    @State private var area: String?
    @State private var activeThisMonth = false
    @State private var sort = Sort(column: .last, ascending: false)
    @State private var hovered: String?

    enum Column: String, CaseIterable, Identifiable {
        case name, area, meetings, transcripts, actions, people, next, last
        var id: String { rawValue }
        var title: String {
            switch self {
            case .name: PublicUICopy.text("Project", "Proyecto")
            case .area: PublicUICopy.text("Area", "Área")
            case .meetings: PublicUICopy.text("Meetings", "Reuniones")
            case .transcripts: PublicUICopy.text("Transcripts", "Transcripciones")
            case .actions: PublicUICopy.text("To-dos", "Pendientes")
            case .people: PublicUICopy.text("People", "Personas")
            case .next: PublicUICopy.text("Next meeting", "Próxima reunión")
            case .last: PublicUICopy.text("Last activity", "Última actividad")
            }
        }
        var numeric: Bool { [.meetings, .transcripts, .actions, .people].contains(self) }
        /// Sized for the longer of the two languages ("TRANSCRIPCIONES", "ÚLTIMA ACTIVIDAD").
        var width: CGFloat? {
            switch self {
            case .name: nil
            case .area: 104
            case .meetings: 98
            case .actions: 104
            case .people: 94
            case .transcripts: 136
            case .next: 142
            case .last: 146
            }
        }
        /// Which columns give way first when the table is narrow (the sheet is open, a small window).
        var priority: Int {
            switch self {
            case .name: 0
            case .last: 1
            case .meetings: 2
            case .actions: 3
            case .next: 4
            case .transcripts: 5
            case .people: 6
            case .area: 7
            }
        }
    }

    /// The columns that fit in `width`, in their usual order. The name always stays and keeps room to be read.
    static func columns(fitting width: CGFloat, nameMinimum: CGFloat = 160) -> [Column] {
        var used = nameMinimum + 16
        var kept: Set<Column> = [.name]
        for column in Column.allCases.sorted(by: { $0.priority < $1.priority }) where column != .name {
            guard let needed = column.width, used + needed <= width else { continue }
            used += needed
            kept.insert(column)
        }
        return Column.allCases.filter(kept.contains)
    }

    struct Sort: Equatable { var column: Column; var ascending: Bool }

    static func filtered(_ projects: [AtlasProject], query: String, area: String?, activeThisMonth: Bool, now: Date = Date()) -> [AtlasProject] {
        let needle = AtlasLogic.normalize(query.trimmingCharacters(in: .whitespacesAndNewlines))
        return projects.filter { project in
            if !needle.isEmpty, !AtlasLogic.normalize(project.name).contains(needle),
               !AtlasLogic.normalize(project.area ?? "").contains(needle) { return false }
            if let area, project.area != area { return false }
            if activeThisMonth {
                let recent = project.last.map { now.timeIntervalSince($0) <= AtlasLogic.nowWindow } ?? false
                if !recent && project.next == nil { return false }
            }
            return true
        }
    }

    static func sorted(_ projects: [AtlasProject], by sort: Sort) -> [AtlasProject] {
        func name(_ a: AtlasProject, _ b: AtlasProject) -> Bool { a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending }
        /// Rows without a value always go last, whichever way the column is sorted.
        func optional<T: Comparable>(_ a: T?, _ b: T?, _ x: AtlasProject, _ y: AtlasProject) -> Bool {
            switch (a, b) {
            case let (a?, b?): a == b ? name(x, y) : (sort.ascending ? a < b : a > b)
            case (_?, nil): true
            case (nil, _?): false
            case (nil, nil): name(x, y)
            }
        }
        func number(_ a: Int, _ b: Int, _ x: AtlasProject, _ y: AtlasProject) -> Bool {
            a == b ? name(x, y) : (sort.ascending ? a < b : a > b)
        }
        return projects.sorted { x, y in
            switch sort.column {
            case .name: sort.ascending ? name(x, y) : name(y, x)
            case .area: optional(x.area?.lowercased(), y.area?.lowercased(), x, y)
            case .meetings: number(x.meetings, y.meetings, x, y)
            case .transcripts: number(x.transcripts, y.transcripts, x, y)
            case .actions: number(x.openActions, y.openActions, x, y)
            case .people: number(x.people, y.people, x, y)
            case .next: optional(x.next, y.next, x, y)
            case .last: optional(x.last, y.last, x, y)
            }
        }
    }

    var body: some View {
        let all = board.projects
        let rows = Self.sorted(Self.filtered(all, query: query, area: area, activeThisMonth: activeThisMonth), by: sort)
        GeometryReader { proxy in
        let width = proxy.size.width - (selectedID == nil ? 0 : Atlas.sidebarWidth)
        let columns = Self.columns(fitting: width)
        VStack(spacing: 0) {
            filters(shown: rows.count, total: all.count)
            AtlasHairline()
            header(columns)
            AtlasHairline()
            if rows.isEmpty {
                VStack(spacing: 6) {
                    Text(all.isEmpty ? PublicUICopy.text("No projects yet", "Aún no hay proyectos")
                                     : PublicUICopy.text("No project matches", "Ningún proyecto coincide"))
                        .font(Atlas.font(14, .medium))
                    if !all.isEmpty {
                        Button(PublicUICopy.text("Clear filters", "Quitar filtros")) { query = ""; area = nil; activeThisMonth = false }
                            .buttonStyle(AtlasButtonStyle())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(rows) { project in
                            row(project, columns)
                            AtlasHairline()
                        }
                    }
                }
            }
        }
        .frame(width: max(0, width), height: proxy.size.height, alignment: .topLeading)
        .frame(maxWidth: .infinity, alignment: .leading)
        }
        .animation(Atlas.ease(0.5), value: selectedID)
        .background(Atlas.background)
        .font(Atlas.font(13)).foregroundStyle(Atlas.text)
    }

    private func filters(shown: Int, total: Int) -> some View {
        HStack(spacing: 10) {
            AtlasField(prompt: PublicUICopy.text("Search projects", "Buscar proyecto"), text: $query, symbol: "magnifyingglass")
                .frame(width: 230)
            Menu {
                Button(PublicUICopy.text("All areas", "Todas las áreas")) { area = nil }
                if !board.store.data.areas.isEmpty { Divider() }
                ForEach(board.store.data.areas, id: \.self) { name in Button(name) { area = name } }
            } label: {
                HStack(spacing: 5) {
                    Text(area ?? PublicUICopy.text("All areas", "Todas las áreas"))
                    Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
                }
                .font(Atlas.font(12.5)).foregroundStyle(Atlas.text)
                .padding(.horizontal, 10).frame(height: Atlas.controlHeight)
                .overlay(RoundedRectangle(cornerRadius: Atlas.controlRadius).strokeBorder(Atlas.lineStrong, lineWidth: 1))
            }
            .atlasMenu()
            Button { activeThisMonth.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: activeThisMonth ? "checkmark.square.fill" : "square")
                        .foregroundStyle(activeThisMonth ? Atlas.accent : Atlas.faint)
                    Text(PublicUICopy.text("Active this month", "Con actividad este mes"))
                }
                .font(Atlas.font(12.5)).frame(height: Atlas.controlHeight).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(activeThisMonth ? .isSelected : [])
            Spacer()
            Text(shown == total ? PublicUICopy.text("\(total) projects", "\(total) proyectos")
                                : PublicUICopy.text("\(shown) of \(total) projects", "\(shown) de \(total) proyectos"))
                .font(Atlas.font(12)).monospacedDigit().foregroundStyle(Atlas.faint)
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
    }

    private func header(_ columns: [Column]) -> some View {
        HStack(spacing: 0) {
            ForEach(columns) { column in
                let active = sort.column == column
                Button {
                    sort = active ? Sort(column: column, ascending: !sort.ascending)
                                  : Sort(column: column, ascending: column == .name || column == .area || column == .next)
                } label: {
                    HStack(spacing: 4) {
                        if column.numeric { Spacer(minLength: 0) }
                        Text(column.title.uppercased()).font(Atlas.font(10, .medium)).kerning(0.3).lineLimit(1).fixedSize()
                        // The arrows are always there, so a header reads as something to click.
                        VStack(spacing: 1) {
                            Image(systemName: "arrowtriangle.up.fill").opacity(active && sort.ascending ? 1 : 0.32)
                            Image(systemName: "arrowtriangle.down.fill").opacity(active && !sort.ascending ? 1 : 0.32)
                        }
                        .font(.system(size: 5.5))
                        if !column.numeric { Spacer(minLength: 0) }
                    }
                    .foregroundStyle(active ? Atlas.text : Atlas.faint)
                    .padding(.horizontal, 10).frame(height: 30).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .frame(width: column.width).frame(maxWidth: column.width == nil ? .infinity : nil)
                .help(PublicUICopy.text("Sort by ", "Ordenar por ") + column.title.lowercased())
                .accessibilityLabel(column.title)
                .accessibilityValue(active ? (sort.ascending ? PublicUICopy.text("ascending", "ascendente")
                                                             : PublicUICopy.text("descending", "descendente")) : "")
            }
        }
        .padding(.horizontal, 8)
        .background(Atlas.top)
    }

    private func row(_ project: AtlasProject, _ columns: [Column]) -> some View {
        let locale = AppLanguageStore.shared.locale
        let selected = selectedID == project.id
        return Button { onSelect(selected ? nil : project.id) } label: {
            HStack(spacing: 0) {
                HStack(spacing: 9) {
                    AtlasLogo(name: project.name, image: board.store.logo(for: project.id), size: 22)
                    Text(project.name).font(Atlas.font(13, .medium)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10).frame(maxWidth: .infinity)
                ForEach(columns.filter { $0 != .name }) { column in
                    switch column {
                    case .name: EmptyView()
                    case .area: cell(project.area ?? "—", .area, faint: project.area == nil)
                    case .meetings: cell(count(project.meetings), .meetings, faint: project.meetings == 0)
                    case .transcripts: cell(count(project.transcripts), .transcripts, faint: project.transcripts == 0)
                    case .actions: cell(count(project.openActions), .actions, faint: project.openActions == 0)
                    case .people: cell(count(project.people), .people, faint: project.people == 0)
                    case .next:
                        cell(project.next.map { $0.formatted(.dateTime.day().month(.abbreviated).hour().minute().locale(locale)) } ?? "—",
                             .next, faint: project.next == nil, accent: project.next != nil)
                    case .last:
                        cell(project.last.map { $0.formatted(.relative(presentation: .named).locale(locale)) } ?? "—", .last, faint: project.last == nil)
                    }
                }
            }
            .padding(.horizontal, 8).frame(height: 38)
            .background(selected ? Atlas.selected : (hovered == project.id ? Atlas.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 ? project.id : (hovered == project.id ? nil : hovered) }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func count(_ value: Int) -> String { value == 0 ? "—" : "\(value)" }

    private func cell(_ text: String, _ column: Column, faint: Bool, accent: Bool = false) -> some View {
        Text(text).font(Atlas.font(12.5)).monospacedDigit().lineLimit(1)
            .foregroundStyle(faint ? Atlas.faint : (accent ? Atlas.accentText : Atlas.dim))
            .frame(maxWidth: .infinity, alignment: column.numeric ? .trailing : .leading)
            .padding(.horizontal, 10).frame(width: column.width)
    }
}
