//
//  HistoryView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import Charts
import SwiftData
import SwiftUI

// MARK: - Filter types

private enum TimeFilter: String, CaseIterable, Hashable {
    case thisWeek  = "This Week"
    case thisMonth = "This Month"
}

private enum DurationFilter: String, CaseIterable, Hashable {
    case short  = "< 15 min"
    case medium = "15–60 min"
    case long   = "> 1 hr"

    func matches(_ seconds: Double) -> Bool {
        switch self {
        case .short:  return seconds < 900
        case .medium: return seconds >= 900 && seconds <= 3600
        case .long:   return seconds > 3600
        }
    }
}

// MARK: - History List (outer shell — owns selection and dialogs, applies .searchable)

struct HistoryView: View {
    @Environment(DriveLibrary.self) private var library
    @Query(sort: \Trip.createdDate, order: .reverse) private var trips: [Trip]
    @Environment(\.modelContext) private var modelContext
    @State private var editMode: EditMode = .inactive
    @State private var selection: Set<RowID> = []
    @State private var showMergeConfirmation = false
    @State private var pendingNewTrip: Trip? = nil
    @State private var showingTripNamePrompt = false
    @State private var pendingTripName = ""
    @State private var quickTripSession: RowID? = nil

    // Search & filter
    @State private var searchText: String = ""
    @State private var activeTimeFilter: TimeFilter? = nil
    @State private var activeDurationFilter: DurationFilter? = nil
    @State private var useCustomRange: Bool = false
    @State private var showDateRangePicker: Bool = false
    @State private var customStartDate: Date = Calendar.current.date(byAdding: .month, value: -1, to: Date()) ?? Date()
    @State private var customEndDate: Date = Date()

    @AppStorage("ds.mergeWindowMinutes") private var mergeWindowMinutes: Double = 15

    var body: some View {
        HistoryListContent(
            sessions: library.drives,
            trips: trips,
            searchText: $searchText,
            activeTimeFilter: $activeTimeFilter,
            activeDurationFilter: $activeDurationFilter,
            useCustomRange: $useCustomRange,
            showDateRangePicker: $showDateRangePicker,
            customStartDate: $customStartDate,
            customEndDate: $customEndDate,
            editMode: $editMode,
            selection: $selection,
            onNewTripFromSession: { session in
                quickTripSession = session.id
                pendingTripName = ""
                showingTripNamePrompt = true
            }
        )
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .overlay {
            if !library.isLoaded {
                Color(.systemGroupedBackground)
                    .ignoresSafeArea()
                    .overlay { ProgressView() }
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.3), value: library.isLoaded)
        .navigationTitle("History")
        .searchable(text: $searchText, prompt: "Search drives…")
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if editMode == .active {
                    if mergeCandidate != nil {
                        Button("Merge") {
                            showMergeConfirmation = true
                        }
                    }
                    if selection.count >= 2, !selection.contains(where: \.isTest) {
                        Button("Trip") {
                            pendingTripName = ""
                            showingTripNamePrompt = true
                        }
                    }
                }
                Button(editMode == .active ? "Done" : "Edit") {
                    withAnimation {
                        if editMode == .active {
                            editMode = .inactive
                            selection.removeAll()
                        } else {
                            editMode = .active
                        }
                    }
                }
                .disabled(library.drives.isEmpty)
            }
        }
        .alert("Merge 2 Drives?", isPresented: $showMergeConfirmation) {
            Button("Merge", role: .destructive, action: performMerge)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The gap between these drives will count as stopping time. Both original sessions will be replaced by a single combined session.")
        }
        .alert("Name This Trip", isPresented: $showingTripNamePrompt) {
            TextField("e.g. Road Trip, Daily Commute", text: $pendingTripName)
            Button("Create") { performCreateTrip() }
            Button("Cancel", role: .cancel) { quickTripSession = nil }
        }
        .sheet(item: $pendingNewTrip) { trip in
            NavigationStack {
                TripView(trip: trip)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Done") { pendingNewTrip = nil }
                        }
                    }
            }
        }
        .sheet(isPresented: $showDateRangePicker) {
            DateRangePickerSheet(
                startDate: $customStartDate,
                endDate: $customEndDate,
                isPresented: $showDateRangePicker
            ) {
                useCustomRange = true
                activeTimeFilter = nil
            }
        }
    }

    // MARK: - Merge logic

    private var mergeCandidate: (DriveSummary, DriveSummary)? {
        guard selection.count == 2 else { return nil }
        let picked = library.drives.filter { selection.contains($0.id) }
        guard picked.count == 2, picked[0].isTest == picked[1].isTest else { return nil }
        let first  = picked[0].startDate <= picked[1].startDate ? picked[0] : picked[1]
        let second = picked[0].startDate <= picked[1].startDate ? picked[1] : picked[0]
        let gap = second.startDate.timeIntervalSince(
            first.startDate.addingTimeInterval(first.durationSeconds))
        guard gap >= 0, gap < mergeWindowMinutes * 60 else { return nil }
        return (first, second)
    }

    private func performMerge() {
        DriveWrites.exclusively(mergeSelection)
        selection.removeAll()
        withAnimation { editMode = .inactive }
    }

    private func mergeSelection() {
        guard let (a, b) = mergeCandidate,
              let first = library.session(a.id, in: modelContext),
              let second = library.session(b.id, in: modelContext) else { return }
        // If both sessions belong to the same trip, keep the merged result in that trip
        let sharedTrip: Trip?
        if let t1 = first.trip, let t2 = second.trip, t1.persistentModelID == t2.persistentModelID {
            sharedTrip = t1
        } else {
            sharedTrip = nil
        }
        let context = library.context(for: a.id, default: modelContext)
        let merged = DriveSession.merged(first, second, .stored())
        context.insert(merged)
        merged.trip = sharedTrip
        context.delete(first)
        context.delete(second)
        try? context.save()
    }

    // MARK: - Trip creation

    private func performCreateTrip() {
        let trimmed = pendingTripName.trimmingCharacters(in: .whitespaces)
        let picked = quickTripSession.map { [$0] } ?? selection
        guard !picked.isEmpty else { return }
        let trip = Trip(name: trimmed.isEmpty ? "Trip" : trimmed)
        modelContext.insert(trip)
        for id in picked { library.edit(id, in: modelContext) { $0.trip = trip } }
        if quickTripSession == nil {
            selection.removeAll()
            withAnimation { editMode = .inactive }
        }
        quickTripSession = nil
        try? modelContext.save()
        pendingNewTrip = trip
    }
}

