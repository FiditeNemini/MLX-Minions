import MinionsCore
import MinionsEngine
import MinionsPresentation
import SwiftUI

/// The Safety Monitor's map (monitor-map, D-066): the observer map's four arrangements drawn
/// natively from `MapGeometry`, fed by the app's own status events (`AppModel.mapPulses`). The
/// owner's view, so agents always show by name, and an agent with a flagged live task wears its
/// flag's colour. Clicking an agent opens its most recent task; clicking a moving pulse opens
/// the task it came from.
struct MonitorMapPanel: View {
    @Environment(AppModel.self) private var model
    @AppStorage("monitor.mapLayout") private var layoutName = MapLayout.columns.rawValue
    /// UAT 26 Nov: dragged nodes, per layout (JSON, `MapMoves`).
    @AppStorage("monitor.map.moves.columns") private var movesColumns = Data()
    @AppStorage("monitor.map.moves.orbit") private var movesOrbit = Data()
    @AppStorage("monitor.map.moves.noir") private var movesNoir = Data()
    @AppStorage("monitor.map.moves.transit") private var movesTransit = Data()
    @State private var viewport = MapViewport()
    @State private var size = CGSize.zero
    /// Opens a task in the monitor.
    let open: (UUID) -> Void

    private var layout: MapLayout { MapLayout(rawValue: layoutName) ?? .columns }

    /// UAT 26 Nov: the viewport fitted to the drawn nodes (their home places), not the canvas.
    private var fitted: Binding<MapViewport> {
        let content = MapGeometry(layout: layout, agents: model.agents.count).contentBounds()
        return Binding(
            get: {
                var v = viewport
                v.content = content
                return v
            },
            set: { viewport = $0 }
        )
    }

