//
//  LibraryTests.swift
//  DriverStatsTests
//
//  The list behind History, the map, trips, and statistics.
//

import CoreLocation
import Foundation
import SwiftData
import Testing
@testable import Switchback

extension SwitchbackTests {
    @MainActor struct LibraryTests {
        /// Five one-minute drives an hour apart, the last one newest.
        private func filled(_ places: [(String?, String?)] = Array(repeating: (nil, nil), count: 5)) async throws -> (TestStore, DriveLibrary) {
            let store = try TestStore()
            for (i, p) in places.enumerated() { store.context.insert(makeDrive(start: referenceDate + Double(i) * 3600, seconds: 60, places: p)) }
            try store.context.save()
            let library = store.library()
            await library.reload()
            return (store, library)
        }

        @Test func emptyStoreLoads() async throws {
            let library = try TestStore().library()
            await library.reload()
            #expect(library.isLoaded && library.drives.isEmpty && library.stats?.driveCount == 0)
            #expect(library.search("home").isEmpty && library.search("").isEmpty)
        }

        @Test func listsNewestFirstWithEveryLightValue() async throws {
            let (store, library) = try await filled()
            #expect(library.drives.map(\.startDate) == (0..<5).reversed().map { referenceDate + Double($0) * 3600 })
            for row in library.drives {
                let full = try #require(library.session(row.id, in: store.context))
                #expect(row == DriveSummary(full, id: row.id))   // column reads agree with the model
            }
        }

        @Test func draftsAreListedButNotCounted() async throws {
            let (store, library) = try await filled()
            let draft = DriveSession(); draft.isDraft = true; draft.startDate = referenceDate + 90_000
            store.context.insert(draft); try store.context.save()
            #expect(await settles { library.drives.count == 6 })
            #expect(library.drives[0].isDraft && library.stats?.driveCount == 5)
        }

