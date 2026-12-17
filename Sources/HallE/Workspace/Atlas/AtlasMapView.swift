import SwiftUI

/// The first thing the Workspace shows: the person's projects as a map, either
/// around them by how recent each one is, or grouped by the areas they define.
struct AtlasMapView: View {
    let board: AtlasBoard
    let selectedID: String?
    let onSelect: (String?) -> Void

    var body: some View {
        ZStack(alignment: .topLeading) {
            switch board.mapKind {
            case .orbit: AtlasOrbitView(board: board, selectedID: selectedID, onSelect: onSelect)
            case .areas: AtlasAreasView(board: board, selectedID: selectedID, onSelect: onSelect)
            }
            HStack(spacing: 10) {
                AtlasSegmented(options: AtlasBoard.MapKind.allCases, selection: Binding(get: { board.mapKind }, set: { kind in
                    withAnimation(Atlas.ease(0.4)) { board.mapKind = kind }
                })) { $0.title }
                if selectedID == nil && board.mapKind == .orbit { legend.transition(.opacity) }
            }
            .padding(.leading, 18).padding(.top, 14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Atlas.background)
    }

    private var legend: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                Rectangle().fill(Atlas.accent).frame(width: 18, height: 1.5)
                Text(PublicUICopy.text("Connected", "Conectados"))
            }
            HStack(spacing: 6) {
                Line().stroke(Atlas.faint, style: StrokeStyle(lineWidth: 1.2, dash: [3, 3])).frame(width: 18, height: 1.5)
                Text(PublicUICopy.text("Suggested", "Sugerida"))
            }
        }
        .font(Atlas.font(11.5)).foregroundStyle(Atlas.faint)
        .accessibilityElement(children: .combine)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path { var p = Path(); p.move(to: CGPoint(x: 0, y: rect.midY)); p.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)); return p }
    }
}

/// A compact segmented control in the Workspace style.
struct AtlasSegmented<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let active = option == selection
                Button { selection = option } label: {
                    Text(title(option)).font(Atlas.font(12.5, active ? .medium : .regular))
                        .foregroundStyle(active ? Atlas.text : Atlas.dim)
                        .padding(.horizontal, 10).frame(height: Atlas.controlHeight - 6)
                        .background(active ? Atlas.card : .clear, in: RoundedRectangle(cornerRadius: 5))
                        .shadow(color: active ? .black.opacity(0.12) : .clear, radius: 1, y: 0.5)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Atlas.field, in: RoundedRectangle(cornerRadius: Atlas.controlRadius))
    }
}

// MARK: - Tú al centro

struct AtlasOrbitView: View {
    let board: AtlasBoard
    let selectedID: String?
    let onSelect: (String?) -> Void
    @State private var dragging: [String: Double] = [:]
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct Geometry {
        var center: CGPoint
        var rx: [CGFloat]
        var ry: [CGFloat]
        func point(ring: AtlasRing, angle: Double) -> CGPoint {
            CGPoint(x: center.x + rx[ring.rawValue] * CGFloat(cos(angle)), y: center.y + ry[ring.rawValue] * CGFloat(sin(angle)))
        }
        func angle(ring: AtlasRing, at point: CGPoint) -> Double {
            Double(atan2((point.y - center.y) / ry[ring.rawValue], (point.x - center.x) / rx[ring.rawValue]))
        }
    }

    private func geometry(_ size: CGSize) -> Geometry {
        let k = min(size.width / 1000, size.height / 640)
        return Geometry(center: CGPoint(x: size.width / 2, y: size.height / 2 + 8 * k),
                        rx: [150, 275, 395].map { $0 * k }, ry: [92, 168, 240].map { $0 * k })
    }

