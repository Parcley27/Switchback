//
//  DriverStatsApp.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import SwiftUI
import SwiftData

@main
struct DriverStatsApp: App {
    @State private var library = DriveLibrary(container: DriverStatsApp.sharedModelContainer)

    private static let sharedModelContainer: ModelContainer = {
        let schema = Schema([
            Item.self,
            DriveSession.self,
            DriveRecording.self,
            NamedLocation.self,
            Trip.self,
        ])
        // Drives sync through the user's private iCloud database so a new phone or a reinstall
        // gets the full history instead of an empty local store.
        // CloudKit crashes an app signed without the iCloud entitlement, so such builds must set
        // NO_ICLOUD_SYNC. Never set it for a release.
        #if NO_ICLOUD_SYNC
        let database = ModelConfiguration.CloudKitDatabase.none
        #else
        let database = ModelConfiguration.CloudKitDatabase.private("iCloud.dev.PierceOxley.Switchback")
        #endif
        let syncedConfiguration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: false,
            cloudKitDatabase: database
        )

        do {
            return try ModelContainer(for: schema, configurations: [syncedConfiguration])
        } catch {
            // Never delete the store here: it may hold drives that exist nowhere else (they may not
            // have uploaded to iCloud yet). Open the same file without sync instead, so the data
            // stays visible and sync resumes on a later launch once the problem is fixed.
            print("[Container] CloudKit-backed container failed (\(error)) — opening local store without sync")
            let localConfiguration = ModelConfiguration(
                schema: schema,
                isStoredInMemoryOnly: false,
                cloudKitDatabase: .none
            )
            do {
                return try ModelContainer(for: schema, configurations: [localConfiguration])
            } catch {
                fatalError("Could not open ModelContainer: \(error)")
            }
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(library)
        }
        .modelContainer(Self.sharedModelContainer)
    }
}
