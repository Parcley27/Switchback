//
//  AllDrivesMapView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 6/27/26.
//

import CoreLocation
import MapKit
import SwiftData
import SwiftUI

// MARK: - Lightweight snapshot for the all-drives overview map

// Sendable — carries only the compact thumbnail polyline (≤50 pts, stored inline in
// SQLite) rather than the full @Attribute(.externalStorage) route arrays. This lets the
// overview map render every drive ever recorded without touching external storage for
// each session, which is what caused the multi-GB OOM spike this cap was added to avoid.
struct DriveMapSnapshot: Sendable, Identifiable {
    let id: PersistentIdentifier
    let driveModeRaw: Int
    let smoothnessScore: Double
    let coordinates: [CLLocationCoordinate2D]

    var driveMode: DriveMode { DriveMode(rawValue: driveModeRaw) ?? .normal }

    // thumbnailPolyline isn't external storage, so this is a cheap read regardless of which
    // actor calls it — small lists synchronously on the main actor (e.g. a single trip's
    // sessions), or paged inside AllDrivesMapDataActor. Marked nonisolated because this target
    // defaults unannotated types to @MainActor (SWIFT_DEFAULT_ACTOR_ISOLATION), which would
    // otherwise make this init unusable from a background actor for no real reason — it
    // touches no main-actor-only state.
    nonisolated init?(session: DriveSession) {
        let coords = session.decodedThumbnailCoordinates()
        guard coords.count >= 2 else { return nil }
        id = session.persistentModelID
        driveModeRaw = session.driveModeRaw
        smoothnessScore = session.smoothnessScore
        coordinates = coords
    }

    nonisolated init(id: PersistentIdentifier, driveModeRaw: Int, smoothnessScore: Double, coordinates: [CLLocationCoordinate2D]) {
        self.id = id
        self.driveModeRaw = driveModeRaw
        self.smoothnessScore = smoothnessScore
        self.coordinates = coordinates
    }
}

@ModelActor
actor AllDrivesMapDataActor {
    // Fetches in small pages rather than one FetchDescriptor for the whole table. Every other
    // migration actor in this codebase (BlobMigrationActor, SurfaceEventsMigrationActor) already
    // avoids materializing more than a handful of DriveSession objects at once — this was the
    // one place still asking SwiftData for all ~278 full model objects (each with a dozen
    // @Attribute(.externalStorage) properties) in a single call, which reliably never returned.
    func fetchSnapshots() throws -> [DriveMapSnapshot] {
        var result: [DriveMapSnapshot] = []
        let pageSize = 40
        var offset = 0
        while true {
            var desc = FetchDescriptor<DriveSession>(
                predicate: #Predicate { !$0.isDraft },
                sortBy: [SortDescriptor(\DriveSession.startDate, order: .reverse)]
            )
            desc.fetchLimit = pageSize
            desc.fetchOffset = offset
            let page = try modelContext.fetch(desc)
            if page.isEmpty { break }
            result.append(contentsOf: page.compactMap { DriveMapSnapshot(session: $0) })
            if page.count < pageSize { break }
            offset += pageSize
        }
        return result
    }
}

// MARK: - Per-drive route detail

/// Fetches one session's route decimated to `maxPoints`, by its persistent identifier. Touches
/// that single session's @Attribute(.externalStorage) route arrays — bounded to whichever few
/// drives are actually visible on screen when the user zooms in, never the whole library at once.
@ModelActor
actor DriveRouteDetailActor {
    func fetchRoute(id: PersistentIdentifier, maxPoints: Int) -> [CLLocationCoordinate2D]? {
        guard let session = modelContext.model(for: id) as? DriveSession else { return nil }
        let lats = session.routeLatitudes
        let lons = session.routeLongitudes
        guard lats.count >= 2, lats.count == lons.count else { return nil }
        let step = max(1, lats.count / maxPoints)
        return stride(from: 0, to: lats.count, by: step).map {
            CLLocationCoordinate2D(latitude: lats[$0], longitude: lons[$0])
        }
    }
}

// MARK: - Thumbnail backfill

