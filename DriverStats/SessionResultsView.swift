//
//  SessionResultsView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import Charts
import CoreLocation
import MapKit
import SwiftData
import SwiftUI

// MARK: - Session Result model

struct SessionResult: Identifiable {
    let id = UUID()
    let stats: SessionStats
    let track: [RoutePoint]
    let peakEvents: [PeakEvent]
    var ggSamples: [GGPoint] = []
    var rawFwd: [Float] = []
    var rawLat: [Float] = []
    var rawVert: [Float] = []
    var lapSplits: [Double] = []
}

// MARK: - Results sheet (shown immediately after Stop)

struct SessionResultsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.displayScale) private var displayScale
    @EnvironmentObject private var recorder: SessionRecorder
    let result: SessionResult

    @State private var didSave = false
    @State private var isSaving = false
    @State private var detail: DriveDetail

    init(result: SessionResult) {
        self.result = result
        _detail = State(initialValue: DriveDetail(result))
    }

    var body: some View {
        NavigationStack {
            DriveSessionContent(
                detail: detail,
                stats: result.stats,
                lapSplits: result.lapSplits
            )
            .navigationTitle("Drive Summary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    if isSaving {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Saving…").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                guard !didSave else { return }
                didSave = true
                let session = recorder.finalize(result: result, context: modelContext)
                guard let first = result.track.first, let last = result.track.last,
                      result.track.count >= 2 else { return }
                let startCoord = first.coordinate
                let endCoord = last.coordinate
                let scale = displayScale
                isSaving = true
                Task {
                    await geocodePlaceNames(session: session, start: startCoord, end: endCoord)
                    try? modelContext.save()
                    await fillRouteGaps(session: session, context: modelContext)
                    await precacheThumbnails(for: session, scale: scale)
                    isSaving = false
                }
            }
        }
    }

    @MainActor
    private func geocodePlaceNames(session: DriveSession,
                                   start: CLLocationCoordinate2D,
                                   end: CLLocationCoordinate2D) async {
        let descriptor = FetchDescriptor<NamedLocation>()
        let namedLocations = (try? modelContext.fetch(descriptor)) ?? []

        let namedStart = namedLocations.name(for: start)
        let namedEnd = namedLocations.name(for: end)

        if namedStart != nil && namedEnd != nil {
            session.startPlaceName = namedStart
            session.endPlaceName = namedEnd
        } else if let n = namedStart {
            session.startPlaceName = n
            session.endPlaceName = await reverseName(coordinate: end)
        } else if let n = namedEnd {
            session.endPlaceName = n
            session.startPlaceName = await reverseName(coordinate: start)
        } else {
            async let startName = reverseName(coordinate: start)
            async let endName = reverseName(coordinate: end)
            session.startPlaceName = await startName
            session.endPlaceName = await endName
        }
    }

    private func reverseName(coordinate: CLLocationCoordinate2D) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        return await withCheckedContinuation { continuation in
            request.getMapItems { items, _ in
                let item = items?.first
                continuation.resume(returning: item?.addressRepresentations?.cityName)
            }
        }
    }
}

// MARK: - Saved session detail (opened from History)

/// Opens one drive's full recording only when its screen is actually shown.
struct DriveDetailScreen: View {
    let id: RowID
    @Environment(DriveLibrary.self) private var library
    @Environment(\.modelContext) private var modelContext
    @State private var session: DriveSession?
    @State private var isMissing = false

    var body: some View {
        if let session {
            DriveSessionView(session: session)
                .modelContext(library.context(for: id, default: modelContext))
        } else if isMissing {
            ContentUnavailableView("Drive not available", systemImage: "car.fill",
                                   description: Text("This drive may have been deleted on another device."))
        } else {
            Color(.systemGroupedBackground).ignoresSafeArea().onAppear {
                session = library.session(id, in: modelContext)
                isMissing = session == nil
            }
        }
    }
}