    private var moves: Binding<[String: CGPoint]> {
        let stored: Binding<Data> =
            switch layout {
            case .columns: $movesColumns
            case .orbit: $movesOrbit
            case .noir: $movesNoir
            case .transit: $movesTransit
            }
        return Binding(
            get: { MapMoves.decode(stored.wrappedValue) },
            set: { stored.wrappedValue = $0.isEmpty ? Data() : MapMoves.encode($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Layout", selection: $layoutName) {
                    ForEach(MapLayout.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .tweakTag("monitor.map.layout")
                Spacer(minLength: 8)
                MapZoomControls(viewport: fitted, size: size, moved: !moves.wrappedValue.isEmpty) {
                    viewport = MapViewport()
                    moves.wrappedValue = [:]
                }
            }
            MonitorMapCanvas(layout: layout, viewport: fitted, moves: moves, open: open)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipped()
                .onGeometryChange(for: CGSize.self) {
                    $0.size
                } action: {
                    size = $0
                }
                // UAT 26 Nov: on the map, where a narrow window can't squeeze it out.
                .overlay(alignment: .bottomLeading) {
                    Text(
                        "Drag to move a node or the map · pinch to zoom · click an agent for its latest task"
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .padding(6)
                    .allowsHitTesting(false)
                }
        }
        .padding(12)
        .tweakTag("monitor.map")
    }
}

/// Zoom out, the zoom level (click: fit), zoom in, and Reset Layout (fit and put every node back).
struct MapZoomControls: View {
    @Binding var viewport: MapViewport
    let size: CGSize
    let moved: Bool
    let reset: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button("Zoom Out", systemImage: "minus.magnifyingglass") { step(1 / 1.25) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(viewport.zoom <= MapViewport.zoomRange.lowerBound)
            Button("\(Int((viewport.zoom * 100).rounded()))%") { viewport = MapViewport() }
                .monospacedDigit()
                .help("Fit the map (⌘0)")
                .keyboardShortcut("0", modifiers: .command)
                .frame(minWidth: 44)
            Button("Zoom In", systemImage: "plus.magnifyingglass") { step(1.25) }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(viewport.zoom >= MapViewport.zoomRange.upperBound)
            Button("Reset Layout", systemImage: "arrow.counterclockwise") { reset() }
                .disabled(!moved && viewport.isHome)
                .help("Put every node back in its place and fit the map")
                .accessibilityIdentifier("map.reset")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .fixedSize()
        .tweakTag("map.zoom")
    }

    private func step(_ factor: CGFloat) {
        let centre = CGPoint(x: size.width / 2, y: size.height / 2)
        withAnimation(.easeOut(duration: 0.15)) {
            viewport = viewport.zoomed(to: viewport.zoom * factor, about: centre, in: size)
        }
    }
}

private struct MonitorMapCanvas: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let layout: MapLayout
    @Binding var viewport: MapViewport
    @Binding var moves: [String: CGPoint]
    let open: (UUID) -> Void
    /// What the drag in progress is doing: moving a node from its place, or panning from a pan.
    @State private var dragging: DragKind?
    @State private var pinchStart: MapViewport?

    private enum DragKind {
        case node(MapNode, from: CGPoint)
        case pan(from: CGSize)
    }

    private static let pulseSeconds = 0.9
    private static let flashSeconds = 0.9

    /// Shown agents in the app's order; the rest fold into `more`.
    private var agentIDs: [UUID] { model.agents.map(\.id) }
    private var geometry: MapGeometry {
        MapGeometry(layout: layout, agents: agentIDs.count, moved: MapMoves.nodes(moves, agentIDs: agentIDs))
    }

    private func node(for agentID: UUID) -> MapNode {
        guard let index = agentIDs.firstIndex(of: agentID), index < MapGeometry.maxAgents else {
            return .more
        }
        return .agent(index)
    }

    var body: some View {
        let geometry = geometry
        // Read here so the view observes them: the canvas closure runs at draw time.
        let _ = (model.mapPulses, model.tasks, model.flaggedTasks, model.agents)
        GeometryReader { proxy in
            TimelineView(.animation(minimumInterval: 1 / 30, paused: model.mapPulses.isEmpty)) { context in
                Canvas { canvas, size in
                    draw(in: &canvas, size: size, geometry: geometry, now: context.date)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture(coordinateSpace: .local) { location in click(location, size: proxy.size) }
            .gesture(drag(size: proxy.size, geometry: geometry))
            .simultaneousGesture(pinch(size: proxy.size))
        }
        .task {
            // Drop finished pulses, so the timeline pauses when nothing moves.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                let cutoff = Date().addingTimeInterval(-2)
                if model.mapPulses.contains(where: { $0.at < cutoff }) {
                    model.mapPulses.removeAll { $0.at < cutoff }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    // MARK: Move, pan and zoom (UAT 26 Nov)

    private func drag(size: CGSize, geometry: MapGeometry) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .local)
            .onChanged { value in
                if dragging == nil {
                    let start = viewport.canvasPoint(value.startLocation, in: size)
                    if let node = geometry.node(at: start), let at = geometry.positions[node] {
                        dragging = .node(node, from: at)
                    } else {
                        dragging = .pan(from: viewport.pan)
                    }
                }
                switch dragging {
                case .node(let node, let from):
                    let factor = viewport.transform(in: size).factor
                    guard factor > 0, let key = MapMoves.key(node, agentIDs: agentIDs) else { return }
                    let w = MapGeometry.size.width
                    let h = MapGeometry.size.height
                    moves[key] = CGPoint(
                        x: min(max(from.x + value.translation.width / factor, -w / 2), w * 1.5),
                        y: min(max(from.y + value.translation.height / factor, -h / 2), h * 1.5)
                    )
                case .pan(let from):
                    viewport.pan = CGSize(
                        width: from.width + value.translation.width,
                        height: from.height + value.translation.height
                    )
                case nil: break
                }
            }
            .onEnded { _ in dragging = nil }
    }

    private func pinch(size: CGSize) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let start = pinchStart ?? viewport
                if pinchStart == nil { pinchStart = start }
                let anchor = CGPoint(
                    x: value.startAnchor.x * size.width,
                    y: value.startAnchor.y * size.height
                )
                viewport = start.zoomed(to: start.zoom * value.magnification, about: anchor, in: size)
            }
            .onEnded { _ in pinchStart = nil }
    }

    // MARK: Click

    private func click(_ location: CGPoint, size: CGSize) {
        let point = canvasPoint(location, size: size)
        if case .agent(let index)? = geometry.node(at: point), index < agentIDs.count {
            let agent = agentIDs[index]
            let tasks = model.tasks.tasks.filter { $0.agentID == agent }
            if let task = tasks.first(where: { !$0.state.isTerminal }) ?? tasks.first { open(task.id) }
            return
        }
        // A pulse in flight: open the task it belongs to.
        let now = Date()
        for pulse in model.mapPulses.reversed() {
            guard let at = position(of: pulse, geometry: geometry, now: now) else { continue }
            if hypot(at.x - point.x, at.y - point.y) < 14 {
                open(pulse.event.taskID)
                return
            }
        }
    }

    // MARK: Coordinates

    private func scale(_ size: CGSize) -> (factor: CGFloat, offset: CGPoint) {
        viewport.transform(in: size)
    }

    private func canvasPoint(_ point: CGPoint, size: CGSize) -> CGPoint {
        viewport.canvasPoint(point, in: size)
    }

    // MARK: Drawing

    private func draw(in canvas: inout GraphicsContext, size: CGSize, geometry: MapGeometry, now: Date) {
        let (factor, offset) = scale(size)
        // Labels are drawn unscaled (UAT 25 Nov: scaled with the map they shrank out of reach).
        let labels = LabelLayer(context: canvas, factor: factor, offset: offset)
        canvas.translateBy(x: offset.x, y: offset.y)
        canvas.scaleBy(x: factor, y: factor)

        let live = model.tasks.tasks.filter { !$0.state.isTerminal }
        let hot = hotEdges(geometry: geometry, now: now)

        if layout == .noir {
            var grid = Path()
            for x in stride(from: 40.0, to: 1000, by: 40) {
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: 560))
            }
            for y in stride(from: 40.0, to: 560, by: 40) {
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: 1000, y: y))
            }
            canvas.stroke(grid, with: .color(.secondary.opacity(0.12)), lineWidth: 0.5)
        }

