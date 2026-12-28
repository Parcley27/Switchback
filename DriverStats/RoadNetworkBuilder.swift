//
//  RoadNetworkBuilder.swift
//  DriverStats
//
//  Merges overlapping "normal" drives into a single deduplicated road network so the all-drives
//  map isn't cluttered by dozens of near-identical, GPS-jittered traces along the same street.
//  Racing/off-road/auto-generated drives are deliberately excluded from the merge — those stay
//  as individual routes so a track day or detour never gets blended into everyday-road stats.
//

import CoreLocation
import Foundation
import SwiftData

// MARK: - Grid cell hashing

/// A ~15m-square geographic bucket. Two GPS points from different drives at the same physical
/// spot hash to the same cell regardless of which drive recorded them — that's what lets
/// independently-recorded routes merge into a shared network.
struct GridCell: Hashable {
    let row: Int
    let col: Int

    static let sizeMeters: Double = 15
    private static let metersPerDegreeLat: Double = 111_320

    // Cell width in degrees latitude is constant; longitude width shrinks with cos(latitude).
    // Deriving it from the point's own latitude (rather than a fixed reference) keeps a globally
    // consistent grid — any two points at the same physical location compute the same cell — while
    // remaining a pure function of the coordinate, with no shared state to keep in sync.
    nonisolated init(coordinate: CLLocationCoordinate2D) {
        let dLat = Self.sizeMeters / Self.metersPerDegreeLat
        let metersPerDegreeLon = Self.metersPerDegreeLat * cos(coordinate.latitude * .pi / 180)
        let dLon = Self.sizeMeters / max(metersPerDegreeLon, 1)
        row = Int((coordinate.latitude / dLat).rounded(.down))
        col = Int((coordinate.longitude / dLon).rounded(.down))
    }

    nonisolated var center: CLLocationCoordinate2D {
        let dLat = Self.sizeMeters / Self.metersPerDegreeLat
        let midLat = (Double(row) + 0.5) * dLat
        let metersPerDegreeLon = Self.metersPerDegreeLat * cos(midLat * .pi / 180)
        let dLon = Self.sizeMeters / max(metersPerDegreeLon, 1)
        return CLLocationCoordinate2D(latitude: midLat, longitude: (Double(col) + 0.5) * dLon)
    }
}

struct EdgeKey: Hashable {
    let a: GridCell
    let b: GridCell

    // Canonical (unordered) ordering so A→B and B→A hash the same.
    nonisolated init(_ x: GridCell, _ y: GridCell) {
        if (x.row, x.col) <= (y.row, y.col) { a = x; b = y } else { a = y; b = x }
    }
}

// MARK: - Precomputed network edge (rendering-ready)

struct RoadNetworkEdge: Sendable {
    let a: CLLocationCoordinate2D
    let b: CLLocationCoordinate2D
    let weightedScore: Double
    let driveCount: Int

    nonisolated init(a: CLLocationCoordinate2D, b: CLLocationCoordinate2D, weightedScore: Double, driveCount: Int) {
        self.a = a
        self.b = b
        self.weightedScore = weightedScore
        self.driveCount = driveCount
    }
}

// MARK: - Per-session source data (one drive's route at a time)

@ModelActor
actor RoadNetworkSourceActor {
    /// Cheap scalar-only scan for every non-draft, normal-mode session — never touches the
    /// external-storage route arrays.
    func normalSessions() throws -> [(id: PersistentIdentifier, score: Double, startDate: Date)] {
        var result: [(id: PersistentIdentifier, score: Double, startDate: Date)] = []
        let pageSize = 40
        var offset = 0
        while true {
            var desc = FetchDescriptor<DriveSession>(
                predicate: #Predicate { !$0.isDraft && $0.driveModeRaw == 0 }
            )
            desc.fetchLimit = pageSize
            desc.fetchOffset = offset
            let page = try modelContext.fetch(desc)
            if page.isEmpty { break }
            result.append(contentsOf: page.map { ($0.persistentModelID, $0.smoothnessScore, $0.startDate) })
            if page.count < pageSize { break }
            offset += pageSize
        }
        return result
    }

    /// Fetches one session's full route by persistent identifier. Touches that single session's
    /// external-storage route arrays — the caller is responsible for creating a fresh actor
    /// instance per call so the context is released between sessions (same pattern as
    /// BlobMigrationActor/ThumbnailBackfillActor).
    func route(for id: PersistentIdentifier) -> [CLLocationCoordinate2D]? {
        guard let session = modelContext.model(for: id) as? DriveSession else { return nil }
        let lats = session.routeLatitudes
        let lons = session.routeLongitudes
        guard lats.count >= 2, lats.count == lons.count else { return nil }
        return zip(lats, lons).map { CLLocationCoordinate2D(latitude: $0, longitude: $1) }
    }
}

// MARK: - Builder

