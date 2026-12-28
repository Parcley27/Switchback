//
//  StoreTests.swift
//  DriverStatsTests
//
//  Opening old stores, upgrading them without touching the originals, and library-wide writes.
//

import Foundation
import SwiftData
import Testing
@testable import Switchback

extension SwitchbackTests {
    @MainActor struct StoreUpgradeTests {
        /// Every original column of a drive, as stored.
        private struct Originals: Equatable {
            let doubles: [[UInt64]], floats: [[UInt32]], types: [Int], text: [String], thumbnail: Data?
            @MainActor init(_ d: DriveSession) {
                doubles = [d.routeLatitudes, d.routeLongitudes, d.routeSpeeds, d.routeAltitudes, d.ggScatterLat, d.ggScatterFwd, d.peakEventLats, d.peakEventLons].map { $0.map(\.bitPattern) }
                floats = [d.rawFwd, d.rawLat, d.rawVert].map { $0.map(\.bitPattern) }
                types = d.peakEventTypes; text = d.peakEventFormatted; thumbnail = d.thumbnailPolyline
            }
        }

        @Test func aStoreFromThePreviousVersionOpensAndUpgrades() async throws {
            let url = try TestStore.newURL(), route = sampleRoute(seconds: 90), s = sampleSensors(seconds: 90)
            do {
                let old = try OldStore.open(at: url), c = ModelContext(old)
                let trip = OldStore.Trip(); trip.name = "Coast"; c.insert(trip)
                let place = OldStore.NamedLocation(); place.name = "Home"; c.insert(place)
                for i in 0..<3 {
                    let d = OldStore.DriveSession(); c.insert(d)
                    d.startDate = referenceDate + Double(i) * 3600; d.durationSeconds = 90; d.totalDistanceM = 1215; d.smoothnessScore = 71.5
                    d.startPlaceName = "Langley"; d.lapSplitSeconds = [44, 45]; d.driveModeRaw = i
                    d.routeLatitudes = route.lats; d.routeLongitudes = route.lons; d.routeSpeeds = route.speeds
                    d.routeAltitudes = i == 1 ? [7] : route.alts
                    d.rawFwd = s.fwd; d.rawLat = s.lat; d.rawVert = s.vert; d.ggScatterLat = s.ggLat; d.ggScatterFwd = s.ggFwd
                    d.peakEventTypes = [0]; d.peakEventLats = [49]; d.peakEventLons = [-122]; d.peakEventFormatted = ["54 km/h"]
                    if i < 2 { d.trip = trip }
                }
                try c.save()
            }

            let store = try TestStore(at: url)
            #expect(try store.count() == 3)
            let before = try (0..<3).map { Originals(try #require(try store.reloaded(referenceDate + Double($0) * 3600))) }
            #expect(before[0].floats[0].count == 900 && before[1].doubles[3].count == 1)

            let listed = try await store.summaries()
            #expect(listed.count == 3 && listed.allSatisfy(\.needsUpgrade) && listed.map(\.driveModeRaw) == [2, 1, 0])
            await StoreMaintenance(container: store.container).upgrade(listed, surfaceThreshold: 0.4)

            let after = try await store.summaries()
            #expect(after.allSatisfy { !$0.needsUpgrade && $0.routePointCount == 90 && $0.lapSplitCount == 2 && $0.thumbnailPolyline != nil })
            #expect(after.allSatisfy { $0.smoothnessScore == 71.5 && $0.startPlaceName == "Langley" })
            for i in 0..<3 {
                let d = try #require(try store.reloaded(referenceDate + Double(i) * 3600))
                #expect(Originals(d) == before[i], "originals of drive \(i) changed")
                #expect(d.route.lats == route.lats && d.route.alts == (i == 1 ? [7] : route.alts) && d.sensors == s)
                #expect(d.events.types == [0, 5] && d.trip?.name == (i < 2 ? "Coast" : nil))
            }
            #expect(try store.context.fetch(FetchDescriptor<NamedLocation>()).map(\.name) == ["Home"])
        }

        @Test func upgradingTwiceChangesNothing() async throws {
            let store = try TestStore()
            store.context.insert(makeOldFormatDrive()); try store.context.save()
            let maintenance = StoreMaintenance(container: store.container)
            await maintenance.upgrade(try await store.summaries(), surfaceThreshold: 0.4)
            let first = try #require(try store.reloaded(referenceDate)?.recording), key = first.key, revision = first.revision
            await maintenance.upgrade(try await store.summaries(), surfaceThreshold: 0.4)
            let again = try #require(try store.reloaded(referenceDate))
            #expect(again.recordings?.count == 1 && again.recording?.key == key && again.recording?.revision == revision)
        }

        @Test func drivesWithMissingPiecesUpgrade() async throws {
            let store = try TestStore()
            let noGPS = makeOldFormatDrive(start: referenceDate); noGPS.routeLatitudes = []; noGPS.routeLongitudes = []; noGPS.routeSpeeds = []; noGPS.routeAltitudes = []; noGPS.thumbnailPolyline = nil
            let onePoint = makeOldFormatDrive(start: referenceDate + 1000, seconds: 1)
            let noSensors = makeOldFormatDrive(start: referenceDate + 2000); noSensors.rawFwd = []; noSensors.rawLat = []; noSensors.rawVert = []
            for d in [noGPS, onePoint, noSensors] { store.context.insert(d) }
            try store.context.save()
            await StoreMaintenance(container: store.container).upgrade(try await store.summaries(), surfaceThreshold: 0.4)
            let after = try await store.summaries()
            #expect(after.map(\.needsUpgrade) == [false, false, false] && after.map(\.routePointCount) == [120, 1, 0])
            #expect(try store.reloaded(referenceDate)?.sensors.fwd.count == 1200)
        }

        @Test func aDriveStillBeingRecordedIsNotUpgraded() async throws {
            let store = try TestStore(), draft = makeOldFormatDrive()
            draft.isDraft = true; store.context.insert(draft); try store.context.save()
            await StoreMaintenance(container: store.container).upgrade(try await store.summaries(), surfaceThreshold: 0.4)
            #expect(try store.reloaded(referenceDate)?.recordings?.isEmpty != false)
        }

        @Test func routesAreAvailableBeforeTheUpgrade() async throws {
            let store = try TestStore()
            store.context.insert(makeOldFormatDrive()); try store.context.save()
            let index = try DriveIndex(storeURL: store.url), id = try #require(try await index.allDrives().first?.id)
            let before = try await index.routes([id], maxPoints: 100)
            #expect(before[id]?.isEmpty == false)
            await StoreMaintenance(container: store.container).upgrade(try await index.allDrives(), surfaceThreshold: 0.4)
            #expect(try await index.routes([id], maxPoints: 100)[id]?.count == 120)
        }
    }

    @MainActor struct StoreMaintenanceTests {
        @Test func recomputeReachesEveryDrive() async throws {
            let store = try TestStore()
            for i in 0..<9 { store.context.insert(makeDrive(start: referenceDate + Double(i) * 600, seconds: 60)) }   // more than two batches
            try store.context.save()
            let before = try await store.summaries()
            #expect(before.allSatisfy { $0.hardBrakingCount == 1 && $0.surfaceEventCount == 1 })
            await StoreMaintenance(container: store.container).recompute(before, AnalysisSettings(hardThreshold: 0.9, surfaceThreshold: 0.9))
            let after = try await store.summaries()
            #expect(after.allSatisfy { $0.hardBrakingCount == 0 && $0.surfaceEventCount == 0 && $0.smoothnessScore > before[0].smoothnessScore })
            #expect(try store.reloaded(referenceDate)?.events.types == [0])
        }

        /// The drive screen keeps its DriveSession while another tab is used, so this is: open a drive,
        /// change a threshold in Settings, go back, rename a place.
        @Test func editingAnOpenDriveKeepsRecomputedStats() async throws {
            let store = try TestStore()
            store.context.insert(makeDrive()); try store.context.save()
            let open = try #require(try store.context.fetch(FetchDescriptor<DriveSession>()).first)
            #expect(open.hardBrakingCount == 2)
            await StoreMaintenance(container: store.container).recompute(try await store.summaries(), AnalysisSettings(hardThreshold: 0.9))
            #expect(try store.reloaded(referenceDate)?.hardBrakingCount == 0)
            open.edit { $0.startPlaceName = "Renamed" }
            let saved = try #require(try store.reloaded(referenceDate))
            #expect(saved.startPlaceName == "Renamed")
            #expect(saved.hardBrakingCount == 0)
        }

        /// Same, but the drive was opened before its upgrade had attached the packed recording.
        @Test func editingADriveOpenedBeforeItsUpgradeKeepsTheRecording() async throws {
            let store = try TestStore()
            store.context.insert(makeOldFormatDrive()); try store.context.save()
            let open = try #require(try store.context.fetch(FetchDescriptor<DriveSession>()).first)
            #expect(open.recording == nil)
            await StoreMaintenance(container: store.container).upgrade(try await store.summaries(), surfaceThreshold: 0.4)
            open.edit { $0.startPlaceName = "Renamed" }
            let saved = try #require(try store.reloaded(referenceDate))
            #expect(saved.startPlaceName == "Renamed" && saved.recordings?.count == 1 && saved.recording?.routePointCount == 120)
            #expect(open.recording?.routePointCount == 120)
            #expect(try ModelContext(store.container).fetchCount(FetchDescriptor<DriveRecording>()) == 1)
        }

        /// Renames made while every drive is being recomputed: neither side may undo the other.
        @Test func editsDuringARecomputeAreNotLost() async throws {
            let store = try TestStore()
            for i in 0..<40 { store.context.insert(makeDrive(start: referenceDate + Double(i) * 600, seconds: 60)) }
            try store.context.save()
            let open = try store.context.fetch(FetchDescriptor<DriveSession>(sortBy: [SortDescriptor(\.startDate)]))
            let listed = try await store.summaries(), maintenance = StoreMaintenance(container: store.container)
            async let pass: Void = maintenance.recompute(listed, AnalysisSettings(hardThreshold: 0.9))
            for (i, d) in open.enumerated() { d.edit { $0.startPlaceName = "Place \(i)" }; await Task.yield() }
            await pass
            let after = try await store.summaries().reversed()
            #expect(after.map(\.startPlaceName) == (0..<40).map { "Place \($0)" })
            #expect(after.allSatisfy { $0.hardBrakingCount == 0 })
        }

        @Test func eraseRemovesDrivesAndRecordingsButNotPlacesOrTrips() async throws {
            let store = try TestStore(), trip = Trip(name: "Kept")
            store.context.insert(trip); store.context.insert(NamedLocation(name: "Home", latitude: 49, longitude: -122))
            for i in 0..<10 {
                let d = i % 2 == 0 ? makeDrive(start: referenceDate + Double(i) * 600) : makeOldFormatDrive(start: referenceDate + Double(i) * 600)
                store.context.insert(d); d.trip = trip
            }
            try store.context.save()
            await StoreMaintenance(container: store.container).deleteAllDrives()
            let c = ModelContext(store.container)
            #expect(try c.fetchCount(FetchDescriptor<DriveSession>()) == 0)
            #expect(try c.fetchCount(FetchDescriptor<DriveRecording>()) == 0)
            #expect(try c.fetchCount(FetchDescriptor<Trip>()) == 1)
            #expect(try c.fetchCount(FetchDescriptor<NamedLocation>()) == 1)
        }

        @Test func erasingAnEmptyStoreFinishes() async throws {
            let store = try TestStore()
            await StoreMaintenance(container: store.container).deleteAllDrives()
            #expect(try store.count() == 0)
        }
    }
}