// MARK: - History list content (child — can read isSearching)

private struct HistoryListContent: View {
    let sessions: [DriveSummary]
    let trips: [Trip]
    @Binding var searchText: String
    @Binding var activeTimeFilter: TimeFilter?
    @Binding var activeDurationFilter: DurationFilter?
    @Binding var useCustomRange: Bool
    @Binding var showDateRangePicker: Bool
    @Binding var customStartDate: Date
    @Binding var customEndDate: Date
    @Binding var editMode: EditMode
    @Binding var selection: Set<RowID>
    var onNewTripFromSession: (DriveSummary) -> Void = { _ in }

    @Environment(\.modelContext) private var modelContext
    @Environment(\.isSearching) private var isSearching
    @Environment(DriveLibrary.self) private var library

    private var isFiltering: Bool {
        isSearching || !searchText.isEmpty || activeTimeFilter != nil || activeDurationFilter != nil || useCustomRange
    }

    private var filteredSessions: [DriveSummary] {
        var result = searchText.isEmpty ? sessions : library.search(searchText)

        if let timeFilter = activeTimeFilter {
            let cal = Calendar.current
            switch timeFilter {
            case .thisWeek:
                let cutoff = cal.date(byAdding: .day, value: -7, to: Date()) ?? Date()
                result = result.filter { $0.startDate >= cutoff }
            case .thisMonth:
                let cutoff = cal.date(byAdding: .month, value: -1, to: Date()) ?? Date()
                result = result.filter { $0.startDate >= cutoff }
            }
        } else if useCustomRange {
            // Whole days, whatever time of day the pickers carry.
            let cal = Calendar.current
            let from = cal.startOfDay(for: customStartDate)
            let to = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: customEndDate)) ?? customEndDate
            result = result.filter { $0.startDate >= from && $0.startDate < to }
        }

        if let durationFilter = activeDurationFilter {
            result = result.filter { durationFilter.matches($0.durationSeconds) }
        }

        return result
    }

    private func clearAllFilters() {
        searchText = ""
        activeTimeFilter = nil
        activeDurationFilter = nil
        useCustomRange = false
    }

    private struct DriveGroup {
        let header: String
        let sessions: ArraySlice<DriveSummary>
    }

    /// `sessions` is sorted newest first, so each group is a contiguous slice whose end is found
    /// by binary search rather than by comparing every drive.
    private var driveGroups: [DriveGroup] {
        let cal = Calendar.current
        let now = Date()
        let todayStart     = cal.startOfDay(for: now)
        let yesterdayStart = cal.date(byAdding: .day,   value: -1, to: todayStart) ?? todayStart
        let weekCutoff     = cal.date(byAdding: .day,   value: -7, to: now) ?? now
        let monthCutoff    = cal.date(byAdding: .month, value: -1, to: now) ?? now
        let cutoffs = [("Today", todayStart), ("Yesterday", yesterdayStart), ("This Week", weekCutoff),
                       ("This Month", monthCutoff), ("Earlier", Date.distantPast)]
        var groups: [DriveGroup] = []
        var from = 0
        for (header, cutoff) in cutoffs {
            var low = from, high = sessions.count
            while low < high {
                let mid = (low + high) / 2
                if sessions[mid].startDate >= cutoff { low = mid + 1 } else { high = mid }
            }
            if low > from { groups.append(DriveGroup(header: header, sessions: sessions[from..<low])) }
            from = low
        }
        return groups
    }

    @ViewBuilder
    private func driveRow(for session: DriveSummary) -> some View {
        NavigationLink(destination: DriveDetailScreen(id: session.id)) {
            SessionCardView(session: session)
        }
        // A drive that is still being recorded can't be erased, merged, or added to a trip.
        .deleteDisabled(session.isDraft)
        .selectionDisabled(session.isDraft)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
        .contextMenu {
            if let tripID = session.tripID, let existingTrip = trips.first(where: { $0.persistentModelID.rowID == tripID }) {
                Button(role: .destructive) {
                    library.edit(session.id, in: modelContext) { $0.trip = nil }
                } label: {
                    Label("Remove from \"\(existingTrip.name)\"",
                          systemImage: "minus.circle")
                }
            } else if !session.isTest, !session.isDraft {
                Button {
                    onNewTripFromSession(session)
                } label: {
                    Label("New Trip…", systemImage: "plus.circle")
                }
                if !trips.isEmpty {
                    Menu("Add to Trip") {
                        ForEach(trips) { trip in
                            Button(trip.name) {
                                library.edit(session.id, in: modelContext) { $0.trip = trip }
                            }
                        }
                    }
                }
            }
        }
    }

    var body: some View {
        let filtered = isFiltering ? filteredSessions : []
        if sessions.isEmpty {
            ScrollView {
                ContentUnavailableView(
                    "No sessions yet",
                    systemImage: "car.fill",
                    description: Text("Start a tracking session to record your drive.")
                )
                .padding(.top, 60)
            }
        } else {
            List(selection: $selection) {
                // Filter chips — always at the top
                Section {
                    FilterChipRow(
                        activeTimeFilter: $activeTimeFilter,
                        activeDurationFilter: $activeDurationFilter,
                        useCustomRange: $useCustomRange,
                        showDateRangePicker: $showDateRangePicker
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                }

                // Aggregate stats + smoothness trend
                if !isFiltering {
                    Section {
                        HistoryStatsHeader()
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 16, leading: 16, bottom: 16, trailing: 16))
                    }
                }

                // Trips section (hidden while searching/filtering)
                if !isFiltering && !trips.isEmpty {
                    Section {
                        ForEach(trips) { trip in
                            NavigationLink(destination: TripView(trip: trip)) {
                                TripCardView(trip: trip, summary: TripSummary(library.drives(inTrip: trip)))
                            }
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .listRowInsets(EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16))
                        }
                        .onDelete { indexSet in
                            indexSet.forEach { modelContext.delete(trips[$0]) }
                            try? modelContext.save()
                        }
                    } header: {
                        Text("Trips")
                            .font(.footnote).fontWeight(.medium)
                            .textCase(.uppercase)
                            .foregroundStyle(.secondary)
                            .tracking(0.3)
                    }
                }

                // Drive cards — date-grouped when not filtering, flat when filtering
                if filtered.isEmpty && isFiltering {
                    Section {
                        VStack(spacing: 14) {
                            ContentUnavailableView(
                                "No results",
                                systemImage: "magnifyingglass",
                                description: Text("No drives match your search or filters.")
                            )
                            Button("Clear Filters") {
                                clearAllFilters()
                            }
                            .font(.subheadline.weight(.medium))
                            .padding(.bottom, 8)
                        }
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                    } header: {
                        HStack(spacing: 5) {
                            Text("Results")
                                .font(.footnote).fontWeight(.medium)
                                .textCase(.uppercase)
                                .foregroundStyle(.secondary)
                                .tracking(0.3)
                            Text("(0)")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                        }
                    }
                } else if isFiltering {
                    Section {
                        ForEach(filtered) { session in
                            driveRow(for: session)
                        }
                        .onDelete { indexSet in
                            library.delete(Set(indexSet.map { filtered[$0].id }), in: modelContext)
                        }
                    } header: {
                        HStack(spacing: 5) {
                            Text("Results")
                                .font(.footnote).fontWeight(.medium)
                                .textCase(.uppercase)
                                .foregroundStyle(.secondary)
                                .tracking(0.3)
                            Text("(\(filtered.count))")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                        }
                    }
                } else {
                    ForEach(driveGroups, id: \.header) { group in
                        Section {
                            ForEach(group.sessions) { session in
                                driveRow(for: session)
                            }
                            .onDelete { indexSet in
                                library.delete(Set(indexSet.map { group.sessions[group.sessions.startIndex + $0].id }), in: modelContext)
                            }
                        } header: {
                            Text(group.header)
                                .font(.footnote).fontWeight(.medium)
                                .textCase(.uppercase)
                                .foregroundStyle(.secondary)
                                .tracking(0.3)
                        }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.editMode, $editMode)
        }
    }

}