enum RoadNetworkBuilder {
    /// Builds the merged network from a pre-fetched list of normal-mode sessions, fetching one
    /// drive's full route at a time (bounded memory — never more than one session's route array
    /// live at once) and reporting progress via `onProgress`. Marked `nonisolated` so the grid-
    /// hashing loop runs on a background executor rather than the main actor (this target
    /// defaults unannotated declarations to @MainActor); `onProgress` hops back to the main actor
    /// itself if the caller needs to update UI state.
    nonisolated static func build(
        sessions: [(id: PersistentIdentifier, score: Double, startDate: Date)],
        container: ModelContainer,
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) async -> [RoadNetworkEdge] {
        guard !sessions.isEmpty else { return [] }

        var contributions: [EdgeKey: [(score: Double, date: Date)]] = [:]

        for (index, entry) in sessions.enumerated() {
            if let coords = await RoadNetworkSourceActor(modelContainer: container).route(for: entry.id),
               coords.count >= 2 {
                var touchedEdges = Set<EdgeKey>()
                var previousCell = GridCell(coordinate: coords[0])
                for coord in coords.dropFirst() {
                    let cell = GridCell(coordinate: coord)
                    if cell != previousCell {
                        touchedEdges.insert(EdgeKey(previousCell, cell))
                        previousCell = cell
                    }
                }
                for edge in touchedEdges {
                    contributions[edge, default: []].append((entry.score, entry.startDate))
                }
            }
            onProgress(index + 1, sessions.count)
        }

        // Recency-weighted average: contributions sorted oldest→newest get rank weights
        // 1, 2, 3, ... so the most recent drive over a segment pulls the color hardest without
        // erasing the history of older drives entirely.
        return contributions.map { key, contributions in
            let sorted = contributions.sorted { $0.date < $1.date }
            var weightedSum = 0.0, weightTotal = 0.0
            for (rank, contribution) in sorted.enumerated() {
                let weight = Double(rank + 1)
                weightedSum += contribution.score * weight
                weightTotal += weight
            }
            return RoadNetworkEdge(
                a: key.a.center,
                b: key.b.center,
                weightedScore: weightTotal > 0 ? weightedSum / weightTotal : 50,
                driveCount: sorted.count
            )
        }
    }
}

// MARK: - Disk cache

/// Persists the built network as a compact Float32 binary blob (same encoding style as
/// DriveSession's thumbnailPolyline) so it only needs rebuilding when the set of normal-mode
/// drives actually changes, not on every launch or tab visit.
final class RoadNetworkCache {
    static let shared = RoadNetworkCache()
    private init() {}

    private var memKey: String?
    private var memEdges: [RoadNetworkEdge]?

    private let fileURL: URL? = {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return support.appendingPathComponent("roadNetwork.bin")
    }()
    private let keyFileURL: URL? = {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return support.appendingPathComponent("roadNetwork.key")
    }()

    static func key(sessionCount: Int, latestDate: Date) -> String {
        "\(sessionCount):\(Int(latestDate.timeIntervalSinceReferenceDate))"
    }

    func load(key: String) -> [RoadNetworkEdge]? {
        if memKey == key, let edges = memEdges { return edges }
        guard let keyURL = keyFileURL, let fileURL = fileURL,
              let savedKey = try? String(contentsOf: keyURL, encoding: .utf8), savedKey == key,
              let data = try? Data(contentsOf: fileURL) else { return nil }
        let edges = Self.decode(data)
        memKey = key
        memEdges = edges
        return edges
    }

    func save(_ edges: [RoadNetworkEdge], key: String) {
        memKey = key
        memEdges = edges
        guard let fileURL, let keyURL else { return }
        try? Self.encode(edges).write(to: fileURL, options: .atomic)
        try? key.write(to: keyURL, atomically: true, encoding: .utf8)
    }

    private static let floatsPerRecord = 6

    private static func encode(_ edges: [RoadNetworkEdge]) -> Data {
        var data = Data(capacity: edges.count * MemoryLayout<Float32>.size * floatsPerRecord)
        for e in edges {
            var vals: [Float32] = [
                Float32(e.a.latitude), Float32(e.a.longitude),
                Float32(e.b.latitude), Float32(e.b.longitude),
                Float32(e.weightedScore), Float32(e.driveCount),
            ]
            vals.withUnsafeBytes { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func decode(_ data: Data) -> [RoadNetworkEdge] {
        let recordSize = MemoryLayout<Float32>.size * floatsPerRecord
        guard recordSize > 0, data.count >= recordSize, data.count % recordSize == 0 else { return [] }
        var edges: [RoadNetworkEdge] = []
        edges.reserveCapacity(data.count / recordSize)
        data.withUnsafeBytes { ptr in
            let floats = ptr.bindMemory(to: Float32.self)
            var i = 0
            while i + floatsPerRecord <= floats.count {
                edges.append(RoadNetworkEdge(
                    a: CLLocationCoordinate2D(latitude: Double(floats[i]), longitude: Double(floats[i + 1])),
                    b: CLLocationCoordinate2D(latitude: Double(floats[i + 2]), longitude: Double(floats[i + 3])),
                    weightedScore: Double(floats[i + 4]),
                    driveCount: Int(floats[i + 5])
                ))
                i += floatsPerRecord
            }
        }
        return edges
    }
}
