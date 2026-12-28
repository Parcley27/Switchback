//
//  TestDrivesTests.swift
//  DriverStatsTests
//
//  The separate store of made-up drives and its switch. The app only looks for that store at one
//  fixed path, so these run in the simulator alone, and only when no test drives are installed there.
//

import Foundation
import SwiftData
import Testing
@testable import Switchback

@MainActor private enum TestDriveFiles {
    static let marker = URL.applicationSupportDirectory.appending(path: "TestDrives.from-tests")
    static func remove() {
        for name in ["TestDrives.store", "TestDrives.store-wal", "TestDrives.store-shm", ".TestDrives_SUPPORT"] {
            try? FileManager.default.removeItem(at: URL.applicationSupportDirectory.appending(path: name))
        }
        try? FileManager.default.removeItem(at: marker)
    }
    /// False when the path is taken by drives these tests didn't put there.
    static var isFree: Bool {
        #if targetEnvironment(simulator)
        if FileManager.default.fileExists(atPath: marker.path) { remove() }   // a run that was stopped halfway
        return !TestDrives.isInstalled
        #else
        return false
        #endif
    }
}

extension SwitchbackTests {
    @MainActor
    @Suite(.enabled("needs the simulator, without test drives of its own") { await TestDriveFiles.isFree })
    struct TestDrivesTests {
        /// One real and two test drives. Row numbers overlap between the two stores on purpose.
        private func withBothStores(_ body: (TestStore, DriveLibrary) async throws -> Void) async throws {
            try Data().write(to: TestDriveFiles.marker)
            defer { TestDriveFiles.remove() }
            let made = try TestDrives.open()
            for i in 0..<2 { made.mainContext.insert(makeDrive(start: referenceDate + 60 + Double(i) * 600, seconds: 30, places: ("Testville", nil))) }
            try made.mainContext.save()
            let store = try TestStore()
            store.context.insert(makeDrive(seconds: 60, places: ("Realtown", nil))); try store.context.save()
            let library = DriveLibrary(container: store.container)
            library.showTestDrives = true
            await library.reload()
            try await body(store, library)
            // Stop reading the test store before its files go.
            library.showTestDrives = false
            _ = await settles { !library.drives.contains(where: \.isTest) }
            try await Task.sleep(for: .milliseconds(300))
        }

        @Test func bothStoresAreListedTogetherAndCanBeSwitched() async throws {
            try await withBothStores { store, library in
                #expect(library.drives.map(\.isTest) == [true, true, false] && library.stats?.driveCount == 3)
                library.showTestDrives = false
                #expect(await settles { library.drives.map(\.startPlaceName) == ["Realtown"] && library.stats?.driveCount == 1 })
                let relaunched = DriveLibrary(container: store.container)
                #expect(!relaunched.showTestDrives)
                library.showTestDrives = true
                #expect(await settles { library.drives.count == 3 && library.stats?.driveCount == 3 })
            }
        }

        @Test func editsAndDeletesStayInTheirOwnStore() async throws {
            try await withBothStores { store, library in
                let real = try #require(library.drives.first { !$0.isTest }), test = try #require(library.drives.first { $0.isTest && $0.id.key == real.id.key })
                #expect(library.session(real.id, in: store.context)?.startPlaceName == "Realtown")
                #expect(library.session(test.id, in: store.context)?.startPlaceName == "Testville")
                let routes = await library.routes([real.id, test.id], maxPoints: 1000)
                #expect(routes[real.id]?.count == 60 && routes[test.id]?.count == 30)

                library.session(test.id, in: store.context)?.startPlaceName = "Moved"
                library.save(store.context)
                #expect(await settles { library.search("moved").map(\.id) == [test.id] })
                #expect(try store.reloaded(referenceDate)?.startPlaceName == "Realtown")

                library.delete([test.id], in: store.context)
                await library.reload()
                #expect(library.drives.count == 2 && !library.drives.contains { $0.id == test.id })
                #expect(try store.count() == 1)
                #expect(library.session(real.id, in: store.context) != nil)
            }
        }

        @Test func erasingRealDrivesLeavesTestDrives() async throws {
            try await withBothStores { store, library in
                await StoreMaintenance(container: store.container).deleteAllDrives()
                #expect(await settles { library.drives.count == 2 && library.drives.allSatisfy(\.isTest) })
            }
        }
    }
}

extension SwitchbackTests {
    /// Not a test of the app: rewrites DriverStatsUITests/UITestDrives.store, the drives the UI tests
    /// open. Only needed if a model change stops the app from opening the current file:
    ///
    ///     TEST_RUNNER_WRITE_UI_TEST_DRIVES=/full/path/UITestDrives.store xcodebuild test … \
    ///         -only-testing:SwitchbackTests/SwitchbackTests/UITestDrivesFile
    ///     sqlite3 UITestDrives.store "pragma wal_checkpoint(truncate)"   # then delete -wal and -shm
    @MainActor
    @Suite(.enabled(if: ProcessInfo.processInfo.environment["WRITE_UI_TEST_DRIVES"] != nil, "only runs when asked to rewrite the file"))
    struct UITestDrivesFile {
        @Test func write() throws {
            let path = try #require(ProcessInfo.processInfo.environment["WRITE_UI_TEST_DRIVES"])
            let store = try TestStore(at: URL(filePath: path))
            for (i, places) in [("Zebra Flats", "Maple Ridge"), ("Harbour", "Hilltop"), ("Quarry", nil)].enumerated() {
                store.context.insert(makeDrive(start: referenceDate + Double(i) * 7200, seconds: 120, places: places,
                                               route: sampleRoute(seconds: 120, lat: 49 + Double(i) * 0.05)))
            }
            try store.context.save()
        }
    }
}