// MARK: - Aggregate stats header

private struct HistoryStatsHeader: View {
    @Environment(DriveLibrary.self) private var library

    var body: some View {
        let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let week = library.drives.prefix { $0.startDate >= cutoff }.filter { !$0.isDraft }
        let weeklyKm = week.reduce(0.0) { $0 + $1.totalDistanceM } / 1000
        let weeklyTrend = Array(week.filter { $0.driveMode == .normal }.reversed())
        VStack(spacing: 18) {
            NavigationLink(destination: HistoryStatsView()) {
                HStack {
                    Text("Full statistics")
                        .font(.footnote).fontWeight(.medium)
                        .textCase(.uppercase)
                        .foregroundStyle(.secondary)
                        .tracking(0.3)
                }
            }
            .buttonStyle(.plain)

            if let stats = library.stats {
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                    spacing: 10
                ) {
                    StatCell(label: "Avg score",
                             value: String(format: "%.0f", stats.avgScore),
                             accent: true)
                    StatCell(label: "Best peak",
                             value: String(format: "%.2f", stats.bestPeakNet),
                             unit: "g")
                    StatCell(label: "All drives",
                             value: "\(stats.driveCount)")
                    StatCell(label: "This week",
                             value: String(format: "%.0f", weeklyKm),
                             unit: "km")
                    StatCell(label: "Total dist",
                             value: String(format: "%.0f", stats.totalDistanceM / 1000),
                             unit: "km")
                    StatCell(label: "Total time",
                             value: formatTotalDrivingTime(stats.totalDurationSeconds))
                }

                if weeklyTrend.count >= 3 {
                    CardSection("Smoothness trend",
                                note: "last 7 days",
                                innerPadding: 12) {
                        Chart {
                            ForEach(Array(weeklyTrend.enumerated()), id: \.offset) { i, session in
                                AreaMark(x: .value("Drive", i + 1), y: .value("Score", session.smoothnessScore))
                                    .foregroundStyle(Color.accentColor.opacity(0.12))
                                LineMark(x: .value("Drive", i + 1), y: .value("Score", session.smoothnessScore))
                                    .foregroundStyle(Color.accentColor)
                                    .lineStyle(StrokeStyle(lineWidth: 1.6))
                            }
                        }
                        .chartYScale(domain: 0...100)
                        .chartYAxis {
                            AxisMarks(values: [0, 50, 100]) {
                                AxisGridLine()
                                AxisValueLabel()
                            }
                        }
                        .chartXAxis {
                            AxisMarks(values: .automatic(desiredCount: min(weeklyTrend.count, 8))) {
                                AxisGridLine()
                                AxisValueLabel()
                            }
                        }
                        .frame(height: 90)
                    }
                }
            } else {
                // Skeleton shown for < 1 render cycle on memory-cache hit, slightly longer on cold launch
                LazyVGrid(
                    columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
                    spacing: 10
                ) {
                    ForEach(0..<6, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(.secondarySystemGroupedBackground))
                            .frame(height: 68)
                    }
                }
            }
        }
    }

    private func formatTotalDrivingTime(_ seconds: Double) -> String {
        let totalMin = Int(seconds) / 60
        let days  = totalMin / (24 * 60)
        let hours = (totalMin % (24 * 60)) / 60
        let mins  = totalMin % 60
        if days > 0  { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(mins)m"
    }
}

