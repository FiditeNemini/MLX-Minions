import CoreGraphics
import Foundation
import MinionsCore
import Testing

@testable import MinionsPresentation

// monitor-map (D-066): the observer map's arrangements as native geometry.

@Suite struct MonitorMapTests {
    @Test(arguments: MapLayout.allCases)
    func everyNodeIsPlacedInsideTheCanvasAndNoAgentsOverlap(_ layout: MapLayout) {
        for count in [1, 2, 5, 8, 12] {
            let map = MapGeometry(layout: layout, agents: count)
            #expect(map.agentNodes.count == min(count, 8) + (count > 8 ? 1 : 0))
            for (node, point) in map.positions {
                let r = map.radius(node)
                #expect(point.x - r >= 0 && point.x + r <= MapGeometry.size.width, "\(layout) \(node)")
                #expect(point.y - r >= 0 && point.y + r <= MapGeometry.size.height, "\(layout) \(node)")
            }
            let agents = map.agentNodes.compactMap { map.positions[$0] }
            for (i, a) in agents.enumerated() {
                for b in agents[(i + 1)...] {
                    #expect(hypot(a.x - b.x, a.y - b.y) >= 2 * map.radius(.agent(0)), "\(layout) \(count)")
                }
            }
        }
    }

    @Test func columnsMatchTheObserverPage() {
        let map = MapGeometry(layout: .columns, agents: 3)
        #expect(map.positions[.queue] == CGPoint(x: 110, y: 280))
        #expect(map.positions[.agent(0)] == CGPoint(x: 500, y: 170))
        #expect(map.positions[.agent(2)] == CGPoint(x: 500, y: 390))
        #expect(map.positions[.tools] == CGPoint(x: 880, y: 120))
        #expect(map.radius(.queue) == 52)
        #expect(MapGeometry(layout: .noir, agents: 3).radius(.agent(0)) == 9)
    }

    @Test(arguments: MapLayout.allCases)
    func edgesStartAndEndAtTheirNodes(_ layout: MapLayout) {
        let map = MapGeometry(layout: layout, agents: 4)
        #expect(map.edges.count == 4 * 4)
        for (from, to) in map.edges {
            let points = MapGeometry.polyline(map.edge(from: from, to: to))
            #expect(points.first == map.positions[from])
            #expect(points.last == map.positions[to])
        }
        let delegation = MapGeometry.polyline(map.edge(from: .agent(0), to: .agent(3), delegation: true))
        #expect(delegation.first == map.positions[.agent(0)] && delegation.last == map.positions[.agent(3)])
    }

    @Test func transitRunsLinesLevelAndTurnsAt45Degrees() {
        let map = MapGeometry(layout: .transit, agents: 3)
        let points = MapGeometry.polyline(map.edge(from: .agent(0), to: .you))
        for (a, b) in zip(points, points.dropFirst()) {
            let dx = abs(b.x - a.x)
            let dy = abs(b.y - a.y)
            #expect(dx < 0.5 || dy < 0.5 || abs(dx - dy) < 0.5)
        }
    }

    @Test func pointsAlongAnEdgeGoByLength() {
        let points = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0), CGPoint(x: 100, y: 300)]
        #expect(MapGeometry.point(along: points, at: 0) == CGPoint(x: 0, y: 0))
        #expect(MapGeometry.point(along: points, at: 0.25) == CGPoint(x: 100, y: 0))
        #expect(MapGeometry.point(along: points, at: 0.5) == CGPoint(x: 100, y: 100))
        #expect(MapGeometry.point(along: points, at: 2) == CGPoint(x: 100, y: 300))
    }

    @Test func aClickFindsTheNearestNode() {
        let map = MapGeometry(layout: .columns, agents: 3)
        #expect(map.node(at: CGPoint(x: 112, y: 285)) == .queue)
        #expect(map.node(at: CGPoint(x: 505, y: 392)) == .agent(2))
        #expect(map.node(at: CGPoint(x: 300, y: 500)) == nil)
    }

    @Test func eventsMakeTheObserversPulses() {
        let a = MapNode.agent(1)
        #expect(MapPulse.route(.started, waitingOn: nil, agent: a, parentAgent: nil).kind == .start)
        #expect(
            MapPulse.route(.tool, waitingOn: nil, agent: a, parentAgent: nil)
                == MapPulse(from: a, to: .tools, kind: .tool)
        )
        #expect(MapPulse.route(.waiting, waitingOn: .user, agent: a, parentAgent: nil).to == .you)
        #expect(MapPulse.route(.waiting, waitingOn: .modelSlot, agent: a, parentAgent: nil).kind == .flash)
        #expect(
            MapPulse.route(.queued, waitingOn: nil, agent: a, parentAgent: .agent(0))
                == MapPulse(from: .agent(0), to: a, kind: .delegate)
        )
        #expect(MapPulse.route(.queued, waitingOn: nil, agent: a, parentAgent: nil).kind == .flash)

        let map = MapGeometry(layout: .orbit, agents: 3)
        let back = try! #require(MapPulse(from: .tools, to: a, kind: .tool).edge(in: map))
        #expect(back.reversed)
        #expect(MapPulse(from: a, to: a, kind: .flash).edge(in: map) == nil)
        #expect(MapPulse(from: .artifacts, to: .you, kind: .artifact).edge(in: map)?.segments.count == 2)
    }
}