    private func positions(_ projects: [AtlasProject], _ geometry: Geometry) -> [String: CGPoint] {
        var result: [String: CGPoint] = [:]
        for ring in AtlasRing.allCases {
            let members = projects.filter { $0.ring == ring }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            for (index, project) in members.enumerated() {
                let angle = dragging[project.id] ?? board.store.meta(project.id).angle
                    ?? AtlasLogic.defaultAngle(index: index, count: members.count)
                result[project.id] = geometry.point(ring: ring, angle: angle)
            }
        }
        return result
    }

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let geometry = geometry(size)
            let projects = board.projects
            let points = positions(projects, geometry)
            let edges = board.edges
            let neighbours = Set(edges.filter { selectedID.map($0.touches) ?? false }.map { $0.other(than: selectedID ?? "") })
            let camera = camera(size: size, points: points, neighbours: neighbours)
            ZStack {
                Color.clear.contentShape(Rectangle()).onTapGesture { onSelect(nil) }
                ZStack {
                    rings(geometry)
                    ForEach(edges) { edge in
                        if let a = points[edge.a], let b = points[edge.b] {
                            AtlasEdgeLine(from: a, to: b, towards: geometry.center, confirmed: edge.confirmed,
                                          state: selectedID == nil ? .idle : (edge.touches(selectedID ?? "") ? .focused : .hidden))
                                .id(edge.id + "·" + (selectedID ?? ""))
                        }
                    }
                    centre.position(geometry.center).opacity(selectedID == nil ? 1 : 0.45)
                    ForEach(projects) { project in
                        if let point = points[project.id] {
                            let dimmed = selectedID != nil && selectedID != project.id && !neighbours.contains(project.id)
                            AtlasNode(project: project, logo: board.store.logo(for: project.id),
                                      selected: selectedID == project.id, dimmed: dimmed)
                                .position(point)
                                .gesture(drag(project, geometry))
                                .onTapGesture { onSelect(selectedID == project.id ? nil : project.id) }
                                .accessibilityAction { onSelect(selectedID == project.id ? nil : project.id) }
                                .zIndex(selectedID == project.id ? 2 : 1)
                        }
                    }
                }
                .frame(width: size.width, height: size.height)
                .coordinateSpace(name: "atlas-orbit")
                .scaleEffect(camera.scale, anchor: .topLeading)
                .offset(camera.offset)
                .animation(reduceMotion ? nil : Atlas.ease(0.75), value: selectedID)
            }
            .clipped()
            .overlay { if projects.isEmpty { AtlasEmptyMap() } }
        }
    }

    private func camera(size: CGSize, points: [String: CGPoint], neighbours: Set<String>) -> (scale: CGFloat, offset: CGSize) {
        guard let selectedID, let focus = points[selectedID] else { return (1, .zero) }
        let free = CGRect(x: 0, y: 0, width: max(240, size.width - Atlas.sidebarWidth), height: size.height)
        return AtlasLogic.camera(focus: focus, neighbours: neighbours.compactMap { points[$0] }, free: free)
    }

    private func rings(_ geometry: Geometry) -> some View {
        ZStack {
            ForEach(AtlasRing.allCases, id: \.self) { ring in
                let rx = geometry.rx[ring.rawValue], ry = geometry.ry[ring.rawValue]
                Ellipse().stroke(Atlas.lineStrong, lineWidth: 1)
                    .frame(width: rx * 2, height: ry * 2).position(geometry.center)
                Text(ring.title.uppercased()).font(Atlas.font(10, .medium)).kerning(0.8).foregroundStyle(Atlas.faint)
                    .padding(.horizontal, 7).background(Atlas.background)
                    .position(x: geometry.center.x, y: geometry.center.y - ry)
                    .opacity(selectedID == nil ? 1 : 0)
            }
        }
        .allowsHitTesting(false)
    }

    private var centre: some View {
        Text(PublicUICopy.text("You", "Tú")).font(Atlas.font(13, .medium)).foregroundStyle(Atlas.primaryLabel)
            .frame(width: 46, height: 46).background(Atlas.primaryFill, in: Circle())
            .allowsHitTesting(false)
    }

    /// Dragging slides a project along its own ring; the place is remembered.
    private func drag(_ project: AtlasProject, _ geometry: Geometry) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("atlas-orbit"))
            .onChanged { value in dragging[project.id] = geometry.angle(ring: project.ring, at: value.location) }
            .onEnded { value in
                board.store.setAngle(geometry.angle(ring: project.ring, at: value.location), for: project.id)
                dragging[project.id] = nil
            }
    }
}

struct AtlasEmptyMap: View {
    var body: some View {
        VStack(spacing: 6) {
            Text(PublicUICopy.text("No projects yet", "Aún no hay proyectos")).font(Atlas.font(15, .medium))
            Text(PublicUICopy.text("Create your first project to see it here.", "Crea tu primer proyecto para verlo aquí."))
                .font(Atlas.font(13)).foregroundStyle(Atlas.dim)
        }
        .padding(.top, 150)
        .allowsHitTesting(false)
    }
}

/// One project on the map: its mark, sized by how much has happened in it, and its name.
struct AtlasNode: View {
    let project: AtlasProject
    let logo: NSImage?
    let selected: Bool
    let dimmed: Bool
    @State private var hovering = false