// MARK: - Filter chip row

private struct FilterChipRow: View {
    @Binding var activeTimeFilter: TimeFilter?
    @Binding var activeDurationFilter: DurationFilter?
    @Binding var useCustomRange: Bool
    @Binding var showDateRangePicker: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(TimeFilter.allCases, id: \.self) { filter in
                    FilterChip(label: filter.rawValue, isActive: activeTimeFilter == filter) {
                        if activeTimeFilter == filter {
                            activeTimeFilter = nil
                        } else {
                            activeTimeFilter = filter
                            useCustomRange = false
                        }
                    }
                }

                FilterChip(
                    label: "Custom Range",
                    isActive: useCustomRange,
                    systemImage: "calendar"
                ) {
                    showDateRangePicker = true
                }

                Rectangle()
                    .fill(Color(.separator))
                    .frame(width: 1, height: 20)
                    .padding(.horizontal, 2)

                ForEach(DurationFilter.allCases, id: \.self) { filter in
                    FilterChip(label: filter.rawValue, isActive: activeDurationFilter == filter) {
                        activeDurationFilter = activeDurationFilter == filter ? nil : filter
                    }
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
    }
}

// MARK: - Filter chip

private struct FilterChip: View {
    let label: String
    let isActive: Bool
    var systemImage: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(label)
                    .font(.system(size: 13, weight: .medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                isActive ? Color.accentColor : Color(.secondarySystemGroupedBackground),
                in: Capsule()
            )
            .foregroundStyle(isActive ? Color.white : Color(.label))
        }
        .buttonStyle(.plain)
        .animation(.easeInOut(duration: 0.15), value: isActive)
    }
}