/// Populates `thumbnailPolyline` for sessions that predate the field, one at a time (mirrors
/// BlobMigrationActor/SurfaceEventsMigrationActor). History's own list only ever shows the 25
/// most-recent sessions, and a thumbnail is otherwise only computed lazily when a row scrolls
/// into view there — so most of the library can go without one indefinitely. The all-drives map
/// needs every session's thumbnail up front, so this runs to completion (with progress reported
/// to the caller) the first time the Map tab appears, instead of trickling in over many launches.
@ModelActor
actor ThumbnailBackfillActor {
    func pendingCount() throws -> Int {
        try modelContext.fetchCount(
            FetchDescriptor<DriveSession>(
                predicate: #Predicate { $0.thumbnailPolyline == nil && !$0.isDraft }
            )
        )
    }

    /// Backfills one pending session. Returns false when none remain.
    func backfillOne() throws -> Bool {
        var desc = FetchDescriptor<DriveSession>(
            predicate: #Predicate { $0.thumbnailPolyline == nil && !$0.isDraft }
        )
        desc.fetchLimit = 1
        guard let session = try modelContext.fetch(desc).first else { return false }
        session.thumbnailPolyline = DriveSession.encodePolyline(
            lats: session.routeLatitudes, lons: session.routeLongitudes
        )
        try modelContext.save()
        return true
    }
}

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

// MARK: - Map tab (backfill progress + all-drives overview)

struct AllDrivesMapTabView: View {
    private enum Phase {
        case checking
        case backfilling(done: Int, total: Int)
        case ready([DriveMapSnapshot])
    }