        // Edges.
        for (from, to) in geometry.edges {
            let path = Self.path(geometry.edge(from: from, to: to))
            let isHot = hot.contains(EdgeKey(from, to))
            switch layout {
            case .transit:
                canvas.stroke(
                    path,
                    with: .color(color(for: to).opacity(isHot ? 1 : 0.85)),
                    style: StrokeStyle(lineWidth: isHot ? 9 : 6, lineCap: .round, lineJoin: .round)
                )
            case .noir:
                canvas.stroke(
                    path,
                    with: .color(isHot ? theme.accent : .secondary.opacity(0.3)),
                    lineWidth: isHot ? 2.5 : 1.5
                )
            case .columns, .orbit:
                canvas.stroke(
                    path,
                    with: .color(isHot ? theme.accent : .secondary.opacity(0.45)),
                    lineWidth: 1.5
                )
            }
        }
        for (parent, child) in delegations(live: live) {
            let path = Self.path(geometry.edge(from: parent, to: child, delegation: true))
            canvas.stroke(
                path,
                with: .color(.secondary),
                style: StrokeStyle(lineWidth: layout == .transit ? 3 : 1.5, lineCap: .round, dash: [1, 7])
            )
        }

        // Nodes.
        let flashes = flashedNodes(geometry: geometry, now: now)
        let queued = live.filter { $0.state == .queued }.count
        drawNode(
            .queue,
            label: "Queue",
            sub: "\(queued) waiting",
            stroke: color(for: .queue),
            flash: flashes[.queue],
            in: &canvas,
            labels: labels,
            geometry: geometry
        )
        for node in geometry.agentNodes {
            let ids: [UUID]
            let label: String
            switch node {
            case .agent(let index):
                ids = [agentIDs[index]]
                label = model.agents[index].name
            default:
                ids = Array(agentIDs.dropFirst(MapGeometry.maxAgents))
                label = "+\(ids.count) more"
            }
            let mine = live.filter { ids.contains($0.agentID) }
            let running = mine.filter { $0.state == .running }.count
            let waiting = mine.filter { $0.state == .waiting }.count
            let flag = mine.compactMap { model.flaggedTasks[$0.id] }.max()
            let stroke: Color =
                flag?.color ?? (running > 0 ? theme.accent : waiting > 0 ? .yellow : .secondary)
            drawNode(
                node,
                label: label,
                sub: running > 0 ? "\(running) running" : waiting > 0 ? "waiting" : "idle",
                stroke: stroke,
                filled: layout == .noir && (running > 0 || waiting > 0 || flag != nil),
                flash: flashes[node],
                in: &canvas,
                labels: labels,
                geometry: geometry
            )
        }
        drawNode(
            .tools,
            label: "Tools",
            stroke: color(for: .tools),
            flash: nil,
            in: &canvas,
            labels: labels,
            geometry: geometry
        )
        drawNode(
            .artifacts,
            label: "Artifacts",
            stroke: color(for: .artifacts),
            flash: nil,
            in: &canvas,
            labels: labels,
            geometry: geometry
        )
        drawNode(
            .you,
            label: "You",
            stroke: color(for: .you),
            flash: nil,
            in: &canvas,
            labels: labels,
            geometry: geometry
        )

