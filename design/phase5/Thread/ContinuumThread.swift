// Continuum's Thread: the whole library drawn as one line, one segment for each signature, its length in proportion to
// the number of apps under that signature. Length never means time. Design study only (Phase 5, #65): values in, a view
// out; it reads nothing, sends nothing and claims nothing about whether an app actually opens.
//
// Shapes, so that colour is never the only cue:
//   ready      a solid line           the signature is known to be valid (not proof that the app launches)
//   expired    a thin line with a gap at each end, as if cut: the signature is confirmed expired
//   unknown    a dashed line          the signature couldn't be checked; it may still be valid
//   unconfirmed (separate flag)  a knot, an open ring on the segment: an earlier renewal has no confirmed outcome
// A segment too narrow to show its shape (one app in a hundred) keeps its true width; a small marker sits beside it.

import SwiftUI

public enum ThreadReadiness: String, Hashable, Sendable {
    case ready, expired, unknown
}

public struct ThreadSegment: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String            // Spoken, e.g. "Shared signature" or "Terminal".
    public let apps: Int               // Must be positive; segments with 0 apps are left out.
    public let readiness: ThreadReadiness
    public let unconfirmed: Bool       // About the last renewal operation, not proof of the signature's state.

    public init(id: String, name: String, apps: Int, readiness: ThreadReadiness, unconfirmed: Bool = false) {
        self.id = id; self.name = name; self.apps = apps; self.readiness = readiness; self.unconfirmed = unconfirmed
    }

    var exceptional: Bool { readiness != .ready || unconfirmed }
}

public struct ContinuumThread: View {
    public let segments: [ThreadSegment]
    public var tint: Color

    public init(_ segments: [ThreadSegment], tint: Color = Color(red: 0.05, green: 0.55, blue: 0.55)) {
        self.segments = segments.filter { $0.apps > 0 }
        self.tint = tint
    }

    static let height: CGFloat = 14       // Room for the knot and markers; the line itself is 3 pt.
    static let gap: CGFloat = 3           // Between segments.
    static let narrow: CGFloat = 16       // Below this a segment's shape can't be read, so it gets a marker.

    public var body: some View {
        GeometryReader { g in
            let total = segments.reduce(0) { $0 + $1.apps }
            let room = max(0, g.size.width - Self.gap * CGFloat(max(0, segments.count - 1)))
            ZStack(alignment: .leading) {
                if total == 0 {
                    // No apps: a faint dotted hairline, no colour, no claim of readiness.
                    Line(dash: [1, 4]).stroke(Color.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 4]))
                        .frame(height: 1)
                } else {
                    let widths = segments.map { room * CGFloat($0.apps) / CGFloat(total) }
                    ForEach(Array(segments.enumerated()), id: \.element.id) { i, s in
                        let x = widths[..<i].reduce(0, +) + Self.gap * CGFloat(i)
                        Piece(segment: s, width: widths[i], tint: tint).offset(x: x)
                    }
                }
            }
            .frame(width: g.size.width, height: Self.height, alignment: .leading)
        }
        .frame(height: Self.height)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.summary(segments))
    }

    /// The same meaning in words, for VoiceOver and for a caption beside the line. It speaks of signatures, never of
    /// apps opening.
    public static func summary(_ segments: [ThreadSegment]) -> String {
        let s = segments.filter { $0.apps > 0 }
        let total = s.reduce(0) { $0 + $1.apps }
        guard total > 0 else { return "No apps yet" }
        func apps(_ n: Int) -> String { n == 1 ? "1 app" : "\(n) apps" }
        let ready = s.filter { $0.readiness == .ready }.reduce(0) { $0 + $1.apps }
        let expired = s.filter { $0.readiness == .expired }.reduce(0) { $0 + $1.apps }
        let unknown = s.filter { $0.readiness == .unknown }.reduce(0) { $0 + $1.apps }
        var parts: [String] = []
        if ready == total { parts.append(total == 1 ? "1 app signature ready" : "All \(total) app signatures ready") }
        else {
            if ready > 0 { parts.append("\(apps(ready)) signed") }
            if expired > 0 { parts.append("\(apps(expired)) need renewal") }
            if unknown > 0 { parts.append("\(apps(unknown)) can't be checked") }
        }
        let pending = s.filter(\.unconfirmed).map(\.name)
        if !pending.isEmpty { parts.append("last renewal unconfirmed for " + pending.joined(separator: " and ")) }
        return parts.joined(separator: " · ")
    }
}

