import CoreGraphics
import Foundation
import MinionsCore

// Safety monitor slice 2 (monitor-map, D-066): the observer map's model and four arrangements
// (D-060/D-063: Columns, Orbit, Noir, Transit), ported from the observer page's SVG script to
// native geometry so the app can draw it with SwiftUI and hit-test it. Pure: positions, edge
// shapes, points along an edge, which node a click lands on, and which pulse a status event makes.
// Everything is in a fixed 1000 × 560 canvas the view scales to fit.

public enum MapLayout: String, CaseIterable, Identifiable, Sendable {
    case columns, orbit, noir, transit

    public var id: String { rawValue }
    public var title: String { rawValue.capitalized }
    /// Noir and Transit draw small stations with labels outside; the others big labelled circles.
    public var labelsOutside: Bool { self == .noir || self == .transit }
}

public enum MapNode: Hashable, Sendable {
    case queue
    /// The agent at this index of the shown agents.
    case agent(Int)
    /// Agents beyond `MapGeometry.maxAgents`, drawn as one node.
    case more
    case tools, artifacts, you

    /// The destination class of an edge into this node (Transit colours lines by it).
    public var isService: Bool {
        switch self {
        case .queue, .tools, .artifacts, .you: true
        case .agent, .more: false
        }
    }
}

public enum MapSegment: Equatable, Sendable {
    case move(CGPoint)
    case line(CGPoint)
    case quad(CGPoint, control: CGPoint)
}

public struct MapGeometry: Equatable, Sendable {
    public static let size = CGSize(width: 1000, height: 560)
    public static let maxAgents = 8

    public let layout: MapLayout
    public let agentCount: Int
    public let more: Bool
    public let positions: [MapNode: CGPoint]

    /// `agents` is how many agents there are; at most `maxAgents` are shown, the rest as `more`.
    /// `moved` (UAT 26 Nov) holds nodes the user dragged elsewhere: they replace the layout's
    /// places for nodes that are shown (others are ignored); edges follow them.
    public init(layout: MapLayout, agents: Int, moved: [MapNode: CGPoint] = [:]) {
        self.layout = layout
        agentCount = max(0, min(agents, Self.maxAgents))
        more = agents > Self.maxAgents
        var positions = Self.place(
            layout,
            agentNodes: (0..<agentCount).map(MapNode.agent) + (more ? [.more] : [])
        )
        for (node, point) in moved where positions[node] != nil && point.x.isFinite && point.y.isFinite {
            positions[node] = point
        }
        self.positions = positions
    }

    /// UAT 26 Nov: the box around every node's home place plus `margin` (room for circles and
    /// labels), so the view can fit what is drawn rather than the whole canvas. Moves are left
    /// out on purpose: the fit stays still while a node is dragged.
    public func contentBounds(margin: CGFloat = 100) -> CGRect {
        let homes = Self.place(layout, agentNodes: agentNodes).values
        guard let first = homes.first else { return CGRect(origin: .zero, size: Self.size) }
        var box = CGRect(origin: first, size: .zero)
        for p in homes { box = box.union(CGRect(origin: p, size: .zero)) }
        return box.insetBy(dx: -margin, dy: -margin)
    }

    /// The layout's own place for `node`, ignoring moves.
    public func home(of node: MapNode) -> CGPoint? {
        Self.place(layout, agentNodes: agentNodes)[node]
    }

    public var agentNodes: [MapNode] { (0..<agentCount).map(MapNode.agent) + (more ? [.more] : []) }

    /// queue → each agent, then each agent → tools, artifacts and you (the observer's order).
    public var edges: [(from: MapNode, to: MapNode)] {
        agentNodes.map { (MapNode.queue, $0) }
            + [MapNode.tools, .artifacts, .you].flatMap { target in agentNodes.map { ($0, target) } }
    }

    // MARK: Placement

