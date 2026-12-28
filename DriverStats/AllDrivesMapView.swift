//
//  AllDrivesMapView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 6/27/26.
//

import CoreLocation
import MapKit
import SwiftUI

// MARK: - Indeterminate loading bar

// SwiftUI's linear ProgressView with no value just renders a static empty track on iOS — there's
// no built-in indeterminate animation for that style. Driven by TimelineView (a pure function of
// wall-clock time) rather than a @State + withAnimation toggle: this phase is often near-instant,
// and a state-transition animation reliably got caught frozen at its end position before it ever
// had a chance to reverse. Time-driven motion shows movement from the very first frame instead.
private struct IndeterminateLoadingBar: View {
    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation) { timeline in
                let period = 1.1
                let t = timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period) / period
                // Triangle wave 0→1→0 so the segment bounces back and forth continuously.
                let bounce = t < 0.5 ? t * 2 : (1 - t) * 2
                let segmentWidth = geo.size.width * 0.4
                let travel = geo.size.width - segmentWidth

                Capsule()
                    .fill(Color(.systemGray5))
                    .overlay(alignment: .leading) {
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: segmentWidth)
                            .offset(x: travel * bounce)
                    }
            }
        }
        .frame(height: 6)
        .clipShape(Capsule())
    }
}

// MARK: - Map tab

struct AllDrivesMapTabView: View {
    @Environment(DriveLibrary.self) private var library

    var body: some View {
        Group {
            if library.isLoaded {
                AllDrivesMapView(drives: library.drives.filter { !$0.isDraft })
            } else {
                IndeterminateLoadingBar()
                    .frame(maxWidth: 240)
            }
        }
        .toolbarVisibility(.hidden, for: .navigationBar)
    }
}

// MARK: - Map display style

enum MapDisplayStyle: String, CaseIterable, Identifiable {
    case standard, hybrid, imagery
    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: return "Standard"
        case .hybrid: return "Hybrid"
        case .imagery: return "Satellite"
        }
    }

    var symbol: String {
        switch self {
        case .standard: return "map"
        case .hybrid: return "network"
        case .imagery: return "globe.americas.fill"
        }
    }

    // MapKit's public API has Standard/Hybrid/Imagery configurations (each with an optional
    // .realistic 3D elevation style) but no literal spinning-globe projection toggle — this is
    // as close as the framework gets to "change how the map looks."
    var configuration: MKMapConfiguration {
        switch self {
        case .standard: return MKStandardMapConfiguration(elevationStyle: .realistic)
        case .hybrid: return MKHybridMapConfiguration(elevationStyle: .realistic)
        case .imagery: return MKImageryMapConfiguration()
        }
    }
}

// MARK: - All-drives map with legend

struct AllDrivesMapView: View {
    let drives: [DriveSummary]
    var showsLegend = true
    @Environment(DriveLibrary.self) private var library
    @State private var mapStyle: MapDisplayStyle = .standard

    // Unique drive modes present in the session list (excluding normal — shown via score)
    private var presentModes: [DriveMode] {
        let modes = Set(drives.map(\.driveMode)).subtracting([.normal])
        return DriveMode.allCases.filter { modes.contains($0) }
    }