private struct Piece: View {
    let segment: ThreadSegment
    let width: CGFloat
    let tint: Color

    var body: some View {
        let mid = Line(dash: [])
        ZStack {
            switch segment.readiness {
            case .ready:
                mid.stroke(tint, style: StrokeStyle(lineWidth: 3, lineCap: .round))
            case .expired:
                // Cut: thinner, inset at both ends so the break shows even at the end of the line.
                mid.stroke(Color.orange, style: StrokeStyle(lineWidth: 1.5, lineCap: .butt))
                    .padding(.horizontal, min(4, width / 4))
            case .unknown:
                mid.stroke(Color.secondary, style: StrokeStyle(lineWidth: 2, lineCap: .butt, dash: [4, 3]))
            }
            if segment.unconfirmed && width >= ContinuumThread.narrow {
                Knot()
            }
        }
        .frame(width: width, height: ContinuumThread.height)
        .overlay(alignment: .center) {
            // True width kept; a marker beside a sliver that is not simply ready.
            if segment.exceptional && width < ContinuumThread.narrow { Marker(segment: segment) }
        }
    }
}

private struct Line: Shape {
    let dash: [CGFloat]
    func path(in r: CGRect) -> Path { Path { p in p.move(to: CGPoint(x: r.minX, y: r.midY)); p.addLine(to: CGPoint(x: r.maxX, y: r.midY)) } }
}

private struct Knot: View {
    var body: some View {
        Circle().strokeBorder(Color.primary, lineWidth: 1.5)
            .background(Circle().fill(Color(.systemBackground)))
            .frame(width: 10, height: 10)
    }
}

private struct Marker: View {
    let segment: ThreadSegment
    var body: some View {
        Group {
            if segment.unconfirmed { Knot() }
            else {
                Image(systemName: segment.readiness == .expired ? "scissors" : "questionmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(Color(.systemBackground))
                    .frame(width: 12, height: 12)
                    .background(Circle().fill(segment.readiness == .expired ? Color.orange : Color.secondary))
            }
        }
        .fixedSize()
    }
}

#if DEBUG
#Preview("Thread states") {
    VStack(alignment: .leading, spacing: 18) {
        let rows: [(String, [ThreadSegment])] = [
            ("All ready", [.init(id: "s", name: "Shared signature", apps: 11, readiness: .ready), .init(id: "t", name: "Terminal", apps: 1, readiness: .ready)]),
            ("Shared expired", [.init(id: "s", name: "Shared signature", apps: 11, readiness: .expired), .init(id: "t", name: "Terminal", apps: 1, readiness: .ready)]),
            ("One expired", [.init(id: "s", name: "Shared signature", apps: 11, readiness: .ready), .init(id: "t", name: "Terminal", apps: 1, readiness: .expired)]),
            ("Unknown", [.init(id: "s", name: "Shared signature", apps: 11, readiness: .unknown), .init(id: "t", name: "Terminal", apps: 1, readiness: .ready)]),
            ("Unconfirmed", [.init(id: "s", name: "Shared signature", apps: 11, readiness: .unknown, unconfirmed: true), .init(id: "t", name: "Terminal", apps: 1, readiness: .ready)]),
            ("Empty", []),
        ]
        ForEach(rows, id: \.0) { r in
            VStack(alignment: .leading, spacing: 4) { ContinuumThread(r.1); Text(ContinuumThread.summary(r.1)).font(.caption) }
        }
    }.padding()
}
#endif
