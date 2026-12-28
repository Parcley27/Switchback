//
//  TripView.swift
//  DriverStats
//

import CoreLocation
import MapKit
import SwiftData
import SwiftUI

// MARK: - Trip detail view

struct TripView: View {
    @Bindable var trip: Trip
    @Environment(\.modelContext) private var modelContext

    @State private var isRenamingTrip = false
    @State private var pendingName = ""
    @State private var fillingGap: ObjectIdentifier? = nil
    @State private var gapFillError: String? = nil

    @AppStorage("ds.geoLabels") private var geoLabels: Bool = true

    private let gapThresholdMeters: Double = 500

    private var ordered: [DriveSession] { trip.orderedSessions }
    @State private var gaps: [(first: DriveSession, second: DriveSession, gapSeconds: Double, gapMeters: Double)] = []

    var body: some View {
        List {
            // Map section
            if !trip.sessionList.isEmpty {
                Section {
                    AllDrivesMapView(snapshots: trip.sessionList.compactMap(DriveMapSnapshot.init(session:)))
                        .frame(height: 200)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .listRowInsets(EdgeInsets())
                }
            }

            // Stats section
            Section {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                    spacing: 10
                ) {
                    StatCell(label: "Distance",
                             value: formatDistance(trip.totalDistanceM))
                    StatCell(label: "Drives",
                             value: "\(trip.driveCount)")
                    StatCell(label: "Drive Time",
                             value: formatDuration(trip.totalDrivingSeconds))
                    StatCell(label: "Total Span",
                             value: formatDuration(trip.totalSpanSeconds))
                    StatCell(label: "Stops",
                             value: "\(trip.totalStops)")
                    if !trip.scoredSessions.isEmpty {
                        StatCell(label: "Avg Score",
                                 value: String(format: "%.0f", trip.avgSmoothnessScore),
                                 accent: true)
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            }

            // Drives section
            Section {
                ForEach(Array(ordered.enumerated()), id: \.element.persistentModelID) { i, session in
                    NavigationLink(destination: DriveSessionView(session: session)) {
                        TripSessionRow(session: session)
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            session.trip = nil
                            try? modelContext.save()
                        } label: {
                            Label("Remove", systemImage: "minus.circle")
                        }
                    }

                    // Gap connector row (shown when consecutive drives are far apart)
                    if i < gaps.count && gaps[i].gapMeters > gapThresholdMeters {
                        let gap = gaps[i]
                        let isLoading = fillingGap == ObjectIdentifier(gap.first)
                        GapConnectorRow(
                            gapSeconds: gap.gapSeconds,
                            gapMeters: gap.gapMeters,
                            isLoading: isLoading
                        ) {
                            Task { await fillGap(from: gap.first, to: gap.second) }
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                    }
                }
            } header: {
                Text("Drives (\(trip.driveCount))")
                    .font(.footnote).fontWeight(.medium)
                    .textCase(.uppercase)
                    .foregroundStyle(.secondary)
                    .tracking(0.3)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(trip.name.isEmpty ? "Trip" : trip.name)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    pendingName = trip.name
                    isRenamingTrip = true
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
            }
        }
        .alert("Rename Trip", isPresented: $isRenamingTrip) {
            TextField("Trip name", text: $pendingName)
            Button("Save") {
                trip.name = pendingName.trimmingCharacters(in: .whitespaces).isEmpty
                    ? "Trip" : pendingName.trimmingCharacters(in: .whitespaces)
                try? modelContext.save()
            }
            Button("Cancel", role: .cancel) {}
        }
        .alert("Routing Error", isPresented: Binding(
            get: { gapFillError != nil },
            set: { if !$0 { gapFillError = nil } }
        )) {
            Button("OK", role: .cancel) { gapFillError = nil }
        } message: {
            if let err = gapFillError { Text(err) }
        }
        .task(id: trip.sessionList.count) {
            gaps = trip.sessionGaps()
        }
    }

    // MARK: - Gap fill

    private func fillGap(from first: DriveSession, to second: DriveSession) async {
        guard let lastLat = first.routeLatitudes.last, let lastLon = first.routeLongitudes.last,
              let firstLat = second.routeLatitudes.first, let firstLon = second.routeLongitudes.first else { return }

        let startCoord = CLLocationCoordinate2D(latitude: lastLat, longitude: lastLon)
        let endCoord   = CLLocationCoordinate2D(latitude: firstLat, longitude: firstLon)
        let departure  = first.startDate.addingTimeInterval(first.durationSeconds)

        fillingGap = ObjectIdentifier(first)
        defer { fillingGap = nil }

        let request = MKDirections.Request()
        request.source      = MKMapItem(placemark: MKPlacemark(coordinate: startCoord))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: endCoord))
        request.transportType = .automobile