    var body: some View {
        let radius = AtlasLogic.nodeRadius(weight: project.weight)
        AtlasLogo(name: project.name, image: logo, size: radius * 2, round: true)
            .background(Atlas.background, in: Circle())
            .overlay(Circle().strokeBorder(selected ? Atlas.accent : (hovering ? Atlas.dim : .clear), lineWidth: selected ? 2 : 1))
            .shadow(color: .black.opacity(selected ? 0.28 : 0), radius: 10, y: 3)
            .overlay(alignment: .top) {
                Text(project.name).font(Atlas.font(11.5, selected ? .medium : .regular))
                    .foregroundStyle(selected ? Atlas.text : Atlas.dim).lineLimit(1).fixedSize()
                    .padding(.horizontal, 4).background(Atlas.background.opacity(0.85), in: Capsule())
                    .offset(y: radius * 2 + 4)
            }
            .scaleEffect(hovering && !selected ? 1.06 : 1)
            .opacity(dimmed ? 0.22 : 1)
            .animation(Atlas.ease(0.25), value: hovering)
            .contentShape(Circle().inset(by: -6))
            .onHover { hovering = $0 }
            .help(project.name)
            .accessibilityElement()
            .accessibilityLabel(project.name + ", " + project.ring.title)
            .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
    }
}

/// A connection between two projects. Confirmed ones are a solid accent line;
/// suggestions are dashed and faint until the person confirms them. When a
/// project is in focus its connections draw themselves in.
struct AtlasEdgeLine: View {
    enum Visibility { case idle, focused, hidden }
    let from: CGPoint
    let to: CGPoint
    let towards: CGPoint
    let confirmed: Bool
    let state: Visibility
    @State private var drawn: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let focused = state == .focused
        Curve(from: from, to: to, towards: towards)
            .trim(from: 0, to: focused ? drawn : 1)
            .stroke(confirmed ? Atlas.accent : Atlas.faint,
                    style: StrokeStyle(lineWidth: focused ? 1.6 : 1.1, lineCap: .round, dash: confirmed ? [] : [4, 4]))
            .opacity(opacity)
            .allowsHitTesting(false)
            .onAppear {
                guard focused else { return }
                if reduceMotion { drawn = 1 } else { withAnimation(Atlas.ease(0.9).delay(0.25)) { drawn = 1 } }
            }
    }

    private var opacity: Double {
        switch state {
        case .focused: confirmed ? 1 : 0.85
        case .idle: confirmed ? 0.55 : 0.3
        case .hidden: 0.05
        }
    }

    private struct Curve: Shape {
        var from: CGPoint, to: CGPoint, towards: CGPoint
        func path(in rect: CGRect) -> Path {
            var path = Path()
            path.move(to: from)
            let mid = CGPoint(x: (from.x + to.x) / 2, y: (from.y + to.y) / 2)
            // A gentle bow toward the middle of the map keeps lines off the rings.
            path.addQuadCurve(to: to, control: CGPoint(x: mid.x + (towards.x - mid.x) * 0.22, y: mid.y + (towards.y - mid.y) * 0.22))
            return path
        }
    }
}

// MARK: - Por áreas

private struct AtlasAnchorKey: PreferenceKey {
    static let defaultValue: [String: Anchor<CGPoint>] = [:]
    static func reduce(value: inout [String: Anchor<CGPoint>], nextValue: () -> [String: Anchor<CGPoint>]) {
        value.merge(nextValue()) { $1 }
    }
}

struct AtlasAreasView: View {
    let board: AtlasBoard
    let selectedID: String?
    let onSelect: (String?) -> Void
    @State private var addingArea = false
    @State private var newArea = ""
    @State private var target: String?
    private static let none = "\u{0}none"

    var body: some View {
        let projects = board.projects
        let areas = board.store.data.areas
        let unassigned = projects.filter { $0.area == nil || !areas.contains($0.area ?? "") }
        GeometryReader { proxy in
            let free = max(360, proxy.size.width - (selectedID == nil ? 0 : Atlas.sidebarWidth))
            HStack(alignment: .top, spacing: 12) {
                ForEach(areas, id: \.self) { area in
                    let members = projects.filter { $0.area == area }
                    column(title: area, key: area, members: members, removable: true)
                        .frame(minWidth: 150).layoutPriority(Double(max(members.count, 1)))
                        .frame(maxWidth: .infinity)
                }
                if !unassigned.isEmpty || areas.isEmpty {
                    column(title: PublicUICopy.text("No area", "Sin área"), key: Self.none, members: unassigned, removable: false)
                        .frame(minWidth: 150).layoutPriority(Double(max(unassigned.count, 1)))
                        .frame(maxWidth: .infinity)
                }
                newAreaColumn
            }
            .padding(.horizontal, 18).padding(.top, 58).padding(.bottom, 18)
            .frame(width: free, height: proxy.size.height, alignment: .topLeading)
            .overlayPreferenceValue(AtlasAnchorKey.self) { anchors in
                GeometryReader { inner in
                    ForEach(board.edges) { edge in
                        if let selectedID, edge.touches(selectedID), let a = anchors[edge.a], let b = anchors[edge.b] {
                            // Stop short of each circle: here the lines sit above the columns.
                            let ends = Self.shortened(inner[a], inner[b], by: 30)
                            AtlasEdgeLine(from: ends.0, to: ends.1,
                                          towards: CGPoint(x: (inner[a].x + inner[b].x) / 2, y: min(inner[a].y, inner[b].y) - 60),
                                          confirmed: edge.confirmed, state: .focused)
                                .id(edge.id + "·" + selectedID)
                        }
                    }
                }
                .allowsHitTesting(false)
            }
            .animation(Atlas.ease(0.6), value: selectedID)
            .animation(Atlas.ease(0.45), value: board.store.data)
        }
        .background(Color.clear.contentShape(Rectangle()).onTapGesture { onSelect(nil) })
        .overlay { if projects.isEmpty { AtlasEmptyMap() } }
    }