        // Pulses.
        guard !reduceMotion else { return }
        for pulse in model.mapPulses {
            guard let at = position(of: pulse, geometry: geometry, now: now) else { continue }
            let r: CGFloat = layout == .noir ? 5 : 7
            let dot = Path(ellipseIn: CGRect(x: at.x - r, y: at.y - r, width: 2 * r, height: 2 * r))
            canvas.fill(dot, with: .color(pulseColor(pulse)))
            if layout == .transit { canvas.stroke(dot, with: .color(theme.well), lineWidth: 2) }
        }
    }

    private func drawNode(
        _ node: MapNode,
        label: String,
        sub: String? = nil,
        stroke: Color,
        filled: Bool = false,
        flash: Color?,
        in canvas: inout GraphicsContext,
        labels: LabelLayer,
        geometry: MapGeometry
    ) {
        guard let center = geometry.positions[node] else { return }
        let r = geometry.radius(node)
        let circle = Path(ellipseIn: CGRect(x: center.x - r, y: center.y - r, width: 2 * r, height: 2 * r))
        canvas.fill(circle, with: .color(filled ? stroke : theme.well))
        if let flash { canvas.fill(circle, with: .color(flash.opacity(0.35))) }
        canvas.stroke(
            circle,
            with: .color(flash ?? stroke),
            lineWidth: layout == .transit ? (node.isService ? 5 : 3) : 2
        )
        labels.draw(node: node, label: label, sub: sub, at: center, radius: r, layout: layout, theme: theme)
    }

    // MARK: Pulses

    private func route(_ pulse: AppModel.RecordedPulse) -> MapPulse {
        let parentAgent = pulse.event.parentID.flatMap { model.tasks.task($0) }.map { node(for: $0.agentID) }
        return MapPulse.route(
            pulse.event.event,
            waitingOn: pulse.event.reason,
            agent: node(for: pulse.event.agentID),
            parentAgent: parentAgent
        )
    }

    private func duration(_ pulse: MapPulse) -> Double {
        pulse.kind == .flash ? Self.flashSeconds : layout == .transit ? 1.2 : Self.pulseSeconds
    }

    /// Where a moving pulse is now, or nil when it is a flash or has arrived.
    private func position(of recorded: AppModel.RecordedPulse, geometry: MapGeometry, now: Date) -> CGPoint? {
        let pulse = route(recorded)
        let t = now.timeIntervalSince(recorded.at) / duration(pulse)
        guard t >= 0, t <= 1, let edge = pulse.edge(in: geometry) else { return nil }
        let points = MapGeometry.polyline(edge.segments)
        return MapGeometry.point(along: points, at: edge.reversed ? 1 - t : t)
    }

    private struct EdgeKey: Hashable {
        var from: MapNode
        var to: MapNode
        init(_ from: MapNode, _ to: MapNode) {
            self.from = from
            self.to = to
        }
    }

    /// Edges lit by a pulse: always in Noir (its arcs light up) and when motion is reduced.
    private func hotEdges(geometry: MapGeometry, now: Date) -> Set<EdgeKey> {
        guard layout == .noir || layout == .transit || reduceMotion else { return [] }
        var keys = Set<EdgeKey>()
        for recorded in model.mapPulses {
            let pulse = route(recorded)
            guard pulse.kind != .flash, now.timeIntervalSince(recorded.at) <= duration(pulse) + 0.4 else {
                continue
            }
            keys.insert(EdgeKey(pulse.from, pulse.to))
            keys.insert(EdgeKey(pulse.to, pulse.from))
        }
        return keys
    }

    private func flashedNodes(geometry: MapGeometry, now: Date) -> [MapNode: Color] {
        var nodes: [MapNode: Color] = [:]
        for recorded in model.mapPulses {
            let pulse = route(recorded)
            let age = now.timeIntervalSince(recorded.at)
            if pulse.kind == .flash, age <= Self.flashSeconds {
                nodes[pulse.to] = recorded.event.state == .failed ? .red : theme.accent
            } else if reduceMotion, age <= Self.flashSeconds {
                nodes[pulse.to] = pulseColor(recorded)
            }
        }
        return nodes
    }

    private func pulseColor(_ recorded: AppModel.RecordedPulse) -> Color {
        switch route(recorded).kind {
        case .start: theme.accent
        case .tool: color(for: .tools)
        case .you: color(for: .you)
        case .artifact: color(for: .artifacts)
        case .delegate: .secondary
        case .flash: theme.accent
        }
    }

    private func color(for node: MapNode) -> Color {
        switch node {
        case .queue: .gray
        case .tools: .purple
        case .artifacts: .teal
        case .you: .blue
        case .agent, .more: .secondary
        }
    }

    private func delegations(live: [TaskRecord]) -> [(MapNode, MapNode)] {
        var pairs = Set<EdgeKey>()
        for task in live {
            guard let parentID = task.parentID, let parent = model.tasks.task(parentID) else { continue }
            let a = node(for: parent.agentID)
            let b = node(for: task.agentID)
            if a != b { pairs.insert(EdgeKey(a, b)) }
        }
        return pairs.map { ($0.from, $0.to) }
    }

    private static func path(_ segments: [MapSegment]) -> Path {
        var path = Path()
        for segment in segments {
            switch segment {
            case .move(let p): path.move(to: p)
            case .line(let p): path.addLine(to: p)
            case .quad(let p, let control): path.addQuadCurve(to: p, control: control)
            }
        }
        return path
    }

    private var accessibilitySummary: String {
        let live = model.tasks.tasks.filter { !$0.state.isTerminal }
        let running = live.filter { $0.state == .running }.count
        let queued = live.filter { $0.state == .queued }.count
        return "Map of \(model.agents.count) agents: \(running) tasks running, \(queued) queued."
    }
}

