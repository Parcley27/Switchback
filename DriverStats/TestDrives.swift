//
//  TestDrives.swift
//  DriverStats
//

import Foundation
import SwiftData

/// Made-up drives for trying things out, in a store of their own. It has no iCloud sync, and the
/// app never creates it: Benchmarks/README.md explains how to copy one onto a device.
enum TestDrives {
    static let storeURL = URL.applicationSupportDirectory.appending(path: "TestDrives.store")
    static var isInstalled: Bool { FileManager.default.fileExists(atPath: storeURL.path) }

    static func open() throws -> ModelContainer {
        let schema = Schema([Item.self, DriveSession.self, DriveRecording.self, NamedLocation.self, Trip.self])
        return try ModelContainer(for: schema, configurations: ModelConfiguration(
            "TestDrives", schema: schema, url: storeURL, cloudKitDatabase: .none))
    }
}
