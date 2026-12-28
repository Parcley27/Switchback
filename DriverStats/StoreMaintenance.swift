//
//  StoreMaintenance.swift
//  DriverStats
//
//  Library-wide writes, off the main thread, a few drives in memory at a time.
//

import Foundation
import SwiftData

actor StoreMaintenance {
    private let container: ModelContainer
    init(container: ModelContainer) { self.container = container }

    /// Drives handled per context. Bounds memory and keeps each commit short, so other writers
    /// never wait long; an interrupted pass resumes from the drives still needing work.
    private static let batchSize = 4

    /// Adds the packed recording to drives from earlier versions and applies the latest
    /// surface-event pass. Purely additive: the original arrays are never modified.
    func upgrade(_ drives: [DriveSummary], surfaceThreshold: Double) {
        update(drives.filter { $0.needsUpgrade && !$0.isDraft }.map(\.startDate)) {
            $0.upgradeRecording(surfaceThreshold: surfaceThreshold)
        }
    }

    /// Re-derives every drive's stats after a detection setting changes.
    func recompute(_ drives: [DriveSummary], _ settings: AnalysisSettings) {
        update(drives.map(\.startDate)) {
            $0.recompute(settings)
            $0.recomputeSurfaceEvents(threshold: settings.surfaceThreshold)
        }
    }

    func deleteAllDrives() {
        while autoreleasepool(invoking: {
            let context = ModelContext(container)
            var next = FetchDescriptor<DriveSession>()
            next.fetchLimit = Self.batchSize
            guard let batch = try? context.fetch(next), !batch.isEmpty else { return false }
            batch.forEach(context.delete)
            return (try? context.save()) != nil
        }) {}
    }

    private func update(_ starts: [Date], _ change: (DriveSession) -> Void) {
        let unique = Array(Set(starts)).sorted(by: >)
        for from in stride(from: 0, to: unique.count, by: Self.batchSize) {
            if Task.isCancelled { return }
            autoreleasepool {
                let context = ModelContext(container)
                context.autosaveEnabled = false
                let batch = Array(unique[from..<min(from + Self.batchSize, unique.count)])
                do {
                    let sessions = try context.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { batch.contains($0.startDate) }))
                    sessions.forEach(change)
                    try context.save()
                } catch {
                    print("[StoreMaintenance] batch skipped, will retry next launch: \(error)")
                }
            }
        }
    }
}