struct DriveSessionView: View {
    let session: DriveSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @State private var showingSplitSheet = false
    @State private var showingNameStartSheet = false
    @State private var showingNameEndSheet = false
    @State private var renamingStart = false
    @State private var renamingEnd = false
    @State private var pendingPlaceName = ""
    @State private var detail: DriveDetail
    private var stats: SessionStats { SessionStats(restoringFrom: session) }

    init(session: DriveSession) {
        self.session = session
        _detail = State(initialValue: DriveDetail(session))
    }

    var body: some View {
        DriveSessionContent(
            detail: detail,
            stats: stats,
            lapSplits: session.lapSplitSeconds,
            dataSize: session.estimatedSizeBytes,
            driveMode: session.driveMode
        )
        // Gap filling can add route points in the background after a drive is saved.
        .onChange(of: session.routePointCount) { detail = DriveDetail(session) }
        .navigationTitle(session.routeLabel ?? "Drive Summary")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                if session.driveMode == .autoGenerated {
                    Label(session.driveMode.label, systemImage: session.driveMode.sfSymbol)
                        .foregroundStyle(session.driveMode.color)
                } else {
                    Menu {
                        Picker("Drive Mode", selection: Binding(
                            get: { session.driveMode },
                            set: { session.driveMode = $0; try? modelContext.save() }
                        )) {
                            ForEach(DriveMode.allCases.filter { $0 != .autoGenerated }, id: \.self) { mode in
                                Label(mode.label, systemImage: mode.sfSymbol).tag(mode)
                            }
                        }
                        if detail.track.count >= 2 {
                            Divider()
                            Button {
                                pendingPlaceName = session.startPlaceName ?? ""
                                renamingStart = true
                            } label: {
                                Label("Rename Start Place…", systemImage: "pencil")
                            }
                            Button {
                                pendingPlaceName = session.endPlaceName ?? ""
                                renamingEnd = true
                            } label: {
                                Label("Rename End Place…", systemImage: "pencil")
                            }
                            Divider()
                            Button {
                                showingNameStartSheet = true
                            } label: {
                                Label("Save Start as Named Location", systemImage: "mappin.circle")
                            }
                            Button {
                                showingNameEndSheet = true
                            } label: {
                                Label("Save End as Named Location", systemImage: "mappin.circle.fill")
                            }
                        }
                        if detail.track.count >= 4 {
                            Divider()
                            Button {
                                showingSplitSheet = true
                            } label: {
                                Label("Split Drive", systemImage: "scissors")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $showingSplitSheet) {
            SplitSessionSheet(session: session, detail: detail, onSplitComplete: { dismiss() })
        }
        .sheet(isPresented: $showingNameStartSheet) {
            NamedLocationFormView(existing: nil, initialCoordinate: session.startCoordinate)
        }
        .sheet(isPresented: $showingNameEndSheet) {
            NamedLocationFormView(existing: nil, initialCoordinate: session.endCoordinate)
        }
        .alert("Rename Start Place", isPresented: $renamingStart) {
            TextField("Place name", text: $pendingPlaceName)
            Button("Save") {
                let v = pendingPlaceName.trimmingCharacters(in: .whitespaces)
                session.startPlaceName = v.isEmpty ? nil : v
                try? modelContext.save()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Rename End Place", isPresented: $renamingEnd) {
            TextField("Place name", text: $pendingPlaceName)
            Button("Save") {
                let v = pendingPlaceName.trimmingCharacters(in: .whitespaces)
                session.endPlaceName = v.isEmpty ? nil : v
                try? modelContext.save()
            }
            Button("Cancel", role: .cancel) {}
        }
    }
}

// MARK: - Shared visual content

private struct DriveSessionContent: View {
    let detail: DriveDetail
    let stats: SessionStats
    var lapSplits: [Double] = []
    var dataSize: Int? = nil
    var driveMode: DriveMode = .normal

    @AppStorage("ds.feltDirection") private var feltDirection: Bool = false

    @State private var showingFullscreenMap = false
    @State private var scrub = ScrubState()

    private let G = 9.80665

    private var gmax: Double { max(stats.peakNetAccel * 1.3, 0.5) }

    // Full scatter when available; fall back to 4 axis-peak markers for stored sessions.
    // Coordinates are in motion space; negate both axes for felt-direction display.
    private var ggPoints: [GGPoint] {
        let raw: [GGPoint]
        if !detail.ggSamples.isEmpty {
            raw = detail.ggSamples
        } else {
            guard stats.peakNetAccel > 0 else { return [] }
            raw = [
                GGPoint(lat: 0,               fwd: stats.peakForward,  isPeak: true),
                GGPoint(lat: 0,               fwd: stats.peakBraking,  isPeak: true),
                GGPoint(lat: stats.peakRight,  fwd: 0,                 isPeak: true),
                GGPoint(lat: stats.peakLeft,   fwd: 0,                 isPeak: true),
            ]
        }
        guard feltDirection else { return raw }
        return raw.map { GGPoint(lat: -$0.lat, fwd: -$0.fwd, isPeak: $0.isPeak) }
    }

    var body: some View {
        List {

            // Route map + speed legend
            if detail.track.count >= 2 {
                Section {
                    VStack(spacing: 0) {
                        ScrubbableRouteMap(detail: detail, scrub: scrub,
                                           trackColor: driveMode != .normal ? driveMode.uiColor : nil)
                            .frame(height: 200)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(alignment: .topTrailing) {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.caption.weight(.semibold))
                                    .padding(7)
                                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 7))
                                    .padding(8)
                            }
                            .onTapGesture { showingFullscreenMap = true }
                        if driveMode == .normal {
                            speedLegend.padding(.top, 10)
                        } else {
                            modeLegend.padding(.top, 10)
                        }
                    }
                }
                .sheet(isPresented: $showingFullscreenMap) {
                    NavigationStack {
                        FullscreenRouteView(detail: detail)
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle("Route")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarTrailing) {
                                Button("Done") { showingFullscreenMap = false }
                            }
                        }
                    }
                }
            }

            // Two dials: top speed + peak net g
            Section {
                HStack(spacing: 16) {
                    Spacer()
                    Dial(value: stats.maxSpeedMps * 3.6, max: 200,
                         unit: "km/h", label: "top speed",
                         size: 130, zone: .accentColor)
                    Spacer()
                    Dial(value: stats.peakNetAccel, max: 1,
                         unit: "g", label: "peak net",
                         size: 130, zone: .orange, decimals: 2)
                    Spacer()
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            // Speed + elevation charts
            if !detail.track.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("Speed over time").font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            ScrubReadout(scrub: scrub, data: detail.speedsKph, format: "%.0f km/h", color: .accentColor,
                                         idle: String(format: "max %.0f km/h", detail.maxSpeedKph))
                        }
                        ScrubSpeedChart(series: detail.speedSeries, color: .accentColor, scrub: scrub)
                        ScrubGForceReadout(detail: detail, scrub: scrub, spacing: 4)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.top, 1)
                    }
                    if detail.hasElevation {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text("Elevation").font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                ScrubReadout(scrub: scrub, data: detail.altitudes, format: "%.0f m", color: .green,
                                             idle: String(format: "+%.0f / −%.0f m", detail.elevationGain, detail.elevationLoss))
                            }
                            ScrubSpeedChart(series: detail.altitudeSeries, color: .green, scrub: scrub)
                        }
                    }
                }
            }

            // Overview stat cells
            Section {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    StatCell(label: "Duration",
                             value: formatDuration(stats.durationSeconds),
                             sub: "moving \(formatDuration(stats.movingTimeSeconds))")
                    StatCell(label: "Distance",
                             value: String(format: "%.1f", stats.totalDistanceM / 1000),
                             unit: "km")
                    StatCell(label: "Avg speed",
                             value: String(format: "%.0f", stats.avgSpeedMps * 3.6),
                             unit: "km/h",
                             sub: "moving \(Int(stats.avgMovingSpeedMps * 3.6))")
                    StatCell(label: "Stops",
                             value: "\(stats.stopCount)",
                             sub: "\(formatDuration(stats.stoppingTimeSeconds)) idle")
                    StatCell(label: "Hard events",
                             value: "\(stats.hardAccelCount + stats.hardBrakingCount + stats.hardCorneringCount)",
                             sub: "\(stats.hardAccelCount)A · \(stats.hardBrakingCount)B · \(stats.hardCorneringCount)C",
                             accent: true)
                    StatCell(label: "Surface", value: "\(stats.surfaceEventCount)", sub: "bumps")
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 12, trailing: 16))
            }
            // Laps — only shown when the driver completed at least one circuit
            if !lapSplits.isEmpty {
                Section {
                    let fastest = lapSplits.min() ?? 0
                    let slowest = lapSplits.max() ?? 0
                    ForEach(lapSplits.indices, id: \.self) { i in
                        let t = lapSplits[i]
                        LabeledContent("Lap \(i + 1)") {
                            Text(formatDuration(t))
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(
                                    lapSplits.count > 1 && t == fastest ? Color.green
                                    : lapSplits.count > 1 && t == slowest ? Color.orange
                                    : Color.secondary
                                )
                        }
                    }
                    if lapSplits.count >= 2 {
                        LabeledContent("Fastest") {
                            Text(formatDuration(fastest))
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.green)
                        }
                        LabeledContent("Slowest") {
                            Text(formatDuration(slowest))
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(.orange)
                        }
                    }
                    
                } header: {
                    sectionHeader("Laps", note: "\(lapSplits.count) \(lapSplits.count == 1 ? "lap" : "laps")")
                } footer: {
                    Text("Laps use the recording start point as the finish line. GPS accuracy and circuit shape may affect detection.")
                }
            }
            
            // Session timing + data size
            Section("Session Data Information") {
                LabeledContent("Started", value: stats.startDate.formatted(date: .abbreviated, time: .shortened))
                if let end = stats.endDate {
                    LabeledContent("Ended", value: end.formatted(date: .abbreviated, time: .shortened))
                }
                if let size = dataSize {
                    LabeledContent("Recorded data", value: size.formattedBytes)
                }
            }


            // g-g Envelope
            if !ggPoints.isEmpty {
                Section {
                    HStack { Spacer()
                        GGDiagram(points: ggPoints, gmax: gmax, size: 200, showEnvelope: true,
                                  isFelt: feltDirection, hardThreshold: stats.hardThresholdG)
                    Spacer() }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                } header: {
                    HStack(alignment: .firstTextBaseline) {
                        Text("g-g Envelope").textCase(nil)
                        Spacer()
                        Text("peak markers").font(.caption2.monospaced()).foregroundStyle(.tertiary).textCase(nil)
                    }
                }
            }

            // Longitudinal
            Section {
                statRow("Peak acceleration",   fg(stats.peakForward, signed: true),  fm(stats.peakForward, signed: true))
                statRow("Peak braking",        fg(stats.peakBraking, signed: true),  fm(stats.peakBraking, signed: true))
                statRow("Average |a|",         fg(stats.avgLongitudinalAbs),         fm(stats.avgLongitudinalAbs))
                statRow("RMS",                 fg(stats.rmsForward),                 fm(stats.rmsForward))
                LabeledContent("Hard accel / brake",       value: "\(stats.hardAccelCount) / \(stats.hardBrakingCount)")
                LabeledContent("Avg jerk |longitudinal|",  value: String(format: "%.2f g/s", stats.avgJerkLongitudinalAbs))
                LabeledContent("Peak jerk fwd / brake",    value: String(format: "%.1f / %.1f g/s", stats.peakJerkForward, abs(stats.peakJerkBraking)))
            } header: {
                sectionHeader("Longitudinal", note: "m/s² · g")
            }

            // Lateral
            Section {
                statRow("Peak right",      fg(stats.peakRight, signed: true),  fm(stats.peakRight, signed: true))
                statRow("Peak left",       fg(stats.peakLeft, signed: true),   fm(stats.peakLeft, signed: true))
                statRow("Average |a|",     fg(stats.avgLateralAbs),            fm(stats.avgLateralAbs))
                statRow("RMS",             fg(stats.rmsLateral),               fm(stats.rmsLateral))
                LabeledContent("Hard cornering",      value: "\(stats.hardCorneringCount)")
                LabeledContent("Avg jerk |lateral|",  value: String(format: "%.2f g/s", stats.avgJerkLateralAbs))
                LabeledContent("Peak jerk R / L",     value: String(format: "%.1f / %.1f g/s", stats.peakJerkRight, abs(stats.peakJerkLeft)))
            } header: {
                sectionHeader("Lateral", note: "m/s² · g")
            }

            // Vertical & Net
            Section {
                LabeledContent("Surface events", value: "\(stats.surfaceEventCount)")
                LabeledContent("Peak up / down",  value: String(format: "%+.2f / %.2f g", stats.peakUp, stats.peakDown))
                statRow("Average |vertical|",    fg(stats.avgVerticalAbs),   fm(stats.avgVerticalAbs))
                statRow("RMS vertical",          fg(stats.rmsVertical),      fm(stats.rmsVertical))
                statRow("Net peak acceleration", fg(stats.peakNetAccel),     fm(stats.peakNetAccel))
                statRow("Net avg acceleration",  fg(stats.avgNetAccel),      fm(stats.avgNetAccel))
                statRow("Net RMS",               fg(stats.rmsNet),           fm(stats.rmsNet))
                LabeledContent("Net peak jerk",  value: String(format: "%.1f g/s  (%.1f m/s³)", stats.peakNetJerk, stats.peakNetJerk * G))
            } header: {
                sectionHeader("Vertical & Net", note: "m/s² · g")
            }
        }
        .listStyle(.insetGrouped)
    }

    @ViewBuilder
    private func statRow(_ label: String, _ value: String, _ si: String) -> some View {
        LabeledContent(label) {
            HStack(spacing: 10) {
                Text(si).font(.system(.caption2, design: .monospaced)).foregroundStyle(.tertiary)
                Text(value).font(.system(.footnote, design: .monospaced)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func sectionHeader(_ title: String, note: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).textCase(nil)
            Spacer()
            Text(note).font(.caption2.monospaced()).foregroundStyle(.tertiary).textCase(nil)
        }
    }

    // MARK: - Helpers

    private var speedLegend: some View {
        HStack(spacing: 8) {
            Text("0")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
            LinearGradient(
                colors: [.red, .orange, .yellow, .green],
                startPoint: .leading, endPoint: .trailing
            )
            .frame(height: 6).clipShape(Capsule())
            Text(String(format: "%.0f km/h", stats.maxSpeedMps * 3.6))
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(.tertiary)
        }
    }

    private var modeLegend: some View {
        HStack(spacing: 6) {
            Image(systemName: driveMode.sfSymbol)
                .font(.system(size: 10.5))
                .foregroundStyle(driveMode.color)
            Text(driveMode.label)
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(driveMode.color)
            Capsule()
                .fill(driveMode.color)
                .frame(height: 6)
                .frame(maxWidth: .infinity)
        }
    }

    private func fg(_ v: Double, signed: Bool = false) -> String {
        signed ? String(format: "%+.2f g", v) : String(format: "%.2f g", v)
    }
    private func fm(_ v: Double, signed: Bool = false) -> String {
        signed ? String(format: "%+.2f m/s²", v * G) : String(format: "%.2f m/s²", v * G)
    }
}

// MARK: - Elevation glitch suppression

/// Removes transient sensor spikes where altitude deviates by more than `threshold` metres
/// from the preceding value AND recovers to within `threshold` metres within `windowSize`
/// samples. The affected samples are replaced with linear interpolation between the last
/// clean value before the spike and the first clean value after it.
func smoothElevationGlitches(_ alts: [Double],
                                      threshold: Double = 15.0,
                                      windowSize: Int = 10) -> [Double] {
    guard alts.count > 2 else { return alts }
    var result = alts
    var i = 1
    while i < result.count {
        let baseline = result[i - 1]
        guard abs(result[i] - baseline) > threshold else { i += 1; continue }
        // Spike detected — scan ahead for recovery within windowSize samples
        let limit = min(i + windowSize, result.count)
        var recoveryIdx: Int? = nil
        for j in (i + 1)..<limit {
            if abs(result[j] - baseline) <= threshold {
                recoveryIdx = j
                break
            }
        }
        guard let end = recoveryIdx else { i += 1; continue }
        // Linearly interpolate from index (i-1) to index end
        let startVal = result[i - 1]
        let endVal   = result[end]
        let span     = Double(end - (i - 1))
        for k in i..<end {
            let t = Double(k - (i - 1)) / span
            result[k] = startVal + t * (endVal - startVal)
        }
        i = end + 1
    }
    return result
}

// MARK: - Fullscreen map with integrated scrubbing

private struct FullscreenRouteView: View {
    let detail: DriveDetail
    @State private var scrub = ScrubState()

    var body: some View {
        ZStack(alignment: .bottom) {
            ScrubbableRouteMap(detail: detail, scrub: scrub)

            VStack(alignment: .leading, spacing: 6) {
                if !detail.speedsKph.isEmpty {
                    HStack {
                        Text("Speed").font(.caption2).foregroundStyle(.tertiary)
                        Spacer()
                        ScrubReadout(scrub: scrub, data: detail.speedsKph, format: "%.0f km/h", color: .accentColor)
                    }
                    ScrubSpeedChart(series: detail.speedSeries, color: .accentColor, height: 40, scrub: scrub)
                }
                if detail.hasElevation {
                    HStack {
                        Text("Elevation").font(.caption2).foregroundStyle(.tertiary)
                        Spacer()
                        ScrubReadout(scrub: scrub, data: detail.altitudes, format: "%.0f m", color: .green)
                    }
                    ScrubSpeedChart(series: detail.altitudeSeries, color: .green, height: 32, scrub: scrub)
                }
                ScrubGForceReadout(detail: detail, scrub: scrub, spacing: 6)
                    .padding(.top, 2)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 16)
            .padding(.bottom, 20)
        }
    }
}

// MARK: - Scrub-dependent pieces
// Only these small views read ScrubState, so only they update as the finger moves.

private struct ScrubbableRouteMap: View {
    let detail: DriveDetail
    let scrub: ScrubState
    var trackColor: UIColor? = nil

    var body: some View {
        RouteMapView(track: detail.track, peakEvents: detail.peakEvents, showSurfaceEvents: false,
                     scrubCoordinate: detail.coordinate(at: scrub.fraction), trackColor: trackColor,
                     onScrubFractionChanged: { scrub.fraction = $0 })
    }
}

private struct ScrubReadout: View {
    let scrub: ScrubState
    let data: [Double]
    let format: String
    let color: Color
    var idle: String? = nil

    var body: some View {
        Group {
            if let fraction = scrub.fraction, let value = DriveDetail.value(data, at: fraction) {
                Text(String(format: format, value)).foregroundStyle(color)
            } else if let idle {
                Text(idle).foregroundStyle(.tertiary)
            }
        }
        .font(.system(.caption2, design: .monospaced))
    }
}

/// G-force readout — appears only while scrubbing.
private struct ScrubGForceReadout: View {
    let detail: DriveDetail
    let scrub: ScrubState
    let spacing: CGFloat

    var body: some View {
        if let fraction = scrub.fraction, detail.rawFwd.count == detail.rawLat.count,
           let fwd = DriveDetail.value(detail.rawFwd, at: fraction), let lat = DriveDetail.value(detail.rawLat, at: fraction) {
            HStack(spacing: spacing) {
                Text(String(format: "%+.2f g", Double(fwd))).foregroundStyle(.blue)
                Text("fwd").foregroundStyle(.tertiary)
                Text("·").foregroundStyle(.quaternary)
                Text(String(format: "%+.2f g", Double(lat))).foregroundStyle(.orange)
                Text("lat").foregroundStyle(.tertiary)
            }
            .font(.system(.caption2, design: .monospaced))
        }
    }
}

// MARK: - Split session sheet

private struct SplitSessionSheet: View {
    let session: DriveSession
    let detail: DriveDetail
    var onSplitComplete: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    @State private var splitFraction: Double = 0.5
    @State private var isSplitting = false

    private var routeCount: Int { detail.track.count }

    private var splitRouteIndex: Int {
        max(1, min(routeCount - 1, Int(splitFraction * Double(routeCount))))
    }

    private var durationA: Double { session.durationSeconds * splitFraction }
    private var durationB: Double { session.durationSeconds * (1 - splitFraction) }

    private var splitCoordinate: CLLocationCoordinate2D? {
        guard routeCount >= 2 else { return nil }
        return detail.track[min(routeCount - 1, splitRouteIndex)].coordinate
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if routeCount >= 2 {
                    RouteMapView(
                        track: detail.track,
                        peakEvents: [],
                        showSurfaceEvents: false,
                        scrubCoordinate: splitCoordinate
                    )
                    .frame(height: 260)
                }

                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Drag chart or use slider to set split point")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        SplitPositionChart(series: detail.speedSeries, splitFraction: $splitFraction)
                    }
                    .padding(.horizontal, 20)

                    HStack(spacing: 0) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label("Part A", systemImage: "1.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(formatDuration(durationA))
                                .font(.system(.callout, design: .monospaced))
                                .fontWeight(.semibold)
                        }
                        Spacer()
                        Image(systemName: "scissors")
                            .font(.title3)
                            .foregroundStyle(.tertiary)
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Label("Part B", systemImage: "2.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(formatDuration(durationB))
                                .font(.system(.callout, design: .monospaced))
                                .fontWeight(.semibold)
                        }
                    }
                    .padding(.horizontal, 24)

                    Slider(value: $splitFraction, in: 0.02...0.98)
                        .padding(.horizontal, 20)
                }
                .padding(.top, 20)

                Spacer()
            }
            .navigationTitle("Split Drive")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSplitting)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(role: .destructive) {
                        performSplit()
                    } label: {
                        Text(isSplitting ? "Splitting…" : "Split")
                            .fontWeight(.semibold)
                    }
                    .disabled(isSplitting)
                }
            }
        }
    }

    private func performSplit() {
        guard !isSplitting else { return }
        isSplitting = true

        let splitIdx = splitRouteIndex

        // Capture coordinates before the original is deleted
        let startCoord = detail.track.first?.coordinate
        let endCoord = detail.track.last?.coordinate
        let midCoord = splitIdx < routeCount ? detail.track[splitIdx].coordinate : nil

        let sessionA = DriveSession(splitting: session, at: splitIdx, isFirst: true)
        let sessionB = DriveSession(splitting: session, at: splitIdx, isFirst: false)

        let settings = AnalysisSettings.stored()
        sessionA.recompute(settings)
        sessionB.recompute(settings)

        modelContext.insert(sessionA)
        modelContext.insert(sessionB)
        modelContext.delete(session)
        try? modelContext.save()

        // Dismiss sheet then pop the detail view
        dismiss()
        onSplitComplete?()

        // Geocode in background after the UI has already transitioned
        Task { @MainActor in
            let descriptor = FetchDescriptor<NamedLocation>()
            let named = (try? modelContext.fetch(descriptor)) ?? []

            if let coord = midCoord {
                let name: String?
                if let n = named.name(for: coord) { name = n }
                else { name = await reversePlaceName(coordinate: coord) }
                sessionA.endPlaceName   = name
                sessionB.startPlaceName = name
            }
            if sessionA.startPlaceName == nil, let coord = startCoord {
                if let n = named.name(for: coord) { sessionA.startPlaceName = n }
                else { sessionA.startPlaceName = await reversePlaceName(coordinate: coord) }
            }
            if sessionB.endPlaceName == nil, let coord = endCoord {
                if let n = named.name(for: coord) { sessionB.endPlaceName = n }
                else { sessionB.endPlaceName = await reversePlaceName(coordinate: coord) }
            }
            try? modelContext.save()
        }
    }

    private func reversePlaceName(coordinate: CLLocationCoordinate2D) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        return await withCheckedContinuation { continuation in
            request.getMapItems { items, _ in
                continuation.resume(returning: items?.first?.addressRepresentations?.cityName)
            }
        }
    }
}

