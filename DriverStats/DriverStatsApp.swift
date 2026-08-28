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
    @State private var migration = MigrationState()

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([
            Item.self,
            DriveSession.self,
            NamedLocation.self,
            Trip.self,
        ])
        let modelConfiguration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)

        do {
            return try ModelContainer(for: schema, configurations: [modelConfiguration])
        } catch {
            // Schema migration failure (e.g. after adding @Attribute(.externalStorage)).
            // Delete the existing store and start fresh rather than crashing.
            print("[Diag][Container] migration failed (\(error)) — destroying store and recreating")
            let storeURL = modelConfiguration.url
            try? FileManager.default.removeItem(at: storeURL)
            try? FileManager.default.removeItem(at: storeURL.appendingPathExtension("shm"))
            try? FileManager.default.removeItem(at: storeURL.appendingPathExtension("wal"))
            do {
                return try ModelContainer(for: schema, configurations: [modelConfiguration])
            } catch {
                fatalError("Could not recreate ModelContainer after store reset: \(error)")
            }
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(migration)
        }
        .modelContainer(sharedModelContainer)
    }
}
