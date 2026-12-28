//
//  Trip.swift
//  DriverStats
//

import CoreLocation
import Foundation
import SwiftData

@Model
final class Trip {
    var name: String = "Trip"
    var createdDate: Date = Date()

    // Optional because CloudKit sync requires every relationship to be optional.
    // Read through `sessionList` instead of unwrapping at each call site.
    @Relationship(deleteRule: .nullify, inverse: \DriveSession.trip)
    var sessions: [DriveSession]? = []

    init(name: String = "Trip") {
        self.name = name
        self.createdDate = Date()
    }

    var sessionList: [DriveSession] { sessions ?? [] }

}

/// Totals for one trip, computed in a single pass over its drives (oldest first).
nonisolated struct TripSummary {
    struct Gap { let first: DriveSummary; let second: DriveSummary; let seconds: Double; let meters: Double }

    let drives: [DriveSummary]
    private(set) var totalDistanceM = 0.0
    /// Sum of recorded driving time across all drives.
    private(set) var totalDrivingSeconds = 0.0
    private(set) var totalStops = 0
    /// Drives that receive a score (excludes auto-generated connectors).
    private(set) var scoredCount = 0
    private(set) var avgSmoothnessScore = 0.0

    init(_ drives: [DriveSummary]) {
        self.drives = drives
        var score = 0.0
        for d in drives {
            totalDistanceM += d.totalDistanceM
            totalDrivingSeconds += d.durationSeconds
            totalStops += d.stopCount
            if d.driveModeRaw != 3 { scoredCount += 1; score += d.smoothnessScore }  // 3 = auto-generated
        }
        if scoredCount > 0 { avgSmoothnessScore = score / Double(scoredCount) }
    }

    var startDate: Date? { drives.first?.startDate }
    var endDate: Date? { drives.last?.endDate }
    /// Wall-clock span from first drive start to last drive end.
    var totalSpanSeconds: Double {
        guard let startDate, let endDate else { return 0 }
        return max(0, endDate.timeIntervalSince(startDate))
    }

    /// Gaps between each consecutive pair of drives.
    func gaps() -> [Gap] {
        zip(drives, drives.dropFirst()).map { a, b in
            let hasRoutes = a.routePointCount > 0 && b.routePointCount > 0
            let from = CLLocation(latitude: a.endLatitude, longitude: a.endLongitude)
            let to = CLLocation(latitude: b.startLatitude, longitude: b.startLongitude)
            return Gap(first: a, second: b, seconds: max(0, b.startDate.timeIntervalSince(a.endDate)),
                       meters: hasRoutes ? from.distance(from: to) : 0)
        }
    }
}
