//
//  HistoryStatsView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import SwiftUI

struct HistoryStatsView: View {
    @Environment(DriveLibrary.self) private var library

    @AppStorage("ds.showDrivingScore") private var showDrivingScore = true

    private let G = 9.80665

    var body: some View {
        List {
            if let stats = library.stats {
                let n = stats.driveCount
                let totalHardEvents = stats.totalHardAccel + stats.totalHardBraking + stats.totalHardCornering

                Section("Drives & Time") {
                    LabeledContent("Drives",               value: "\(n)")
                    LabeledContent("Days with drives",     value: "\(stats.totalDaysWithDrives)")
                    LabeledContent("Avg drives / week",    value: String(format: "%.1f", stats.avgDrivesPerWeek))
                    LabeledContent("Total drive time",     value: fmt(stats.totalDurationSeconds))
                    LabeledContent("Total moving time",    value: fmt(stats.totalMovingTimeSeconds))
                    LabeledContent("Total stopped time",   value: fmt(stats.totalStoppingTimeSeconds))
                    LabeledContent("Avg drive length",     value: formatDuration(stats.avgDurationSeconds))
                    LabeledContent("Avg moving time",      value: formatDuration(stats.avgMovingTimeSeconds))
                    LabeledContent("Total stops",          value: "\(stats.totalStops)")
                    LabeledContent("Avg stops / drive",    value: String(format: "%.1f", n == 0 ? 0 : Double(stats.totalStops) / Double(n)))
                }

                Section("Distance & Speed") {
                    LabeledContent("Total distance",       value: String(format: "%.1f km", stats.totalDistanceM / 1000))
                    LabeledContent("Avg distance", value: String(format: "%.1f km", stats.avgDistanceKm))
                    LabeledContent("Longest drive",        value: String(format: "%.1f km", stats.longestDriveKm))
                    if stats.shortestDriveKm > 0 {
                        LabeledContent("Shortest drive",   value: String(format: "%.1f km", stats.shortestDriveKm))
                    }
                    LabeledContent("Avg overall speed",    value: String(format: "%.1f km/h", stats.avgOverallSpeedMps * 3.6))
                    LabeledContent("Avg moving speed",     value: String(format: "%.1f km/h", stats.avgMovingSpeedMps * 3.6))
                    LabeledContent("Top speed",   value: String(format: "%.1f km/h", stats.topSpeedMps * 3.6))
                }

                Section(showDrivingScore ? "Smoothness & Events" : "Events") {
                    if showDrivingScore {
                        LabeledContent("Avg smoothness",   value: String(format: "%.0f / 100", stats.avgScore))
                        LabeledContent("Smoothest drive",  value: String(format: "%.0f", stats.bestScore))
                        LabeledContent("Roughest drive",   value: String(format: "%.0f", stats.worstScore))
                    }
                    LabeledContent("Total hard events",    value: "\(totalHardEvents)")
                    LabeledContent("Accel / brake / corner",
                                   value: "\(stats.totalHardAccel) / \(stats.totalHardBraking) / \(stats.totalHardCornering)")
                    LabeledContent("Avg hard events / drive", value: String(format: "%.1f", n == 0 ? 0 : Double(totalHardEvents) / Double(n)))
                    LabeledContent("Total bumps", value: "\(stats.totalSurfaceEvents)")
                    LabeledContent("Avg bumps / drive",  value: String(format: "%.1f", n == 0 ? 0 : Double(stats.totalSurfaceEvents) / Double(n)))
                }

                Section("Acceleration") {
                    LabeledContent("Highest g-force",
                                   value: String(format: "%.2f g  (%.1f m/s²)", stats.bestPeakNet, stats.bestPeakNet * G))
                    LabeledContent("Avg peak g-force",       value: String(format: "%.2f g", stats.avgPeakNet))
                    LabeledContent("Hardest acceleration",    value: String(format: "%.2f g", stats.bestPeakForward))
                    LabeledContent("Hardest braking",    value: String(format: "%.2f g", stats.bestPeakBraking))
                    LabeledContent("Hardest cornering",  value: String(format: "%.2f g", stats.bestPeakCornering))
                    LabeledContent("Avg RMS",          value: String(format: "%.3f g", stats.avgRmsNet))
                    LabeledContent("Highest jerk",       value: String(format: "%.2f g/s", stats.bestPeakJerk))
                    LabeledContent("Avg peak jerk",        value: String(format: "%.2f g/s", stats.avgPeakJerk))
                }

                Section("Drive Modes") {
                    LabeledContent("Normal",               value: "\(stats.normalSessionCount)")
                    LabeledContent("Off-road",             value: "\(stats.offroadSessionCount)")
                    LabeledContent("Racing",               value: "\(stats.racingSessionCount)")
                    if stats.totalLapSplits > 0 {
                        LabeledContent("Laps", value: "\(stats.totalLapSplits)")
                    }
                }

                Section("Data") {
                    LabeledContent("Estimated size",       value: stats.totalRawBytes.formattedBytes)
                    LabeledContent("Avg per drive",        value: (n == 0 ? 0 : stats.totalRawBytes / n).formattedBytes)
                }
            } else {
                Section {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Full Statistics")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func fmt(_ seconds: Double) -> String {
        let m = Int(seconds) / 60
        let d = m / (24*60), h = (m % (24*60)) / 60, mn = m % 60
        if d > 0  { return "\(d)d \(h)h" }
        if h > 0  { return "\(h)h \(mn)m" }
        return "\(mn)m"
    }
}
