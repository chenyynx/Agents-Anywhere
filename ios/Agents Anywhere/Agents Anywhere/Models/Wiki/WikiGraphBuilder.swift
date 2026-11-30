import Foundation

// MARK: - Graph data

/// One note in the relationship graph.
///
/// `outbound` and `inbound` hold node indices (not edge indices), sorted and
/// deduplicated, so the graph layer never has to re-resolve links.
nonisolated struct WikiGraphNode: Identifiable, Equatable, Sendable {
    let path: String
    let title: String
    /// First path component; `WikiGraphBuilder.rootTopic` for a note at the
    /// vault root.
    let topic: String
    /// Number of distinct notes linked to this one in either direction.
    let degree: Int
    /// Node indices this note links to.
    let outbound: [Int]
    /// Node indices that link to this note.
    let inbound: [Int]

    var id: String { path }
}

/// One undirected link between two notes. `a` is always lower than `b`.
nonisolated struct WikiGraphEdge: Identifiable, Equatable, Sendable {
    let a: Int
    let b: Int

    var id: String { "\(a)-\(b)" }
}

/// The built graph handed to the graph page.
nonisolated struct WikiGraphData: Equatable, Sendable {
    let nodes: [WikiGraphNode]
    let edges: [WikiGraphEdge]
    /// Unique topics, sorted. Topic order is the stable legend order.
    let topics: [String]
    /// Index of the busiest note (highest degree) for the graph's hub.
    let hub: Int?
    /// Target node index -> sorted source node indices. Computed for the
    /// future backlinks UI; the graph itself does not need it yet.
    let backlinks: [Int: [Int]]
    /// The source walk hit its file ceiling, so some notes are missing.
    let truncated: Bool
}

extension WikiGraphData {
    /// Notes that link to `path`, in scan order. The note page's backlinks
    /// section reads this; the graph itself never needs it.
    func inboundNodes(for path: String) -> [WikiGraphNode] {
        let key = path.replacingOccurrences(of: "\\", with: "/")
        guard let index = nodes.firstIndex(where: { $0.path == key }) else { return [] }
        return (backlinks[index] ?? []).map { nodes[$0] }
    }
}

// MARK: - Builder

/// Builds `WikiGraphData` from one directory-aware walk.
///
/// Pure and synchronous: the caller maps the walk's files to note summaries and
/// its `links` into the same relative-path keys. Link resolution mirrors
/// `WikiModel.resolveTarget`: normalize with `WikiLinkParser.normalizeTarget`,
/// then match a note's normalized path first and its lowercased title second.
/// Targets that resolve to no note are dangling and are ignored, as are
/// self-links.
nonisolated enum WikiGraphBuilder {
    /// Topic for a note that sits directly in the vault root. Empty so it
    /// cannot collide with a real top-level folder; UI localizes it.
    static let rootTopic = ""

    static func topicDisplayName(_ topic: String) -> String {
        topic.isEmpty ? String(localized: "根层") : topic
    }

    /// - Parameters:
    ///   - notes: The current scan, in its display order.
    ///   - links: Raw `[[...]]` targets keyed by the note's relative path.
    ///   - dirs: Folder-only paths from the same walk. They are accepted so a
    ///     caller can pass one walk result without splitting it, but folders
    ///     are not graph nodes (`WikiTree` renders them); these paths do not
    ///     change the graph.
    static func build(
        notes: [WikiNoteSummary],
        links: [String: [String]],
        dirs: [String] = [],
        truncated: Bool = false
    ) -> WikiGraphData {
        // Keep the walk result usable as-is: folder-only paths are not nodes.
        _ = dirs

        let paths = notes.map { slashPath($0.path) }
        let topics = paths.map { topic(for: $0) }

        // Same precedence as WikiModel.resolveTarget: path matches are all
        // checked before any title match, and the first note wins a tie.
        var byPath: [String: Int] = [:]
        var byTitle: [String: Int] = [:]
        for (index, path) in paths.enumerated() {
            let key = WikiLinkParser.normalizeTarget(path)
            if byPath[key] == nil { byPath[key] = index }
        }
        for (index, note) in notes.enumerated() {
            let key = note.title.lowercased()
            if !key.isEmpty, byTitle[key] == nil { byTitle[key] = index }
        }

        // Key by the exact slash-normalized path: normalizing away case here
        // would merge two distinct notes' link tables on case-sensitive hosts.
        var targetsByPath: [String: [String]] = [:]
        for (path, targets) in links {
            targetsByPath[slashPath(path), default: []].append(contentsOf: targets)
        }

        var directed: Set<DirectedLink> = []
        for (source, path) in paths.enumerated() {
            guard let rawTargets = targetsByPath[path] else { continue }
            for raw in rawTargets {
                let normalized = WikiLinkParser.normalizeTarget(raw)
                guard !normalized.isEmpty else { continue }
                guard let target = byPath[normalized] ?? byTitle[normalized],
                      target != source
                else { continue }
                directed.insert(DirectedLink(source: source, target: target))
            }
        }

        var outboundSets = notes.map { _ in Set<Int>() }
        var inboundSets = notes.map { _ in Set<Int>() }
        var edgePairs: Set<EdgePair> = []
        for link in directed {
            outboundSets[link.source].insert(link.target)
            inboundSets[link.target].insert(link.source)
            edgePairs.insert(EdgePair(a: min(link.source, link.target),
                                      b: max(link.source, link.target)))
        }

        var nodes: [WikiGraphNode] = []
        nodes.reserveCapacity(notes.count)
        var backlinks: [Int: [Int]] = [:]
        var degrees: [Int] = []
        degrees.reserveCapacity(notes.count)
        for index in notes.indices {
            let outbound = outboundSets[index].sorted()
            let inbound = inboundSets[index].sorted()
            let degree = outboundSets[index].union(inboundSets[index]).count
            degrees.append(degree)
            if !inbound.isEmpty { backlinks[index] = inbound }
            nodes.append(
                WikiGraphNode(
                    path: paths[index],
                    title: notes[index].title,
                    topic: topics[index],
                    degree: degree,
                    outbound: outbound,
                    inbound: inbound
                )
            )
        }

        let edges = edgePairs
            .map { pair in WikiGraphEdge(a: pair.a, b: pair.b) }
            .sorted { lhs, rhs in
                if lhs.a != rhs.a { return lhs.a < rhs.a }
                return lhs.b < rhs.b
            }

        var hub: Int?
        var best = -1
        for (index, degree) in degrees.enumerated() where degree > best {
            best = degree
            hub = index
        }

        // Plain String order (not localized) so the topic list — and the
        // legend order the graph assigns colours by — is identical on every
        // device and in tests.
        let uniqueTopics = Array(Set(nodes.map(\.topic))).sorted()

        return WikiGraphData(
            nodes: nodes,
            edges: edges,
            topics: uniqueTopics,
            hub: hub,
            backlinks: backlinks,
            truncated: truncated
        )
    }

    // MARK: - Helpers

    private struct DirectedLink: Hashable {
        let source: Int
        let target: Int
    }

    private struct EdgePair: Hashable {
        let a: Int
        let b: Int
    }

    /// The connector may return Windows separators; the Wiki layer always
    /// works with `/` (see `WikiClient.scan`).
    private static func slashPath(_ path: String) -> String {
        var value = path.replacingOccurrences(of: "\\", with: "/")
        while value.hasPrefix("./") { value.removeFirst(2) }
        return value
    }

    private static func topic(for path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard parts.count > 1, let first = parts.first else { return rootTopic }
        return String(first)
    }
}