// UAT 26 Nov: moving nodes, zooming and panning the map.
@Suite struct MapViewportTests {
    private let size = CGSize(width: 500, height: 280)  // half the canvas: fit factor 0.5

    @Test func homeFitsAndCentres() {
        let v = MapViewport()
        #expect(v.transform(in: size).factor == 0.5)
        #expect(v.screenPoint(CGPoint(x: 500, y: 280), in: size) == CGPoint(x: 250, y: 140))
        #expect(v.canvasPoint(CGPoint(x: 0, y: 0), in: size) == .zero)
    }

    @Test func zoomKeepsTheAnchorStillAndClamps() {
        let anchor = CGPoint(x: 100, y: 60)
        let before = MapViewport().canvasPoint(anchor, in: size)
        let z = MapViewport().zoomed(to: 2, about: anchor, in: size)
        #expect(z.zoom == 2)
        let after = z.canvasPoint(anchor, in: size)
        #expect(abs(after.x - before.x) < 1e-9 && abs(after.y - before.y) < 1e-9)
        #expect(MapViewport(zoom: 100).zoom == MapViewport.zoomRange.upperBound)
        #expect(MapViewport(zoom: 0).zoom == MapViewport.zoomRange.lowerBound)
    }

    @Test func panMovesTheCanvas() {
        let v = MapViewport(pan: CGSize(width: 30, height: -10))
        #expect(v.screenPoint(CGPoint(x: 500, y: 280), in: size) == CGPoint(x: 280, y: 130))
        #expect(!v.isHome && MapViewport().isHome)
    }

    @Test func movedNodesReplaceTheirPlacesAndEdgesFollow() {
        let moved = CGPoint(x: 10, y: 20)
        let g = MapGeometry(layout: .columns, agents: 2, moved: [.tools: moved, .agent(5): .zero])
        #expect(g.positions[.tools] == moved)
        #expect(g.positions[.agent(5)] == nil)  // not shown: ignored
        #expect(g.home(of: .tools) == CGPoint(x: 880, y: 120))
        #expect(g.edge(from: .agent(0), to: .tools).last == .line(moved))
        #expect(g.node(at: moved) == .tools)
    }

    @Test func savedMovesFollowTheAgentNotItsIndex() {
        let a = UUID()
        let b = UUID()
        let saved = ["queue": CGPoint(x: 1, y: 2), b.uuidString: CGPoint(x: 3, y: 4), "junk": .zero]
        let data = MapMoves.encode(saved)
        let decoded = MapMoves.decode(data)
        #expect(decoded["queue"] == CGPoint(x: 1, y: 2))
        let nodes = MapMoves.nodes(decoded, agentIDs: [a, b])
        #expect(nodes[.agent(1)] == CGPoint(x: 3, y: 4))
        #expect(nodes[.queue] == CGPoint(x: 1, y: 2))
        #expect(nodes.count == 2)
        #expect(MapMoves.key(.agent(0), agentIDs: [a, b]) == a.uuidString)
        #expect(MapMoves.decode(Data("not json".utf8)).isEmpty)
    }
}

// UAT 26 Nov: the map fits what is drawn, not the whole canvas.
@Suite struct MapContentFitTests {
    @Test(arguments: MapLayout.allCases)
    func contentHoldsEveryNodeAndIsSmallerThanTheCanvas(_ layout: MapLayout) {
        let g = MapGeometry(layout: layout, agents: 3)
        let box = g.contentBounds()
        for (node, p) in g.positions {
            #expect(box.insetBy(dx: g.radius(node), dy: g.radius(node)).contains(p) || box.contains(p))
        }
        #expect(box.width < MapGeometry.size.width + 140)
    }

    @Test func fittingTheContentMakesItBigger() {
        let size = CGSize(width: 800, height: 400)
        let content = CGRect(x: 100, y: 100, width: 400, height: 200)
        let v = MapViewport(content: content)
        #expect(v.transform(in: size).factor == 2)
        #expect(v.screenPoint(CGPoint(x: 300, y: 200), in: size) == CGPoint(x: 400, y: 200))
        let z = v.zoomed(to: 2, about: CGPoint(x: 100, y: 50), in: size)
        #expect(z.content == content)
        let before = v.canvasPoint(CGPoint(x: 100, y: 50), in: size)
        let after = z.canvasPoint(CGPoint(x: 100, y: 50), in: size)
        #expect(abs(before.x - after.x) < 1e-9 && abs(before.y - after.y) < 1e-9)
    }
}
