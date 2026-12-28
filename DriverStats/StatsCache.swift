//
//  StatsCache.swift
//  DriverStats
//

import Foundation
import SwiftData

// Lightweight Sendable snapshot of per-session data needed for aggregate stats.
// Captured on the main actor then passed to a detached task for off-thread computation.
struct SessionSnapshot: Sendable {
    let totalDistanceM: Double
    let durationSeconds: Double
    let movingTimeSeconds: Double
    let stoppingTimeSeconds: Double
    let stopCount: Int
    let smoothnessScore: Double
    let startDate: Date
    let avgSpeedMps: Double
    let avgMovingSpeedMps: Double
    let maxSpeedMps: Double
    let hardAccelCount: Int
    let hardBrakingCount: Int
    let hardCorneringCount: Int
    let surfaceEventCount: Int
    let peakNetAccel: Double
    let peakForward: Double
    let peakBraking: Double
    let peakRight: Double
    let peakLeft: Double
    let rmsNet: Double
    let estimatedSizeBytes: Int
    let driveModeRaw: Int
    let peakNetJerk: Double
    let lapSplitCount: Int
}

// All aggregate statistics across every drive session, Codable for JSON disk persistence.
struct CachedStats: Codable {
    let totalDurationSeconds: Double
    let totalMovingTimeSeconds: Double
    let totalStoppingTimeSeconds: Double
    let avgDurationSeconds: Double
    let avgMovingTimeSeconds: Double
    let totalStops: Int
    let totalDistanceM: Double
    let longestDriveKm: Double
    let avgDistanceKm: Double
    let avgOverallSpeedMps: Double
    let avgMovingSpeedMps: Double
    let topSpeedMps: Double
    let avgScore: Double
    let bestScore: Double
    let worstScore: Double
    let totalHardAccel: Int
    let totalHardBraking: Int
    let totalHardCornering: Int
    let totalSurfaceEvents: Int
    let bestPeakNet: Double
    let avgPeakNet: Double
    let bestPeakForward: Double
    let bestPeakBraking: Double
    let bestPeakCornering: Double
    let avgRmsNet: Double
    let trendScores: [Int]
    // Additional stats
    let shortestDriveKm: Double
    let totalDaysWithDrives: Int
    let avgDrivesPerWeek: Double
    let totalRawBytes: Int
    let normalSessionCount: Int
    let offroadSessionCount: Int
    let racingSessionCount: Int
    let bestPeakJerk: Double
    let avgPeakJerk: Double
    let totalLapSplits: Int

    // Accepts Sendable snapshots so this function can be called from a detached task.
    static func build(from sessions: [SessionSnapshot]) -> CachedStats {
        let n = sessions.count
        let totalDist = sessions.reduce(0.0) { $0 + $1.totalDistanceM }
        let totalDur = sessions.reduce(0.0) { $0 + $1.durationSeconds }
        let totalMoving = sessions.reduce(0.0) { $0 + $1.movingTimeSeconds }
        let totalStopping = sessions.reduce(0.0) { $0 + $1.stoppingTimeSeconds }
        let totalStops = sessions.reduce(0) { $0 + $1.stopCount }
        let scores: [Double] = sessions.map { $0.smoothnessScore }

        // Calendar days
        let calendar = Calendar.current
        let uniqueDays = Set(sessions.map { calendar.startOfDay(for: $0.startDate) })

        // Avg drives/week: span from earliest to latest date, minimum 1 week
        let firstDate = sessions.map { $0.startDate }.min()
        let lastDate = sessions.map { $0.startDate }.max()
        let spanWeeks: Double
        if let first = firstDate, let last = lastDate {
            let spanSeconds = last.timeIntervalSince(first)
            spanWeeks = max(1.0, spanSeconds / (7 * 24 * 3600))
        } else {
            spanWeeks = 1.0
        }

        return CachedStats(
            totalDurationSeconds: totalDur,
            totalMovingTimeSeconds: totalMoving,
            totalStoppingTimeSeconds: totalStopping,
            avgDurationSeconds: n == 0 ? 0 : totalDur / Double(n),
            avgMovingTimeSeconds: n == 0 ? 0 : totalMoving / Double(n),
            totalStops: totalStops,
            totalDistanceM: totalDist,
            longestDriveKm: sessions.map { $0.totalDistanceM / 1000 }.max() ?? 0,
            avgDistanceKm: n == 0 ? 0 : totalDist / 1000 / Double(n),
            avgOverallSpeedMps: n == 0 ? 0 : sessions.reduce(0.0) { $0 + $1.avgSpeedMps } / Double(n),
            avgMovingSpeedMps: n == 0 ? 0 : sessions.reduce(0.0) { $0 + $1.avgMovingSpeedMps } / Double(n),
            topSpeedMps: sessions.map { $0.maxSpeedMps }.max() ?? 0,
            avgScore: scores.isEmpty ? 0 : scores.reduce(0, +) / Double(scores.count),
            bestScore: scores.max() ?? 0,
            worstScore: scores.min() ?? 0,
            totalHardAccel: sessions.reduce(0) { $0 + $1.hardAccelCount },
            totalHardBraking: sessions.reduce(0) { $0 + $1.hardBrakingCount },
            totalHardCornering: sessions.reduce(0) { $0 + $1.hardCorneringCount },
            totalSurfaceEvents: sessions.reduce(0) { $0 + $1.surfaceEventCount },
            bestPeakNet: sessions.map { $0.peakNetAccel }.max() ?? 0,
            avgPeakNet: n == 0 ? 0 : sessions.reduce(0.0) { $0 + $1.peakNetAccel } / Double(n),
            bestPeakForward: sessions.map { $0.peakForward }.max() ?? 0,
            bestPeakBraking: sessions.map { abs($0.peakBraking) }.max() ?? 0,
            bestPeakCornering: sessions.map { max($0.peakRight, abs($0.peakLeft)) }.max() ?? 0,
            avgRmsNet: n == 0 ? 0 : sessions.reduce(0.0) { $0 + $1.rmsNet } / Double(n),
            trendScores: Array(sessions.prefix(12).reversed().map { Int($0.smoothnessScore) }),
            shortestDriveKm: sessions.map { $0.totalDistanceM / 1000 }.filter { $0 > 0 }.min() ?? 0,
            totalDaysWithDrives: uniqueDays.count,
            avgDrivesPerWeek: n == 0 ? 0 : Double(n) / spanWeeks,
            totalRawBytes: sessions.reduce(0) { $0 + $1.estimatedSizeBytes },
            normalSessionCount: sessions.filter { $0.driveModeRaw == 0 }.count,
            offroadSessionCount: sessions.filter { $0.driveModeRaw == 1 }.count,
            racingSessionCount: sessions.filter { $0.driveModeRaw == 2 }.count,
            bestPeakJerk: sessions.map { $0.peakNetJerk }.max() ?? 0,
            avgPeakJerk: n == 0 ? 0 : sessions.reduce(0.0) { $0 + $1.peakNetJerk } / Double(n),
            totalLapSplits: sessions.reduce(0) { $0 + $1.lapSplitCount }
        )
    }
}