        @Test func drivesThatStartedTogetherStayApart() async throws {
            let store = try TestStore()
            for name in ["One", "Two"] { store.context.insert(makeDrive(places: (name, nil))) }
            try store.context.save()
            let library = store.library(); await library.reload()
            #expect(Set(library.drives.map(\.id)).count == 2)
            for d in library.drives { #expect(library.session(d.id, in: store.context)?.startPlaceName == d.startPlaceName) }
        }

        @Test func searchMatchesLabelsAndDatesIgnoringCase() async throws {
            let (_, library) = try await filled([("Langley", "Surrey"), ("Café Noir", nil), (nil, nil), ("SURREY", nil), ("Langley", "Langley")])
            #expect(library.search("surrey").map(\.startPlaceName) == ["SURREY", "Langley"])
            #expect(library.search("ley → sur").count == 1)
            #expect(library.search("CAFE\u{301}").count == 1)   // é typed as e + accent
            #expect(library.search("zzz").isEmpty && library.search("").count == 5)
            let date = library.drives[0].startDate.formatted(date: .abbreviated, time: .omitted)
            #expect(library.search(date.uppercased()).count >= 1)
            // Nothing matches across the end of the label into the date.
            let month = library.drives[3].startDate.formatted(date: .abbreviated, time: .shortened).prefix(3)
            #expect(library.search("noir" + month).isEmpty)
        }

        @Test func aRenameReachesTheListAndSearch() async throws {
            let (store, library) = try await filled()
            let id = library.drives[2].id
            library.session(id, in: store.context)?.startPlaceName = "Zebra Crossing"
            try store.context.save()
            #expect(await settles { library.search("zebra").map(\.id) == [id] })
        }

        @Test func deleteIsImmediateAndPermanent() async throws {
            let (store, library) = try await filled()
            let gone = Set(library.drives.prefix(2).map(\.id)), first = try #require(gone.first)
            library.delete(gone, in: store.context)
            #expect(library.drives.count == 3 && library.search("").count == 3)
            #expect(library.session(first, in: store.context) == nil)
            await library.reload()
            #expect(library.drives.count == 3 && library.drives.allSatisfy { !gone.contains($0.id) })
            let c = ModelContext(store.container)
            #expect(try c.fetchCount(FetchDescriptor<DriveSession>()) == 3)
            #expect(try c.fetchCount(FetchDescriptor<DriveRecording>()) == 3)
        }

        @Test func deletingADriveAlreadyGoneElsewhereIsHarmless() async throws {
            let (store, library) = try await filled()
            let id = library.drives[0].id, start = library.drives[0].startDate
            let other = ModelContext(store.container)
            other.delete(try #require(try other.fetch(FetchDescriptor<DriveSession>(predicate: #Predicate { $0.startDate == start })).first))
            try other.save()
            library.delete([id], in: store.context)
            #expect(library.drives.count == 4)
            await library.reload()
            #expect(library.drives.count == 4)
        }

        @Test func totalsFollowADelete() async throws {
            let (store, library) = try await filled()
            #expect(library.stats?.driveCount == 5)
            library.delete([library.drives[0].id], in: store.context)
            let updated = await settles(within: 2) { library.stats?.driveCount == 4 }
            #expect(updated)
        }

        @Test func theLastOfSeveralSettingChangesWins() async throws {
            let (_, library) = try await filled()
            library.recomputeAll(AnalysisSettings(hardThreshold: 0.9), after: .zero)
            library.recomputeAll(AnalysisSettings(hardThreshold: 0.1), after: .milliseconds(50))
            library.recomputeAll(AnalysisSettings(hardThreshold: 0.8), after: .milliseconds(50))
            #expect(library.recomputeState == .waiting)
            #expect(await settles { library.recomputeState == .idle })
            #expect(library.drives.allSatisfy { $0.hardBrakingCount == 0 })
            #expect(!UserDefaults.standard.bool(forKey: "ds.recomputePending"))
        }

        @Test func aRecomputeCutOffByClosingTheAppResumes() async throws {
            let (_, library) = try await filled()
            library.resumeRecompute()
            #expect(library.recomputeState == .idle)   // nothing pending
            let threshold = UserDefaults.standard.object(forKey: "ds.hardThreshold")
            defer { UserDefaults.standard.set(threshold, forKey: "ds.hardThreshold") }
            UserDefaults.standard.set(0.9, forKey: "ds.hardThreshold")
            UserDefaults.standard.set(true, forKey: "ds.recomputePending")
            library.resumeRecompute()
            #expect(await settles { library.recomputeState == .idle && library.drives.allSatisfy { $0.hardBrakingCount == 0 } })
        }

        @Test func placesNameTheDrivesThatStartOrEndThere() async throws {
            let (store, library) = try await filled([("Langley", "Surrey"), ("Old Home", nil), (nil, nil)])
            let start = sampleRoute(seconds: 60).lats[0], startLon = sampleRoute(seconds: 60).lons[0]
            let home = NamedLocation(name: "Home", latitude: start, longitude: startLon, radius: 100)
            store.context.insert(home)
            library.applyPlaceNames()
            #expect(await settles { library.drives.allSatisfy { $0.startPlaceName == "Home" } })
            #expect(library.drives.map(\.endPlaceName) == [nil, nil, "Surrey"])   // ends elsewhere: left alone

            store.context.delete(home)
            library.applyPlaceNames(clearing: ["Home"])
            #expect(await settles { library.drives.allSatisfy { $0.startPlaceName == nil } })
            #expect(library.drives.map(\.endPlaceName) == [nil, nil, "Surrey"])
        }

        @Test func mergingReplacesBothDrives() async throws {
            let (store, library) = try await filled()
            let a = try #require(library.session(library.drives[1].id, in: store.context)), b = try #require(library.session(library.drives[0].id, in: store.context))
            let merged = DriveSession(merging: a, with: b); merged.recompute(AnalysisSettings())
            store.context.insert(merged); store.context.delete(a); store.context.delete(b); try store.context.save()
            #expect(await settles { library.drives.count == 4 && library.drives[0].routePointCount == 120 })
            #expect(try store.reloaded(referenceDate + 3 * 3600)?.route.count == 120)
            #expect(try ModelContext(store.container).fetchCount(FetchDescriptor<DriveRecording>()) == 4)
        }

        @Test func tripsFollowTheirDrives() async throws {
            let (store, library) = try await filled()
            let trip = Trip(name: "Weekend"); store.context.insert(trip)
            #expect(library.drives(inTrip: trip).isEmpty)   // not saved yet
            let ids = library.drives.prefix(3).map(\.id)
            for id in ids { library.session(id, in: store.context)?.trip = trip }
            try store.context.save()
            #expect(await settles { library.drives(inTrip: trip).map(\.id) == ids.reversed() })   // oldest first

            library.delete([ids[0]], in: store.context)
            #expect(library.drives(inTrip: trip).map(\.id) == [ids[2], ids[1]])
            library.session(ids[1], in: store.context)?.trip = nil; try store.context.save()
            #expect(await settles { library.drives(inTrip: trip).map(\.id) == [ids[2]] })

            store.context.delete(trip); try store.context.save()
            #expect(await settles { library.drives.allSatisfy { $0.tripID == nil } })
            #expect(library.drives.count == 4)   // deleting a trip keeps its drives
        }

        @Test func oldDrivesUpgradeThemselvesAndWorkMeanwhile() async throws {
            let store = try TestStore()
            for i in 0..<6 { store.context.insert(makeOldFormatDrive(start: referenceDate + Double(i) * 600)) }
            try store.context.save()
            let library = store.library(); await library.reload()
            let waiting = try #require(library.drives.first)
            #expect(waiting.needsUpgrade && waiting.thumbnailCoordinates.count >= 2)
            let ends = try #require(library.endpoints(of: waiting, in: store.context))
            #expect(ends.start.latitude == 49 && ends.end.latitude == sampleRoute(seconds: 120).lats[119])
            #expect(await settles { library.drives.count == 6 && !library.drives.contains(where: \.needsUpgrade) })
            #expect(library.endpoints(of: library.drives[0], in: store.context)?.end.latitude == ends.end.latitude)
        }

        @Test func theListAndTheDriveUseTheSameSyncedCopy() async throws {
            let (store, library) = try await filled()
            let id = library.drives[0].id, drive = try #require(library.session(id, in: store.context))
            let copy = DriveRecording(); copy.key = "0"; copy.revision = 10; copy.store(sampleRoute(seconds: 7))
            store.context.insert(copy); copy.drive = drive; try store.context.save()
            #expect(await settles { library.drives.first { $0.id == id }?.routePointCount == 7 })
            #expect(drive.route.count == 7)
            #expect(await library.routes([id], maxPoints: 100)[id]?.count == 7)
        }
    }
}