// MARK: - Charts

/// The line and fill of a series. Equatable, so moving a marker over it never rebuilds the marks.
private struct SeriesChart: View, Equatable {
    let series: ChartSeries
    let color: Color

    var body: some View {
        Chart(series.points) { point in
            AreaMark(x: .value("i", point.id), y: .value("v", point.value))
                .foregroundStyle(color.opacity(0.12))
            LineMark(x: .value("i", point.id), y: .value("v", point.value))
                .foregroundStyle(color)
                .lineStyle(StrokeStyle(lineWidth: 1.6))
        }
        .chartXAxis(.hidden)
        .chartYAxis(.hidden)
        .chartYScale(domain: series.yDomain)
        .chartXScale(domain: 0...series.xMax)
    }
}

/// Reports horizontal drags as a 0–1 fraction of the width.
private struct DragSurface: View {
    let onMove: (Double) -> Void
    var onEnd: () -> Void = {}

    var body: some View {
        GeometryReader { geo in
            Color.clear.contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { onMove($0.location.x / geo.size.width) }
                        .onEnded { _ in onEnd() }
                )
        }
    }
}

private struct SplitPositionChart: View {
    let series: ChartSeries
    @Binding var splitFraction: Double

    var body: some View {
        SeriesChart(series: series, color: .accentColor).equatable()
            .overlay {
                Chart {
                    RuleMark(x: .value("split", min(series.xMax, max(0, Int(splitFraction * Double(series.xMax))))))
                        .foregroundStyle(Color(.label).opacity(0.6))
                        .lineStyle(StrokeStyle(lineWidth: 2))
                        .annotation(position: .top, spacing: 2) {
                            Image(systemName: "scissors")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                        }
                }
                .chartXAxis(.hidden)
                .chartYAxis(.hidden)
                .chartXScale(domain: 0...series.xMax)
            }
            .overlay { DragSurface(onMove: { splitFraction = max(0.02, min(0.98, $0)) }) }
            .frame(height: 72)
    }
}

private struct ScrubSpeedChart: View {
    let series: ChartSeries
    var color: Color = .accentColor
    var height: CGFloat = 56
    let scrub: ScrubState

    var body: some View {
        SeriesChart(series: series, color: color).equatable()
            .overlay { ScrubMarker(scrub: scrub, xMax: series.xMax) }
            .overlay {
                DragSurface(onMove: { scrub.fraction = max(0, min(1, $0)) }, onEnd: { scrub.fraction = nil })
            }
            .frame(height: height)
    }
}

private struct ScrubMarker: View {
    let scrub: ScrubState
    let xMax: Int

    var body: some View {
        if let fraction = scrub.fraction {
            let position = Double(min(xMax, max(0, Int(fraction * Double(xMax))))) / Double(xMax)
            GeometryReader { geo in
                Path { p in
                    p.move(to: CGPoint(x: geo.size.width * position, y: 0))
                    p.addLine(to: CGPoint(x: geo.size.width * position, y: geo.size.height))
                }
                .stroke(Color(.label).opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [3, 3]))
            }
            .allowsHitTesting(false)
        }
    }
}