/// Map labels in screen points at a fixed, readable size: inside a node when it is big enough,
/// beside an agent in the column layouts, below otherwise; on a backdrop so lines don't cross
/// the text.
private struct LabelLayer {
    let context: GraphicsContext
    let factor: CGFloat
    let offset: CGPoint

    func draw(
        node: MapNode,
        label: String,
        sub: String?,
        at center: CGPoint,
        radius: CGFloat,
        layout: MapLayout,
        theme: Theme
    ) {
        let p = CGPoint(x: offset.x + center.x * factor, y: offset.y + center.y * factor)
        let r = radius * factor
        let isAgent: Bool =
            switch node {
            case .agent, .more: true
            default: false
            }
        if !layout.labelsOutside, r >= 28 {
            let fit = max(4, Int(2 * r / 6.8))
            let name = label.count > fit ? String(label.prefix(fit - 1)) + "…" : label
            context.draw(
                Text(verbatim: name).font(.system(size: 11, weight: .semibold)),
                at: CGPoint(x: p.x, y: p.y - (sub == nil ? 0 : 6))
            )
            if let sub {
                context.draw(
                    Text(verbatim: sub).font(.system(size: 9)).foregroundStyle(.secondary),
                    at: CGPoint(x: p.x, y: p.y + 7)
                )
            }
            return
        }
        let name = label.count > 22 ? String(label.prefix(21)) + "…" : label
        var text = Text(verbatim: name).font(.system(size: 11, weight: .medium))
        if let sub {
            text = text + Text(verbatim: "  " + sub).font(.system(size: 9)).foregroundStyle(.secondary)
        }
        let resolved = context.resolve(text)
        let size = resolved.measure(in: CGSize(width: 400, height: 40))
        let beside = isAgent && (layout == .columns || layout == .transit)
        let origin =
            beside
            ? CGPoint(x: p.x + r + 6, y: p.y - size.height / 2)
            : CGPoint(x: p.x - size.width / 2, y: p.y + r + 4)
        let box = CGRect(origin: origin, size: size).insetBy(dx: -4, dy: -1)
        context.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(theme.well.opacity(0.85)))
        context.draw(resolved, in: CGRect(origin: origin, size: size))
    }
}
