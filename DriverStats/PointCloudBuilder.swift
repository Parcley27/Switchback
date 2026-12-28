//
//  PointCloudBuilder.swift
//  DriverStats
//
//  Cleans up the all-drives map without trying to build a shared road graph. Every normal-mode
//  drive keeps its own point order (so there's never any ambiguity about which way a line
//  continues — no zigzag), but each point's rendered position is pulled toward the average
//  position of nearby points, possibly from other drives. Two drives on the same street end up
//  drawing at (almost) the same spot instead of as two jittery, GPS-offset lines.
//
//  "Nearby" is precomputed at a pyramid of fixed bucket sizes (5 m up to ~20 km, doubling each
//  step) rather than recomputed live — the caller picks whichever precomputed level's bucket
//  size is closest to a fraction of the current map width, so detail scales with zoom without
//  redoing the clustering on every frame of a pan/zoom gesture.
//

import CoreLocation
import Foundation
import MapKit
import SwiftData

// MARK: - Data model

/// Range of indices into the flattened point cloud belonging to one drive, in original order.
struct DriveTrace: Sendable {
    let id: PersistentIdentifier
    let range: Range<Int>
    let boundingRect: MKMapRect
}

/// One precomputed clustering resolution. `bucketIndex[i]` is which bucket point `i` (in the
/// flattened point cloud) fell into at this resolution; `centroids[bucketIndex[i]]` is where that
/// point should actually be drawn, and `driveCounts[bucketIndex[i]]` is how many *distinct*
/// drives contributed to that bucket (used for width — a road you've driven 20 times should look
/// thicker than one you've driven once, without a single drive idling at a light overweighting
/// itself the way a raw point count would).
struct PointCloudLevel: Sendable {
    let bucketSizeMeters: Double
    let bucketIndex: [Int32]
    let centroids: [CLLocationCoordinate2D]
    let driveCounts: [Int32]
}

struct PointCloud: Sendable {
    let drives: [DriveTrace]
    let levels: [PointCloudLevel] // sorted by increasing bucketSizeMeters

    func nearestLevel(toBucketMeters target: Double) -> PointCloudLevel? {
        levels.min { abs(log2($0.bucketSizeMeters) - log2(target)) < abs(log2($1.bucketSizeMeters) - log2(target)) }
    }

    /// The snapped coordinate + distinct-drive weight for each point of one drive, at whichever
    /// level is closest to `targetBucketMeters`.
    func snappedPoints(for trace: DriveTrace, targetBucketMeters: Double) -> [(coordinate: CLLocationCoordinate2D, weight: Int)] {
        guard let level = nearestLevel(toBucketMeters: targetBucketMeters) else { return [] }
        return trace.range.map { i in
            let bucket = Int(level.bucketIndex[i])
            return (level.centroids[bucket], Int(level.driveCounts[bucket]))
        }
    }
}

// MARK: - Per-session source data (one drive's route at a time)

@ModelActor
actor PointCloudSourceActor {
    /// Cheap scalar-only scan for every non-draft, normal-mode session's id — never touches the
    /// external-storage route arrays.
    func normalSessionIDs() throws -> [PersistentIdentifier] {
        var result: [PersistentIdentifier] = []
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
            result.append(contentsOf: page.map(\.persistentModelID))
            if page.count < pageSize { break }
            offset += pageSize
        }
        return result
    }

    /// Fetches one session's full route by persistent identifier. Touches that single session's
    /// external-storage route arrays — the caller creates a fresh actor instance per call so the
    /// context is released between sessions (same pattern as BlobMigrationActor et al.).
    func route(for id: PersistentIdentifier) -> [CLLocationCoordinate2D]? {
        guard let session = modelContext.model(for: id) as? DriveSession else { return nil }
        let lats = session.routeLatitudes
        let lons = session.routeLongitudes
        guard lats.count >= 2, lats.count == lons.count else { return nil }
        return zip(lats, lons).map { CLLocationCoordinate2D(latitude: $0, longitude: $1) }
    }
}