        do {
            let response = try await MKDirections(request: request).calculate()
            guard let route = response.routes.first else {
                gapFillError = "No route found between these locations."
                return
            }
            var coords = [CLLocationCoordinate2D](
                repeating: kCLLocationCoordinate2DInvalid,
                count: route.polyline.pointCount)
            route.polyline.getCoordinates(&coords, range: NSRange(location: 0, length: route.polyline.pointCount))

            let connector = DriveSession(
                connectingFrom: startCoord,
                to: endCoord,
                departureDate: departure,
                routeCoordinates: coords,
                estimatedDurationSeconds: route.expectedTravelTime,
                estimatedDistanceM: route.distance
            )
            modelContext.insert(connector)
            connector.trip = trip
            try? modelContext.save()
            if geoLabels {
                await geocodeConnector(connector, start: startCoord, end: endCoord)
                try? modelContext.save()
            }
        } catch {
            gapFillError = "Couldn't get directions: \(error.localizedDescription)"
        }
    }

    // MARK: - Geocoding for connecting drives

    @MainActor
    private func geocodeConnector(_ session: DriveSession,
                                  start: CLLocationCoordinate2D,
                                  end: CLLocationCoordinate2D) async {
        let namedLocs = (try? modelContext.fetch(FetchDescriptor<NamedLocation>())) ?? []
        if let named = namedLocs.filter({ $0.contains(start) }).min(by: { $0.radius < $1.radius })?.name {
            session.startPlaceName = named
        } else {
            session.startPlaceName = await reverseGeocode(start)
        }
        if let named = namedLocs.filter({ $0.contains(end) }).min(by: { $0.radius < $1.radius })?.name {
            session.endPlaceName = named
        } else {
            session.endPlaceName = await reverseGeocode(end)
        }
    }

    private func reverseGeocode(_ coordinate: CLLocationCoordinate2D) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
        return await withCheckedContinuation { continuation in
            request.getMapItems { items, _ in
                continuation.resume(returning: items?.first?.addressRepresentations?.cityName)
            }
        }
    }
}

// MARK: - Drive row inside a trip

private struct TripSessionRow: View {
    let session: DriveSession
    @AppStorage("ds.geoLabels") private var geoLabels = true

    private var label: String {
        if geoLabels, let l = session.routeLabel { return l }
        return session.startDate.formatted(date: .abbreviated, time: .shortened)
    }

    var body: some View {
        HStack(spacing: 12) {
            // Mode colour swatch
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(session.driveMode.color)
                .frame(width: 5, height: 44)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Spacer()
                    if session.driveMode != .normal {
                        Label(session.driveMode.label, systemImage: session.driveMode.sfSymbol)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(session.driveMode.color)
                            .labelStyle(.iconOnly)
                    }
                }
                HStack(spacing: 12) {
                    Text(formatDistance(session.totalDistanceM))
                    Text(formatDuration(session.durationSeconds))
                    if session.driveMode.receivesScore {
                        Text(String(format: "%.0f pts", session.smoothnessScore))
                            .foregroundStyle(.secondary)
                    } else {
                        Text("No score")
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 10)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

// MARK: - Gap connector row

private struct GapConnectorRow: View {
    let gapSeconds: Double
    let gapMeters: Double
    let isLoading: Bool
    let onFill: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            // Dashed connector line
            VStack(spacing: 3) {
                ForEach(0..<5, id: \.self) { _ in
                    Capsule()
                        .fill(Color.purple.opacity(0.4))
                        .frame(width: 3, height: 4)
                }
            }
            .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text("Gap — \(formatDistance(gapMeters))")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                Text(formatDuration(gapSeconds) + " untracked")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }

            Spacer()

            if isLoading {
                ProgressView()
                    .scaleEffect(0.8)
            } else {
                Button(action: onFill) {
                    Label("Fill Gap", systemImage: "wand.and.stars")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.purple.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

// MARK: - Trip card (used in history list)

struct TripCardView: View {
    let trip: Trip

    private var dateRangeLabel: String? {
        guard let start = trip.startDate else { return nil }
        guard let end = trip.endDate,
              !Calendar.current.isDate(start, inSameDayAs: end) else {
            return start.formatted(date: .abbreviated, time: .omitted)
        }
        return "\(start.formatted(date: .abbreviated, time: .omitted)) – \(end.formatted(date: .abbreviated, time: .omitted))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                TripThumbnailView(trip: trip)
                    .frame(width: 88, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(trip.name)
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)

                        if let dateRange = dateRangeLabel {
                            Text(dateRange)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 8)

                    if !trip.scoredSessions.isEmpty {
                        ScoreRing(value: Int(trip.avgSmoothnessScore), size: 42)
                    }
                }
                .frame(maxWidth: .infinity)
            }

            Divider()
                .padding(.top, 10)

            HStack(spacing: 0) {
                DriveStatPill(systemImage: "car.2", label: "\(trip.driveCount) drive\(trip.driveCount == 1 ? "" : "s")")
                Spacer()
                DriveStatPill(systemImage: "arrow.left.and.right", label: formatDistance(trip.totalDistanceM))
                Spacer()
                DriveStatPill(systemImage: "clock", label: formatDuration(trip.totalDrivingSeconds))
            }
            .padding(.top, 10)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