    private static func place(_ layout: MapLayout, agentNodes list: [MapNode]) -> [MapNode: CGPoint] {
        var p: [MapNode: CGPoint] = [:]
        let n = list.count
        switch layout {
        case .orbit:
            p[.queue] = CGPoint(x: 500, y: 280)
            for (i, id) in list.enumerated() {
                let t = -Double.pi / 2 + 2 * Double.pi * Double(i) / Double(max(1, n))
                p[id] = CGPoint(x: 500 + 190 * cos(t), y: 280 + 190 * sin(t))
            }
            p[.tools] = CGPoint(x: 120, y: 90)
            p[.artifacts] = CGPoint(x: 880, y: 90)
            p[.you] = CGPoint(x: 880, y: 470)
        case .noir:
            // Agents scattered across the middle like cities on a night map (fixed, not random).
            p[.queue] = CGPoint(x: 110, y: 300)
            for (i, id) in list.enumerated() {
                let x = n == 1 ? 480 : 300 + 380 * Double(i) / Double(n - 1)
                let y = 300 + (i % 2 == 1 ? 1 : -1) * (70 + 45 * Double((i * 7) % 3))
                p[id] = CGPoint(x: x, y: y)
            }
            p[.tools] = CGPoint(x: 870, y: 110)
            p[.artifacts] = CGPoint(x: 900, y: 300)
            p[.you] = CGPoint(x: 870, y: 490)
        case .transit:
            p[.queue] = CGPoint(x: 90, y: 280)
            let gap = min(100, 440 / Double(max(1, n - 1)))
            let top = 280 - gap * Double(n - 1) / 2
            for (i, id) in list.enumerated() { p[id] = CGPoint(x: 400, y: top + gap * Double(i)) }
            p[.tools] = CGPoint(x: 870, y: 110)
            p[.artifacts] = CGPoint(x: 870, y: 280)
            p[.you] = CGPoint(x: 870, y: 450)
        case .columns:
            p[.queue] = CGPoint(x: 110, y: 280)
            let gap = min(110, 440 / Double(max(1, n - 1)))
            let top = 280 - gap * Double(n - 1) / 2
            for (i, id) in list.enumerated() { p[id] = CGPoint(x: 500, y: top + gap * Double(i)) }
            p[.tools] = CGPoint(x: 880, y: 120)
            p[.artifacts] = CGPoint(x: 880, y: 280)
            p[.you] = CGPoint(x: 880, y: 440)
        }
        return p
    }

    // MARK: Sizes

    /// Agent circles shrink when many share a column, so neighbours never overlap.
    public func radius(_ node: MapNode) -> CGFloat {
        let outside = layout.labelsOutside
        switch node {
        case .queue: return outside ? 15 : 52
        case .tools, .artifacts, .you: return outside ? 14 : 44
        case .agent, .more:
            if outside { return 9 }
            var spacing: CGFloat = 200
            let ids = agentNodes
            for i in ids.indices.dropFirst() {
                if let a = positions[ids[i - 1]], let b = positions[ids[i]] {
                    spacing = min(spacing, hypot(a.x - b.x, a.y - b.y))
                }
            }
            return max(22, min(40, spacing / 2 - 4))
        }
    }

    // MARK: Edges

    /// Lane offsets for Transit's service lines, so they run in parallel like metro lines.
    private static func lane(_ node: MapNode) -> CGFloat {
        switch node {
        case .tools: -7
        case .you: 7
        default: 0
        }
    }

    /// An edge's shape from `a` to `b` in this layout (a pulse may run it either way).
    public func edge(from a: MapNode, to b: MapNode, delegation: Bool = false) -> [MapSegment] {
        guard let p = positions[a], let q = positions[b] else { return [] }
        if delegation {
            if layout == .transit {
                let x = min(p.x, q.x) - 46
                return [
                    .move(p), .line(CGPoint(x: x, y: p.y)), .line(CGPoint(x: x, y: q.y)), .line(q),
                ]
            }
            let bow: CGFloat = layout == .orbit ? 0.35 : 0
            let control = CGPoint(
                x: (p.x + q.x) / 2 - (bow != 0 ? (p.y - q.y) * bow : 70 + abs(p.y - q.y) * 0.25),
                y: (p.y + q.y) / 2 + (bow != 0 ? (p.x - q.x) * bow : 0)
            )
            return [.move(p), .quad(q, control: control)]
        }
        switch layout {
        case .noir:
            let d = hypot(q.x - p.x, q.y - p.y)
            return [.move(p), .quad(q, control: CGPoint(x: (p.x + q.x) / 2, y: (p.y + q.y) / 2 - d * 0.28))]
        case .transit:
            let dy = abs(q.y - p.y)
            let dx = abs(q.x - p.x)
            if dy < 1 || dx <= dy { return [.move(p), .line(q)] }
            if a == .queue {
                // Queue lines turn 45° near the queue, then run level into the agent.
                return [.move(p), .line(CGPoint(x: p.x + dy, y: q.y)), .line(q)]
            }
            // Service lines run level from the agent on their lane and turn 45° into the station.
            let y = p.y + Self.lane(b)
            return [
                .move(p), .line(CGPoint(x: p.x, y: y)), .line(CGPoint(x: q.x - abs(q.y - y), y: y)), .line(q),
            ]
        case .columns, .orbit:
            return [.move(p), .line(q)]
        }
    }

    // MARK: Points along an edge