// MARK: - Builder

enum PointCloudBuilder {
    private nonisolated static let bucketSizesMeters: [Double] = (0..<13).map { 5.0 * pow(2, Double($0)) }

    /// Fetches every normal-mode drive's full route one at a time (bounded memory) and builds
    /// the clustering pyramid. `nonisolated` so the CPU-bound bucketing runs off the main actor
    /// (this target defaults unannotated declarations to @MainActor).
    nonisolated static func build(
        ids: [PersistentIdentifier],
        container: ModelContainer,
        onProgress: @escaping @Sendable (Int, Int) -> Void
    ) async -> PointCloud {
        var points: [CLLocationCoordinate2D] = []
        var driveIndexForPoint: [Int32] = []
        var traceInfo: [(id: PersistentIdentifier, range: Range<Int>)] = []

        for (index, id) in ids.enumerated() {
            if let coords = await PointCloudSourceActor(modelContainer: container).route(for: id),
               coords.count >= 2 {
                let start = points.count
                points.append(contentsOf: coords)
                let driveIndex = Int32(traceInfo.count)
                driveIndexForPoint.append(contentsOf: repeatElement(driveIndex, count: coords.count))
                traceInfo.append((id, start..<points.count))
            }
            onProgress(index + 1, ids.count)
        }

        guard !points.isEmpty else { return PointCloud(drives: [], levels: []) }
        let refLat = points[points.count / 2].latitude
        let pointsPerMeter = MKMapPointsPerMeterAtLatitude(refLat)
        let mapPoints = points.map { MKMapPoint($0) }

        let drives = traceInfo.map { info -> DriveTrace in
            var minX = Double.infinity, minY = Double.infinity
            var maxX = -Double.infinity, maxY = -Double.infinity
            for i in info.range {
                let p = mapPoints[i]
                minX = min(minX, p.x); maxX = max(maxX, p.x)
                minY = min(minY, p.y); maxY = max(maxY, p.y)
            }
            let rect = MKMapRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            return DriveTrace(id: info.id, range: info.range, boundingRect: rect)
        }

        var levels: [PointCloudLevel] = []
        for bucketMeters in bucketSizesMeters {
            let sizeMapPoints = bucketMeters * pointsPerMeter
            var bucketKeyToIndex: [Int64: Int32] = [:]
            var sums: [(x: Double, y: Double, count: Int)] = []
            var driveSets: [Set<Int32>] = []
            var bucketIndex = [Int32](repeating: 0, count: mapPoints.count)

            for (i, p) in mapPoints.enumerated() {
                let bx = Int64((p.x / sizeMapPoints).rounded(.down))
                let by = Int64((p.y / sizeMapPoints).rounded(.down))
                let key = bx &* 1_000_003 &+ by
                let bucket: Int32
                if let existing = bucketKeyToIndex[key] {
                    bucket = existing
                    sums[Int(existing)].x += p.x
                    sums[Int(existing)].y += p.y
                    sums[Int(existing)].count += 1
                } else {
                    bucket = Int32(sums.count)
                    bucketKeyToIndex[key] = bucket
                    sums.append((p.x, p.y, 1))
                    driveSets.append([])
                }
                bucketIndex[i] = bucket
                driveSets[Int(bucket)].insert(driveIndexForPoint[i])
            }

            let centroids = sums.map { sum -> CLLocationCoordinate2D in
                MKMapPoint(x: sum.x / Double(sum.count), y: sum.y / Double(sum.count)).coordinate
            }
            let driveCounts = driveSets.map { Int32($0.count) }
            levels.append(PointCloudLevel(
                bucketSizeMeters: bucketMeters, bucketIndex: bucketIndex,
                centroids: centroids, driveCounts: driveCounts
            ))
        }

        return PointCloud(drives: drives, levels: levels)
    }
}
