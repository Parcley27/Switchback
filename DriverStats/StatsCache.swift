//
//  StatsCache.swift
//  DriverStats
//

import Foundation

// All aggregate statistics across every drive session, Codable for JSON disk persistence.
nonisolated struct CachedStats: Codable, Equatable, Sendable {
    var driveCount = 0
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

    /// Folds every drive into the totals in one pass. `drives` must be newest first, without drafts.
    static func build(from drives: [DriveSummary]) -> CachedStats {
        let n = drives.count
        var scored = 0  // connecting drives have no sensor data and no score
        var dur = 0.0, moving = 0.0, stopping = 0.0, dist = 0.0, speed = 0.0, movingSpeed = 0.0
        var score = 0.0, net = 0.0, rms = 0.0, jerk = 0.0
        var stops = 0, accel = 0, brake = 0, corner = 0, surface = 0, bytes = 0, laps = 0
        var modes = [0, 0, 0]
        var longest = -Double.infinity, shortest = Double.infinity, top = -Double.infinity
        var bestScore = -Double.infinity, worstScore = Double.infinity
        var bestNet = -Double.infinity, bestFwd = -Double.infinity, bestBrake = -Double.infinity
        var bestCorner = -Double.infinity, bestJerk = -Double.infinity

        // Drives are sorted, so each calendar day is one contiguous run and needs one lookup.
        let calendar = Calendar.current
        var days = 0
        var day: DateInterval? = nil

        for d in drives {
            dur += d.durationSeconds; moving += d.movingTimeSeconds; stopping += d.stoppingTimeSeconds
            dist += d.totalDistanceM; speed += d.avgSpeedMps; movingSpeed += d.avgMovingSpeedMps
            if d.driveModeRaw != 3 {  // 3 = auto-generated
                scored += 1; score += d.smoothnessScore; net += d.peakNetAccel; rms += d.rmsNet; jerk += d.peakNetJerk
                bestScore = max(bestScore, d.smoothnessScore); worstScore = min(worstScore, d.smoothnessScore)
            }
            stops += d.stopCount; accel += d.hardAccelCount; brake += d.hardBrakingCount
            corner += d.hardCorneringCount; surface += d.surfaceEventCount
            bytes += d.estimatedSizeBytes; laps += d.lapSplitCount
            if modes.indices.contains(d.driveModeRaw) { modes[d.driveModeRaw] += 1 }

            let km = d.totalDistanceM / 1000
            longest = max(longest, km); if km > 0 { shortest = min(shortest, km) }
            top = max(top, d.maxSpeedMps)
            bestNet = max(bestNet, d.peakNetAccel); bestFwd = max(bestFwd, d.peakForward)
            bestBrake = max(bestBrake, abs(d.peakBraking))
            bestCorner = max(bestCorner, max(d.peakRight, abs(d.peakLeft)))
            bestJerk = max(bestJerk, d.peakNetJerk)

            if let day, day.start <= d.startDate, d.startDate < day.end { continue }
            days += 1
            day = calendar.dateInterval(of: .day, for: d.startDate)
        }

        let count = Double(max(n, 1)), scoredCount = Double(max(scored, 1))
        func orZero(_ x: Double) -> Double { x.isFinite ? x : 0 }
        // Span from earliest to latest drive, minimum one week
        let span = n == 0 ? 0 : drives[0].startDate.timeIntervalSince(drives[n - 1].startDate)
        return CachedStats(
            driveCount: n,
            totalDurationSeconds: dur, totalMovingTimeSeconds: moving, totalStoppingTimeSeconds: stopping,
            avgDurationSeconds: dur / count, avgMovingTimeSeconds: moving / count,
            totalStops: stops, totalDistanceM: dist,
            longestDriveKm: orZero(longest), avgDistanceKm: dist / 1000 / count,
            avgOverallSpeedMps: speed / count, avgMovingSpeedMps: movingSpeed / count, topSpeedMps: orZero(top),
            avgScore: score / scoredCount, bestScore: orZero(bestScore), worstScore: orZero(worstScore),
            totalHardAccel: accel, totalHardBraking: brake, totalHardCornering: corner, totalSurfaceEvents: surface,
            bestPeakNet: orZero(bestNet), avgPeakNet: net / scoredCount,
            bestPeakForward: orZero(bestFwd), bestPeakBraking: orZero(bestBrake), bestPeakCornering: orZero(bestCorner),
            avgRmsNet: rms / scoredCount,
            trendScores: drives.lazy.filter { $0.driveModeRaw != 3 }.prefix(12).reversed().map { Int($0.smoothnessScore) },
            shortestDriveKm: orZero(shortest), totalDaysWithDrives: days,
            avgDrivesPerWeek: n == 0 ? 0 : Double(n) / max(1.0, span / (7 * 24 * 3600)),
            totalRawBytes: bytes,
            normalSessionCount: modes[0], offroadSessionCount: modes[1], racingSessionCount: modes[2],
            bestPeakJerk: orZero(bestJerk), avgPeakJerk: jerk / scoredCount, totalLapSplits: laps)
    }
}

/// The last computed stats, on disk, so totals can be shown before the store has been read on a
/// cold launch. DriveLibrary recomputes them from the drives on every load, so this can never be
/// more than a moment out of date and needs no invalidation key.
nonisolated enum StatsCache {
    private static let fileURL = URL.applicationSupportDirectory.appending(path: "aggregateStats.json")

    static func load() -> CachedStats? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? JSONDecoder().decode(CachedStats.self, from: data)
    }
    static func save(_ stats: CachedStats) {
        try? JSONEncoder().encode(stats).write(to: fileURL, options: .atomic)
    }
    static func clear() {
        try? FileManager.default.removeItem(at: fileURL)
    }
    static var diskSizeBytes: Int {
        (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }
}