    var body: some View {
        ZStack(alignment: .top) {
            AllDrivesMapRepresentable(drives: drives, library: library, mapStyle: mapStyle)
                .ignoresSafeArea()

            // Legend + map-style switcher, pinned to the top and respecting the safe area (the
            // map layer above ignores it so it renders full-bleed under the status bar/tab bar,
            // but this overlay content shouldn't sit under either).
            HStack(alignment: .top, spacing: 8) {
                if showsLegend {
                VStack(alignment: .leading, spacing: 8) {
                    // Score gradient
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Smoothness Score")
                            .font(.caption2).foregroundStyle(.secondary)
                        HStack(spacing: 5) {
                            Text("0").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                            LinearGradient(colors: [.red, .orange, .yellow, .green],
                                           startPoint: .leading, endPoint: .trailing)
                                .frame(height: 6).clipShape(Capsule())
                            Text("100").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                        }
                    }

                    // Mode swatches (only shown when non-normal drives are present)
                    if !presentModes.isEmpty {
                        Divider()
                        HStack(spacing: 10) {
                            ForEach(presentModes, id: \.self) { mode in
                                HStack(spacing: 4) {
                                    Capsule()
                                        .fill(mode.color)
                                        .frame(width: 16, height: 5)
                                    Text(mode.label)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                Spacer(minLength: 8)

                Menu {
                    Picker("Map Style", selection: $mapStyle) {
                        ForEach(MapDisplayStyle.allCases) { style in
                            Label(style.label, systemImage: style.symbol).tag(style)
                        }
                    }
                } label: {
                    Image(systemName: "square.3.layers.3d")
                        .font(.system(size: 15, weight: .medium))
                        .frame(width: 34, height: 34)
                        .background(.regularMaterial, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                        .accessibilityLabel("Map style")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }
}

// MARK: - Underlying UIViewRepresentable

private struct AllDrivesMapRepresentable: UIViewRepresentable {
    let drives: [DriveSummary]
    let library: DriveLibrary
    let mapStyle: MapDisplayStyle

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.update(map: map, drives: drives, library: library)
        context.coordinator.updateMapStyle(map: map, style: mapStyle)
    }

    // MARK: - Coordinator

    final class Coordinator: NSObject, MKMapViewDelegate {
        // Each drive is always its own independent line — no merging across drives. Detail
        // increases in steps as you zoom in: tier 0 is the ≤50-point thumbnail every drive
        // starts with, tiers 1 and 2 progressively re-fetch that one drive's real route at
        // higher point counts. Higher tiers only replace lower ones for drives on screen.
        private struct DetailTier {
            let spanThreshold: CLLocationDegrees
            let maxPoints: Int
        }
        private let detailTiers: [DetailTier] = [
            DetailTier(spanThreshold: 0.3,  maxPoints: 150),
            DetailTier(spanThreshold: 0.08, maxPoints: 400),
            DetailTier(spanThreshold: 0.02, maxPoints: 1200),
        ]

        private var lastMapStyle: MapDisplayStyle?

        func updateMapStyle(map: MKMapView, style: MapDisplayStyle) {
            guard style != lastMapStyle else { return }
            lastMapStyle = style
            map.preferredConfiguration = style.configuration
        }

        /// What a drive looks like on the map. A drive is redrawn only when this changes.
        private struct Look: Equatable {
            let line: Data
            let mode: Int
            let score: Double
        }
        private struct Entry {
            var look: Look
            var polyline: MKPolyline
            var rect: MKMapRect
            /// Index into detailTiers already applied (-1 = still the thumbnail).
            var tier = -1
        }

        private var entries: [RowID: Entry] = [:]
        private var ids: Set<RowID> = []
        private var colors: [ObjectIdentifier: UIColor] = [:]
        private var hasFramed = false
        private weak var library: DriveLibrary?
        private var detailTask: Task<Void, Never>?

        /// Adds, removes and redraws only the drives that changed since the last call.
        func update(map: MKMapView, drives: [DriveSummary], library: DriveLibrary) {
            self.library = library
            var removed: [MKOverlay] = [], added: [MKPolyline] = []
            var seen = Set<RowID>(minimumCapacity: drives.count)
            for drive in drives {
                guard let line = drive.thumbnailPolyline, line.count >= 16 else { continue }
                seen.insert(drive.id)
                let look = Look(line: line, mode: drive.driveModeRaw, score: drive.smoothnessScore)
                if let old = entries[drive.id] {
                    if old.look == look { continue }
                    removed.append(old.polyline); colors[ObjectIdentifier(old.polyline)] = nil
                }
                let coords = drive.thumbnailCoordinates
                let polyline = MKPolyline(coordinates: coords, count: coords.count)
                colors[ObjectIdentifier(polyline)] = Self.color(for: drive)
                entries[drive.id] = Entry(look: look, polyline: polyline, rect: polyline.boundingMapRect)
                added.append(polyline)
            }
            for id in ids.subtracting(seen) {
                guard let old = entries.removeValue(forKey: id) else { continue }
                removed.append(old.polyline); colors[ObjectIdentifier(old.polyline)] = nil
            }
            ids = seen
            if !removed.isEmpty { map.removeOverlays(removed) }
            if !added.isEmpty { map.addOverlays(added, level: .aboveRoads) }

            guard !hasFramed, !entries.isEmpty else { return }
            hasFramed = true
            map.setVisibleMapRect(
                entries.values.reduce(MKMapRect.null) { $0.union($1.rect) },
                edgePadding: UIEdgeInsets(top: 40, left: 20, bottom: 40, right: 20),
                animated: false
            )
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            upgradeVisibleDrivesIfNeeded(map: mapView)
        }

        // Steps visible drives up through detailTiers as you zoom in — never back down, never drives
        // off screen. Routes are read in small batches by one task; moving the map cancels what is
        // left, so only drives still on screen are ever loaded.
        private func upgradeVisibleDrivesIfNeeded(map: MKMapView) {
            let span = map.region.span
            let maxSpan = max(span.latitudeDelta, span.longitudeDelta)
            guard let target = detailTiers.lastIndex(where: { maxSpan < $0.spanThreshold }), let library else { return }
            let visible = map.visibleMapRect
            let wanted = entries.filter { $0.value.tier < target && visible.intersects($0.value.rect) }.map(\.key)
            detailTask?.cancel()
            guard !wanted.isEmpty else { return }
            detailTask = Task { [weak self, weak map] in
                for from in stride(from: 0, to: wanted.count, by: 24) {
                    let batch = Array(wanted[from..<min(from + 24, wanted.count)])
                    let routes = await library.routes(batch, maxPoints: self?.detailTiers[target].maxPoints ?? 0)
                    guard !Task.isCancelled, let self, let map else { return }
                    self.apply(routes, tier: target, on: map)
                }
            }
        }

        private func apply(_ routes: [RowID: [CLLocationCoordinate2D]], tier: Int, on map: MKMapView) {
            var removed: [MKOverlay] = [], added: [MKPolyline] = []
            for (id, coords) in routes {
                guard var entry = entries[id], entry.tier < tier, coords.count >= 2 else { continue }
                let polyline = MKPolyline(coordinates: coords, count: coords.count)
                colors[ObjectIdentifier(polyline)] = colors.removeValue(forKey: ObjectIdentifier(entry.polyline))
                removed.append(entry.polyline); added.append(polyline)
                entry.polyline = polyline; entry.rect = polyline.boundingMapRect; entry.tier = tier
                entries[id] = entry
            }
            map.removeOverlays(removed)
            map.addOverlays(added, level: .aboveRoads)
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolylineRenderer(polyline: polyline)
            renderer.strokeColor = colors[ObjectIdentifier(polyline)] ?? Self.scoreColor(50).withAlphaComponent(0.66)
            renderer.lineWidth = 8
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        private static func color(for drive: DriveSummary) -> UIColor {
            drive.driveMode != .normal
                ? drive.driveMode.uiColor.withAlphaComponent(0.8)
                : scoreColor(drive.smoothnessScore).withAlphaComponent(0.66)
        }

        // MARK: Private helpers

        // Red → orange → yellow → green ramp mapping score 0–100
        private static func scoreColor(_ score: Double) -> UIColor {
            let t = CGFloat(max(0, min(1, score / 100.0)))
            let hue: CGFloat
            if t < 1/3 {
                hue = t * 3 * (30.0 / 360.0)
            } else if t < 2/3 {
                hue = 30.0/360.0 + (t - 1/3) * 3 * (30.0 / 360.0)
            } else {
                hue = 60.0/360.0 + (t - 2/3) * 3 * (60.0 / 360.0)
            }
            return UIColor(hue: hue, saturation: 1, brightness: 0.9, alpha: 1)
        }
    }
}