// Fetches all non-draft sessions in a background context and extracts scalar-only
// SessionSnapshot values. Never touches any @Attribute(.externalStorage) array, so
// loading all sessions is safe regardless of session count.
@ModelActor
actor AllSessionsStatsActor {
    func buildSnapshots() throws -> (snapshots: [SessionSnapshot], key: String) {
        let desc = FetchDescriptor<DriveSession>(
            predicate: #Predicate { !$0.isDraft },
            sortBy: [SortDescriptor(\DriveSession.startDate, order: .reverse)]
        )
        let sessions = try modelContext.fetch(desc)
        let latest = sessions.first?.startDate.timeIntervalSinceReferenceDate ?? 0
        let key = "v2:\(sessions.count):\(Int(latest))"
        return (sessions.map { $0.statsSnapshot }, key)
    }
}

final class StatsCache {
    static let shared = StatsCache()
    private init() {}

    private let fileURL: URL? = {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return support.appendingPathComponent("aggregateStats.json")
    }()

    private var memKey = ""
    private var memStats: CachedStats? = nil

    static func key(for sessions: [DriveSession]) -> String {
        let latest = sessions.first?.startDate.timeIntervalSinceReferenceDate ?? 0
        return "v1:\(sessions.count):\(Int(latest))"
    }

    // Instant memory-only check — no disk I/O, safe to call from SwiftUI body.
    func memoryLoad(key: String) -> CachedStats? {
        guard memKey == key else { return nil }
        return memStats
    }

    // Disk-only read with no side effects on the memory cache — safe to call from a
    // background thread. Returns nil on any miss (wrong key, missing file, decode error).
    func diskLoad(key: String) -> CachedStats? {
        guard let url = fileURL,
              let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data),
              envelope.key == key else { return nil }
        return envelope.stats
    }

    func load(key: String) -> CachedStats? {
        if memKey == key, let s = memStats { return s }
        guard let stats = diskLoad(key: key) else { return nil }
        memKey = key
        memStats = stats
        return stats
    }

    func save(_ stats: CachedStats, key: String) {
        memKey = key
        memStats = stats
        guard let url = fileURL,
              let data = try? JSONEncoder().encode(Envelope(key: key, stats: stats)) else { return }
        try? data.write(to: url, options: .atomic)
    }

    func clear() {
        memKey = ""
        memStats = nil
        guard let url = fileURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    var diskSizeBytes: Int {
        guard let url = fileURL,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return 0 }
        return size
    }

    private struct Envelope: Codable {
        let key: String
        let stats: CachedStats
    }
}
