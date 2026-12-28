//
//  SettingsView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import SwiftUI

struct SettingsView: View {
    @Bindable var motion: MotionManager
    @Environment(DriveLibrary.self) private var library
    @AppStorage("ds.showDrivingScore") private var showDrivingScore: Bool = true
    @AppStorage("ds.feltDirection") private var feltDirection: Bool = false
    @AppStorage("ds.storeRawData") private var storeRawData: Bool = true
    @AppStorage("ds.keepScreenOn") private var keepScreenOn: Bool = false
    @AppStorage("ds.mergeWindowMinutes") private var mergeWindowMinutes: Double = 15
    @AppStorage("ds.geoLabels") private var geoLabels: Bool = true

    @State private var showEraseConfirmation = false
    @State private var showRestoreConfirmation = false
    @State private var thumbnailCacheSize: Int = 0

    var body: some View {
        List {

            // MARK: Recording
            Section("Recording") {
                toggle("Keep screen on", isOn: $keepScreenOn)
                toggle("Ignore bumps", "Bumps are still counted, but don’t affect g-force stats.", isOn: $motion.suppressVerticalEvents)
                toggle("Smooth readings", "Filters out sensor noise.", isOn: $motion.autoSmooth)
                if motion.autoSmooth {
                    slider("Smoothing", value: $motion.autoSmoothWindowSeconds, in: 0.10...1.0, step: 0.05,
                           shown: String(format: "%.2f s", motion.autoSmoothWindowSeconds), low: "More detail", high: "Smoother")
                }
                toggle("Keep sensor data", "Lets past drives update when you change these settings. About 200 KB per 20 min.", isOn: $storeRawData)
            }

            // MARK: Detection Thresholds
            Section {
                slider("Hard event", "Counts acceleration, braking and cornering above this.",
                       value: $motion.hardThresholdG, in: 0.15...0.60, step: 0.05,
                       shown: String(format: "%.2f g", motion.hardThresholdG), low: "More events", high: "Fewer events")
                slider("Bump", "Counts bumps and potholes above this.",
                       value: $motion.surfaceThresholdG, in: 0.20...0.80, step: 0.05,
                       shown: String(format: "%.2f g", motion.surfaceThresholdG), low: "More bumps", high: "Fewer bumps")
            } header: {
                Text("Detection")
            } footer: {
                if library.recomputeState != .idle {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text("Updating past drives…")
                    }
                }
            }

            // MARK: Display
            Section("Display") {
                toggle("Show smoothness score", "0–100 per drive. Hard events, high g-force and jerk lower it.", isOn: $showDrivingScore)
                toggle("Show place names", "Turn off to show date and time.", isOn: $geoLabels)
                toggle("Show force you feel", "Braking moves the dot forward, as your body does.", isOn: $feltDirection)
            }

            // MARK: History
            Section("History") {
                NavigationLink(destination: NamedLocationsView()) {
                    label("Named Locations", "Name places like Home or Work.")
                }
                slider("Merge gap", "Longest break between drives you can merge.",
                       value: $mergeWindowMinutes, in: 5...60, step: 5,
                       shown: String(format: "%.0f min", mergeWindowMinutes), low: "5 min", high: "60 min")
            }

            // MARK: Test Data
            if TestDrives.isInstalled {
                Section("Test Data") {
                    toggle("Show test drives", "Made-up drives, only on this device.", isOn: Bindable(library).showTestDrives)
                }
            }

            // MARK: Storage & reset
            Section("Storage & Reset") {
                Button {
                    RouteSnapshotCache.shared.clearAll()
                    thumbnailCacheSize = 0
                } label: {
                    LabeledContent("Clear Map Previews", value: thumbnailCacheSize.formattedBytes)
                }
                .disabled(thumbnailCacheSize == 0)

                Button("Restore Default Settings") { showRestoreConfirmation = true }
                Button("Erase All Drives", role: .destructive) { showEraseConfirmation = true }
            }
            .onAppear {
                Task { thumbnailCacheSize = await Task.detached { RouteSnapshotCache.shared.diskSizeBytes }.value }
            }

            // MARK: About
            Section("About") {
                Link(destination: URL(string: "https://pierceoxley.ca/")!) { Label("Developer", systemImage: "person.circle") }
                Link(destination: URL(string: "https://github.com/Parcley27/Switchback")!) { Label("GitHub", systemImage: "arrow.up.forward.app") }
                LabeledContent("Version", value: appVersion)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Settings")
        .onChange(of: analysisSettings) { library.recomputeAll(analysisSettings) }
        .alert("Erase All Drives?", isPresented: $showEraseConfirmation) {
            Button("Erase All", role: .destructive, action: eraseAllDrives)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes every drive, including any copies in iCloud. This can’t be undone.")
        }
        .alert("Restore Default Settings?", isPresented: $showRestoreConfirmation) {
            Button("Restore", role: .destructive, action: restoreDefaults)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Your drives and named places stay.")
        }
    }

    // MARK: - Rows

    private func label(_ title: String, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func toggle(_ title: String, _ detail: String? = nil, isOn: Binding<Bool>) -> some View {
        Toggle(isOn: isOn) { label(title, detail) }.tint(.green)
    }

    private func slider(_ title: String, _ detail: String? = nil, value: Binding<Double>, in range: ClosedRange<Double>, step: Double,
                        shown: String, low: String, high: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                label(title, detail)
                Spacer(minLength: 12)
                Text(shown)
                    .font(.system(.headline, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
            }
            Slider(value: value, in: range, step: step) { Text(title) }
                .accessibilityValue(shown)
            HStack {
                Text(low)
                Spacer()
                Text(high)
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
    }

    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        return "Beta \(info?["CFBundleShortVersionString"] as? String ?? "") (\(info?["CFBundleVersion"] as? String ?? ""))"
    }

    private func restoreDefaults() {
        motion.hardThresholdG          = 0.30
        motion.surfaceThresholdG       = 0.40
        motion.autoSmoothWindowSeconds = 0.50
        motion.autoSmooth              = true
        motion.suppressVerticalEvents  = true
        keepScreenOn       = false
        storeRawData       = true
        showDrivingScore   = true
        geoLabels          = true
        feltDirection      = false
        mergeWindowMinutes = 15
    }

    private var analysisSettings: AnalysisSettings {
        AnalysisSettings(
            hardThreshold: motion.hardThresholdG, surfaceThreshold: motion.surfaceThresholdG,
            autoSmooth: motion.autoSmooth, smoothWindowSeconds: motion.autoSmoothWindowSeconds,
            suppressVertical: motion.suppressVerticalEvents)
    }

    private func eraseAllDrives() {
        RouteSnapshotCache.shared.clearAll()
        StatsCache.clear()
        Task {
            await StoreMaintenance(container: library.container).deleteAllDrives()
            await library.reload()
        }
    }
}