    /// The edge as points (quadratic curves sampled), for drawing pulses along it.
    public static func polyline(_ segments: [MapSegment], samples: Int = 16) -> [CGPoint] {
        var points: [CGPoint] = []
        for segment in segments {
            switch segment {
            case .move(let p): points.append(p)
            case .line(let p): points.append(p)
            case .quad(let end, let c):
                guard let start = points.last else {
                    points.append(end)
                    continue
                }
                for step in 1...max(1, samples) {
                    let t = CGFloat(step) / CGFloat(max(1, samples))
                    let u = 1 - t
                    points.append(
                        CGPoint(
                            x: u * u * start.x + 2 * u * t * c.x + t * t * end.x,
                            y: u * u * start.y + 2 * u * t * c.y + t * t * end.y
                        )
                    )
                }
            }
        }
        return points
    }

    /// The point `fraction` (0...1) of the way along `points` by length.
    public static func point(along points: [CGPoint], at fraction: CGFloat) -> CGPoint {
        guard let first = points.first else { return .zero }
        guard points.count > 1 else { return first }
        let lengths = zip(points, points.dropFirst()).map { hypot($1.x - $0.x, $1.y - $0.y) }
        let total = lengths.reduce(0, +)
        guard total > 0 else { return first }
        var remaining = max(0, min(1, fraction)) * total
        for (i, length) in lengths.enumerated() {
            if remaining <= length, length > 0 {
                let t = remaining / length
                let a = points[i]
                let b = points[i + 1]
                return CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
            }
            remaining -= length
        }
        return points[points.count - 1]
    }

    // MARK: Hit testing

    /// The node under `point` (canvas coordinates), allowing `slop` beyond its circle.
    public func node(at point: CGPoint, slop: CGFloat = 8) -> MapNode? {
        positions
            .map { (node: $0.key, distance: hypot($0.value.x - point.x, $0.value.y - point.y)) }
            .filter { $0.distance <= radius($0.node) + slop }
            .min { $0.distance < $1.distance }?.node
    }
}

// MARK: - Pulses

/// What a recorded status event draws: a dot along an edge, or a flash on a node. At most one per
/// event, and nothing that wasn't recorded (the observer's rule).
public struct MapPulse: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case start, tool, you, artifact, delegate
        /// A flash on one node (`from == to`): queued, finished, interrupted, model wait.
        case flash
    }

    public var from: MapNode
    public var to: MapNode
    public var kind: Kind

    public init(from: MapNode, to: MapNode, kind: Kind) {
        self.from = from
        self.to = to
        self.kind = kind
    }

    /// `agent` is the event's agent node; `parentAgent` the delegating task's agent node, if any.
    public static func route(
        _ event: StatusEventKind,
        waitingOn: WaitReason?,
        agent: MapNode,
        parentAgent: MapNode?
    )
        -> MapPulse
    {
        switch event {
        case .queued:
            if let parentAgent, parentAgent != agent {
                return MapPulse(from: parentAgent, to: agent, kind: .delegate)
            }
            return MapPulse(from: .queue, to: .queue, kind: .flash)
        case .started, .resumed, .followUp: return MapPulse(from: .queue, to: agent, kind: .start)
        case .tool: return MapPulse(from: agent, to: .tools, kind: .tool)
        case .toolResult: return MapPulse(from: .tools, to: agent, kind: .tool)
        case .waiting:
            return waitingOn == .user
                ? MapPulse(from: agent, to: .you, kind: .you) : MapPulse(from: agent, to: agent, kind: .flash)
        case .question: return MapPulse(from: agent, to: .you, kind: .you)
        case .answered: return MapPulse(from: .you, to: agent, kind: .you)
        case .artifactStaged: return MapPulse(from: agent, to: .artifacts, kind: .artifact)
        case .applied: return MapPulse(from: .artifacts, to: .you, kind: .artifact)
        case .finished, .interrupted: return MapPulse(from: agent, to: agent, kind: .flash)
        }
    }

    /// The edge this pulse runs along and whether it runs it backwards (edges are stored one way:
    /// queue → agent → service; a delegation runs parent → child).
    public func edge(in geometry: MapGeometry) -> (segments: [MapSegment], reversed: Bool)? {
        guard kind != .flash, from != to else { return nil }
        if kind == .delegate { return (geometry.edge(from: from, to: to, delegation: true), false) }
        if geometry.edges.contains(where: { $0.from == from && $0.to == to }) {
            return (geometry.edge(from: from, to: to), false)
        }
        if geometry.edges.contains(where: { $0.from == to && $0.to == from }) {
            return (geometry.edge(from: to, to: from), true)
        }
        // artifacts → you is not a drawn edge: a straight run.
        guard let p = geometry.positions[from], let q = geometry.positions[to] else { return nil }
        return ([.move(p), .line(q)], false)
    }
}

