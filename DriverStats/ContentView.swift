//
//  ContentView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import CoreLocation
import SwiftData
import SwiftUI

struct ContentView: View {
    @State private var motion = MotionManager()
    @State private var location = LocationManager()
    @StateObject private var recorder = SessionRecorder()
    @State private var isTracking = false
    @Environment(\.modelContext) private var modelContext
    @Environment(DriveLibrary.self) private var library

    var body: some View {
        TabView {
            Tab("Record", systemImage: "gauge.with.dots.needle.67percent") {
                NavigationStack {
                    if isTracking {
                        TrackingView(motion: motion, location: location, isTracking: $isTracking)
                    } else {
                        ReadinessView(motion: motion, location: location, isTracking: $isTracking)
                    }
                }
            }

            Tab("Live", systemImage: "waveform.path") {
                NavigationStack {
                    SensorsView(motion: motion, location: location)
                }
            }

            Tab("Map", systemImage: "map") {
                NavigationStack {
                    AllDrivesMapTabView()
                }
            }

            Tab("History", systemImage: "clock.arrow.circlepath") {
                NavigationStack {
                    HistoryView()
                }
            }

            Tab("Settings", systemImage: "gearshape.fill") {
                NavigationStack {
                    SettingsView(motion: motion)
                }
            }
        }
        .tint(.accentColor)
        .environmentObject(recorder)
        .onAppear {
            location.requestPermissionAndStart()
            recorder.recoverDrafts(context: modelContext)
        }
        .syncingGPS(motion: motion, location: location)
        .task {
            await library.reload()
            library.resumeRecompute()
        }
    }
}

// Isolates the GPS→motion sync side effect so reading `location.lastUpdate` (~1 Hz) creates a
// dependency on this small modifier only, not on ContentView's body — which owns the entire
// TabView and would otherwise re-evaluate on every GPS fix.
private struct GPSToMotionSyncModifier: ViewModifier {
    let motion: MotionManager
    let location: LocationManager

    func body(content: Content) -> some View {
        content
            .onChange(of: location.lastUpdate) { _, _ in
                motion.updateFromGPS(
                    course: location.course,
                    speedMps: location.speed,
                    accuracyM: location.horizontalAccuracy,
                    coordinate: location.coordinate
                )
            }
    }
}

private extension View {
    func syncingGPS(motion: MotionManager, location: LocationManager) -> some View {
        modifier(GPSToMotionSyncModifier(motion: motion, location: location))
    }
}

#Preview {
    ContentView()
}