// MARK: - Date range picker sheet

private struct DateRangePickerSheet: View {
    @Binding var startDate: Date
    @Binding var endDate: Date
    @Binding var isPresented: Bool
    let onApply: () -> Void

    var body: some View {
        NavigationStack {
            Form {
                DatePicker("From", selection: $startDate, displayedComponents: .date)
                DatePicker("To", selection: $endDate, in: startDate..., displayedComponents: .date)
            }
            .navigationTitle("Custom Date Range")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { isPresented = false }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Apply") {
                        onApply()
                        isPresented = false
                    }
                    .fontWeight(.semibold)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Drive card row

private struct SessionCardView: View {
    let session: DriveSummary
    @AppStorage("ds.showDrivingScore") private var showDrivingScore = true
    @AppStorage("ds.geoLabels") private var geoLabels = true

    private var score: Int { Int(session.smoothnessScore) }

    private var primaryLabel: String {
        if geoLabels, let label = session.routeLabel { return label }
        return session.startDate.formatted(date: .abbreviated, time: .shortened)
    }

    private var timeRange: String {
        let end = session.startDate.addingTimeInterval(session.durationSeconds)
        let fmt = Date.FormatStyle(date: .omitted, time: .shortened)
        return "\(session.startDate.formatted(fmt)) – \(end.formatted(fmt))"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                RouteThumbnailView(session: session)
                    .frame(width: 88, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(primaryLabel)
                            .font(.system(size: 17, weight: .semibold))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)

                        if geoLabels && session.routeLabel != nil {
                            Text(session.startDate.formatted(date: .abbreviated, time: .omitted))
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }

                        Text(timeRange)
                            .font(.system(size: 13))
                            .foregroundStyle(.tertiary)

                        if session.isTest {
                            Text("\(Image(systemName: "flask")) Test drive")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer(minLength: 8)

                    if session.driveMode == .normal {
                        if showDrivingScore {
                            ScoreRing(value: score, size: 42)
                        }
                    } else {
                        DriveModeCircle(mode: session.driveMode)
                    }
                }
                .frame(maxWidth: .infinity)
            }

            Divider()
                .padding(.top, 10)

            HStack(spacing: 0) {
                DriveStatPill(systemImage: "arrow.left.and.right", label: formatDistance(session.totalDistanceM))
                Spacer()
                DriveStatPill(systemImage: "clock", label: formatDuration(session.durationSeconds))
                if session.driveMode.receivesScore {
                    Spacer()
                    DriveStatPill(systemImage: "speedometer", label: "\(Int(session.maxSpeedMps * 3.6)) km/h")
                }
            }
            .padding(.top, 10)
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - Drive mode circle (replaces score ring for non-normal drives)

private struct DriveModeCircle: View {
    let mode: DriveMode
    var size: CGFloat = 42

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color(.systemFill), lineWidth: 4.5)
            Circle()
                .stroke(mode.color, style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
            Image(systemName: mode.sfSymbol)
                .font(.system(size: size * 0.34, weight: .semibold))
                .foregroundStyle(mode.color)
        }
        .frame(width: size, height: size)
    }
}