// MARK: - Viewport

/// UAT 26 Nov: how the map is zoomed and panned. At zoom 1 and no pan the canvas fits the view,
/// centred (as before); zooming keeps the point under the pointer where it is.
public struct MapViewport: Equatable, Sendable {
    public static let zoomRange: ClosedRange<CGFloat> = 0.4...4

    public var zoom: CGFloat
    /// Screen points the content's centre is moved from the view's centre.
    public var pan: CGSize
    /// The part of the canvas that zoom 1 fits to the view (default: all of it).
    public var content: CGRect

    public init(
        zoom: CGFloat = 1,
        pan: CGSize = .zero,
        content: CGRect = CGRect(origin: .zero, size: MapGeometry.size)
    ) {
        self.zoom = min(max(zoom, Self.zoomRange.lowerBound), Self.zoomRange.upperBound)
        self.pan = pan
        self.content =
            content.width > 0 && content.height > 0 ? content : CGRect(origin: .zero, size: MapGeometry.size)
    }

    public var isHome: Bool { zoom == 1 && pan == .zero }

    /// Canvas units to screen points, and where the canvas origin lands, in a view of `size`.
    public func transform(in size: CGSize) -> (factor: CGFloat, offset: CGPoint) {
        let fit = min(size.width / content.width, size.height / content.height)
        let factor = max(0, fit) * zoom
        let offset = CGPoint(
            x: size.width / 2 + pan.width - content.midX * factor,
            y: size.height / 2 + pan.height - content.midY * factor
        )
        return (factor, offset)
    }

    public func canvasPoint(_ screen: CGPoint, in size: CGSize) -> CGPoint {
        let (factor, offset) = transform(in: size)
        guard factor > 0 else { return .zero }
        return CGPoint(x: (screen.x - offset.x) / factor, y: (screen.y - offset.y) / factor)
    }

    public func screenPoint(_ canvas: CGPoint, in size: CGSize) -> CGPoint {
        let (factor, offset) = transform(in: size)
        return CGPoint(x: offset.x + canvas.x * factor, y: offset.y + canvas.y * factor)
    }

    /// Zoomed to `zoom` (clamped), keeping the canvas point under `anchor` (screen) still.
    public func zoomed(to zoom: CGFloat, about anchor: CGPoint, in size: CGSize) -> MapViewport {
        let fixed = canvasPoint(anchor, in: size)
        var next = MapViewport(zoom: zoom, pan: pan, content: content)
        let landed = next.screenPoint(fixed, in: size)
        next.pan.width += anchor.x - landed.x
        next.pan.height += anchor.y - landed.y
        return next
    }
}

// MARK: - Saved moves

/// UAT 26 Nov: dragged node places, saved per layout under stable keys ("queue", "tools",
/// "artifacts", "you", "more", or an agent's id), so a move follows the agent, not its index.
public enum MapMoves {
    public static func key(_ node: MapNode, agentIDs: [UUID]) -> String? {
        switch node {
        case .queue: "queue"
        case .tools: "tools"
        case .artifacts: "artifacts"
        case .you: "you"
        case .more: "more"
        case .agent(let i): i < agentIDs.count ? agentIDs[i].uuidString : nil
        }
    }

    public static func nodes(_ saved: [String: CGPoint], agentIDs: [UUID]) -> [MapNode: CGPoint] {
        var out: [MapNode: CGPoint] = [:]
        for (key, point) in saved {
            let node: MapNode? =
                switch key {
                case "queue": .queue
                case "tools": .tools
                case "artifacts": .artifacts
                case "you": .you
                case "more": .more
                default:
                    UUID(uuidString: key).flatMap { id in agentIDs.firstIndex(of: id) }.map(MapNode.agent)
                }
            if let node { out[node] = point }
        }
        return out
    }

    /// JSON `{key: [x, y]}`; anything malformed reads as no moves.
    public static func decode(_ data: Data) -> [String: CGPoint] {
        guard data.count < 64 * 1024,
            let raw = try? JSONDecoder().decode([String: [Double]].self, from: data)
        else { return [:] }
        var out: [String: CGPoint] = [:]
        for (key, pair) in raw.prefix(64) where pair.count == 2 && pair.allSatisfy(\.isFinite) {
            out[key] = CGPoint(x: pair[0], y: pair[1])
        }
        return out
    }

    public static func encode(_ moves: [String: CGPoint]) -> Data {
        (try? JSONEncoder().encode(moves.mapValues { [Double($0.x), Double($0.y)] })) ?? Data()
    }
}