    @State private var phase: Phase = .checking
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        Group {
            switch phase {
            case .checking:
                IndeterminateLoadingBar()
                    .frame(maxWidth: 240)
            case .backfilling(let done, let total):
                VStack(spacing: 12) {
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                        .frame(maxWidth: 240)
                    Text("Preparing \(total) drives…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            case .ready(let snapshots):
                AllDrivesMapView(snapshots: snapshots)
            }
        }
        .toolbarVisibility(.hidden, for: .navigationBar)
        .task { await loadIfNeeded() }
    }

    // Only ever fires once per app session — Phase starts at .checking and the TabView keeps
    // this view alive across tab switches, so subsequent visits just show the already-loaded
    // map. On the very first visit (or the first one after new drives were recorded), any
    // sessions missing a thumbnailPolyline are backfilled one at a time — same safe pattern as
    // BlobMigrationActor/SurfaceEventsMigrationActor — with progress reported back for the bar.
    private func loadIfNeeded() async {
        guard case .checking = phase else { return }
        let container = modelContext.container
        do {
            let pendingThumbs = try await ThumbnailBackfillActor(modelContainer: container).pendingCount()
            if pendingThumbs > 0 {
                phase = .backfilling(done: 0, total: pendingThumbs)
                var done = 0
                while try await ThumbnailBackfillActor(modelContainer: container).backfillOne() {
                    done += 1
                    phase = .backfilling(done: done, total: pendingThumbs)
                }
            }
            let snapshots = try await AllDrivesMapDataActor(modelContainer: container).fetchSnapshots()
            phase = .ready(snapshots)
        } catch {
            phase = .ready([])
        }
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
    let snapshots: [DriveMapSnapshot]
    @Environment(\.modelContext) private var modelContext
    @State private var mapStyle: MapDisplayStyle = .standard

    // Unique drive modes present in the session list (excluding normal — shown via score)
    private var presentModes: [DriveMode] {
        let modes = Set(snapshots.map(\.driveMode)).subtracting([.normal])
        return DriveMode.allCases.filter { modes.contains($0) }
    }

    var body: some View {
        ZStack(alignment: .top) {
            AllDrivesMapRepresentable(snapshots: snapshots, container: modelContext.container, mapStyle: mapStyle)
                .ignoresSafeArea()

            // Legend + map-style switcher, pinned to the top and respecting the safe area (the
            // map layer above ignores it so it renders full-bleed under the status bar/tab bar,
            // but this overlay content shouldn't sit under either).
            HStack(alignment: .top, spacing: 8) {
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
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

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
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }
}

// MARK: - Underlying UIViewRepresentable

private struct AllDrivesMapRepresentable: UIViewRepresentable {
    let snapshots: [DriveMapSnapshot]
    let container: ModelContainer
    let mapStyle: MapDisplayStyle

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MKMapView {
        let map = MKMapView()
        map.delegate = context.coordinator
        map.showsUserLocation = false
        return map
    }

    func updateUIView(_ map: MKMapView, context: Context) {
        context.coordinator.update(map: map, snapshots: snapshots, container: container)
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

        private var snapshotIDs: Set<PersistentIdentifier> = []
        private var snapshotsByID: [PersistentIdentifier: DriveMapSnapshot] = [:]
        // polyline object ID → snapshot (fast renderer lookup)
        private var snapshotForPolyline: [ObjectIdentifier: DriveMapSnapshot] = [:]
        // drive ID → its current on-map overlay, at whatever tier it's currently rendered at
        private var polylineForSnapshotID: [PersistentIdentifier: MKPolyline] = [:]
        // drive ID → index into detailTiers already applied (-1 = still the original thumbnail)
        private var tierForID: [PersistentIdentifier: Int] = [:]
        private var loadingIDs: Set<PersistentIdentifier> = []
        private var container: ModelContainer?

        func update(map: MKMapView, snapshots: [DriveMapSnapshot], container: ModelContainer) {
            self.container = container
            let newIDs = Set(snapshots.map(\.id))
            guard newIDs != snapshotIDs else { return }

            snapshotIDs = newIDs
            snapshotsByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.id, $0) })
            tierForID.removeAll()
            loadingIDs.removeAll()

            map.removeOverlays(map.overlays)
            snapshotForPolyline.removeAll()
            polylineForSnapshotID.removeAll()

            var unionRect = MKMapRect.null
            var overlays: [MKPolyline] = []
            for snapshot in snapshots {
                let polyline = MKPolyline(coordinates: snapshot.coordinates, count: snapshot.coordinates.count)
                snapshotForPolyline[ObjectIdentifier(polyline)] = snapshot
                polylineForSnapshotID[snapshot.id] = polyline
                overlays.append(polyline)
                unionRect = unionRect.union(polyline.boundingMapRect)
            }
            map.addOverlays(overlays, level: .aboveRoads)

            guard !unionRect.isNull else { return }
            map.setVisibleMapRect(
                unionRect,
                edgePadding: UIEdgeInsets(top: 40, left: 20, bottom: 40, right: 20),
                animated: false
            )
        }

        func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
            upgradeVisibleDrivesIfNeeded(map: mapView)
        }

        // Steps a visible drive up through detailTiers as you zoom in — never skips back down,
        // never touches drives off screen. Each step re-fetches that one drive's own route at a
        // higher point count; it's never blended with any other drive's points.
        private func upgradeVisibleDrivesIfNeeded(map: MKMapView) {
            guard let container else { return }
            let span = map.region.span
            let maxSpan = max(span.latitudeDelta, span.longitudeDelta)

            // Highest tier whose threshold we've zoomed past (-1 if none yet).
            var targetTier = -1
            for (index, tier) in detailTiers.enumerated() where maxSpan < tier.spanThreshold {
                targetTier = index
            }
            guard targetTier >= 0 else { return }

            let visibleRect = map.visibleMapRect
            for (id, polyline) in polylineForSnapshotID {
                let currentTier = tierForID[id] ?? -1
                guard currentTier < targetTier, !loadingIDs.contains(id) else { continue }
                guard visibleRect.intersects(polyline.boundingMapRect) else { continue }
                loadingIDs.insert(id)
                let maxPoints = detailTiers[targetTier].maxPoints
                Task { [weak self, weak map] in
                    let coords = await DriveRouteDetailActor(modelContainer: container)
                        .fetchRoute(id: id, maxPoints: maxPoints)
                    await MainActor.run {
                        guard let self, let map else { return }
                        self.loadingIDs.remove(id)
                        guard let coords, coords.count >= 2,
                              let snapshot = self.snapshotsByID[id],
                              let oldPolyline = self.polylineForSnapshotID[id] else { return }
                        let newPolyline = MKPolyline(coordinates: coords, count: coords.count)
                        self.snapshotForPolyline.removeValue(forKey: ObjectIdentifier(oldPolyline))
                        self.snapshotForPolyline[ObjectIdentifier(newPolyline)] = snapshot
                        self.polylineForSnapshotID[id] = newPolyline
                        self.tierForID[id] = targetTier
                        map.removeOverlay(oldPolyline)
                        map.addOverlay(newPolyline, level: .aboveRoads)
                    }
                }
            }
        }

        func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
            guard let polyline = overlay as? MKPolyline else {
                return MKOverlayRenderer(overlay: overlay)
            }
            let renderer = MKPolylineRenderer(polyline: polyline)
            let snapshot = snapshotForPolyline[ObjectIdentifier(polyline)]
            if let snapshot = snapshot, snapshot.driveMode != .normal {
                renderer.strokeColor = snapshot.driveMode.uiColor.withAlphaComponent(0.8)
            } else {
                renderer.strokeColor = scoreColor(snapshot?.smoothnessScore ?? 50).withAlphaComponent(0.66)
            }
            renderer.lineWidth = 8
            renderer.lineCap = .round
            renderer.lineJoin = .round
            return renderer
        }

        // MARK: Private helpers

        // Red → orange → yellow → green ramp mapping score 0–100
        private func scoreColor(_ score: Double) -> UIColor {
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