    static func shortened(_ a: CGPoint, _ b: CGPoint, by inset: CGFloat) -> (CGPoint, CGPoint) {
        let length = hypot(b.x - a.x, b.y - a.y)
        guard length > inset * 2.5 else { return (a, b) }
        let ux = (b.x - a.x) / length, uy = (b.y - a.y) / length
        return (CGPoint(x: a.x + ux * inset, y: a.y + uy * inset), CGPoint(x: b.x - ux * inset, y: b.y - uy * inset))
    }

    private func column(title: String, key: String, members: [AtlasProject], removable: Bool) -> some View {
        let neighbours = Set(board.edges.filter { selectedID.map($0.touches) ?? false }.map { $0.other(than: selectedID ?? "") })
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(title).font(Atlas.font(12.5, .medium)).lineLimit(1)
                Text("\(members.count)").font(Atlas.font(11.5)).monospacedDigit().foregroundStyle(Atlas.faint)
                Spacer(minLength: 0)
                if removable {
                    Menu {
                        Button(PublicUICopy.text("Delete this area", "Eliminar esta área"), role: .destructive) { board.store.removeArea(title) }
                    } label: { Image(systemName: "ellipsis").foregroundStyle(Atlas.faint) }
                        .atlasMenu()
                        .help(PublicUICopy.text("Area options", "Opciones del área"))
                }
            }
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: 6)], spacing: 30) {
                    ForEach(members.sorted { $0.weight > $1.weight }) { project in
                        let dimmed = selectedID != nil && selectedID != project.id && !neighbours.contains(project.id)
                        AtlasNode(project: project, logo: board.store.logo(for: project.id),
                                  selected: selectedID == project.id, dimmed: dimmed)
                            .anchorPreference(key: AtlasAnchorKey.self, value: .center) { [project.id: $0] }
                            .frame(height: 56)
                            .onTapGesture { onSelect(selectedID == project.id ? nil : project.id) }
                            .accessibilityAction { onSelect(selectedID == project.id ? nil : project.id) }
                            .draggable(project.id) {
                                AtlasLogo(name: project.name, image: board.store.logo(for: project.id), size: 40, round: true)
                            }
                    }
                }
                .padding(.top, 8).padding(.bottom, 26)
            }
            if members.isEmpty {
                Text(PublicUICopy.text("Drag a project here", "Arrastra un proyecto aquí"))
                    .font(Atlas.font(12)).foregroundStyle(Atlas.faint).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(12)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(target == key ? Atlas.hover : Atlas.top.opacity(0.55), in: RoundedRectangle(cornerRadius: Atlas.boxRadius))
        .overlay(RoundedRectangle(cornerRadius: Atlas.boxRadius).strokeBorder(target == key ? Atlas.accent : Atlas.line, lineWidth: 1))
        .dropDestination(for: String.self) { ids, _ in
            guard let id = ids.first, board.project(id) != nil else { return false }
            board.store.setArea(key == Self.none ? nil : key, for: id)
            return true
        } isTargeted: { inside in target = inside ? key : (target == key ? nil : target) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(title)
    }

    private var newAreaColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            if addingArea {
                AtlasField(prompt: PublicUICopy.text("Area name", "Nombre del área"), text: $newArea) { commitArea() }
                HStack(spacing: 6) {
                    Button(PublicUICopy.text("Add", "Agregar")) { commitArea() }.buttonStyle(AtlasButtonStyle(kind: .primary))
                        .disabled(newArea.trimmingCharacters(in: .whitespaces).isEmpty)
                    Button(L10n.text("common.cancel")) { addingArea = false; newArea = "" }.buttonStyle(AtlasButtonStyle(kind: .ghost))
                }
            } else {
                Button { addingArea = true } label: {
                    Label(PublicUICopy.text("New area", "Nueva área"), systemImage: "plus")
                }
                .buttonStyle(AtlasButtonStyle(kind: .ghost))
            }
        }
        .frame(width: addingArea ? 190 : 110, alignment: .leading)
    }

    private func commitArea() {
        if board.store.addArea(newArea) != nil { newArea = ""; addingArea = false }
    }
}
