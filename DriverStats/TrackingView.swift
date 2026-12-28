//
//  TrackingView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import SwiftUI
import UIKit

struct TrackingView: View {
    let motion: MotionManager
    let location: LocationManager
    @Binding var isTracking: Bool

    @AppStorage("ds.keepScreenOn") private var keepScreenOn: Bool = false
    @AppStorage("ds.feltDirection") private var feltDirection: Bool = false
    @State private var sessionResult: SessionResult? = nil
    @EnvironmentObject private var recorder: SessionRecorder
    /// Compact when the phone is on its side, e.g. in a car mount.
    @Environment(\.verticalSizeClass) private var heightClass

    private var isLandscape: Bool { heightClass == .compact }
    /// Room for the page dots, which are drawn over the bottom of each page.
    private var dotsHeight: CGFloat { isLandscape ? 28 : 40 }

    private var stats: SessionStats? { motion.sessionStats }

    var body: some View {
        TabView {
            timerSpeedPage
            ggPage
            sessionStatsPage
        }
        .background(Color(.systemBackground))
        .scrollContentBackground(.hidden)
        .tabViewStyle(.page(indexDisplayMode: .automatic))
        .indexViewStyle(.page(backgroundDisplayMode: .never))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .navigationTitle("Recording")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(isLandscape ? .hidden : .automatic, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                HStack(spacing: 6) {
                    Image(systemName: "circle.fill").font(.caption2).foregroundStyle(.red).accessibilityHidden(true)
                    Text("Recording").font(.headline)
                }
            }
        }
        .safeAreaBar(edge: .bottom) {
            Button(action: stopSession) {
                Label("Stop & Save", systemImage: "stop.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(.red)
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .onAppear {
            UIPageControl.appearance().currentPageIndicatorTintColor = .label
            UIPageControl.appearance().pageIndicatorTintColor = .tertiaryLabel
            if keepScreenOn { UIApplication.shared.isIdleTimerDisabled = true }
        }
        .onDisappear {
            UIPageControl.appearance().currentPageIndicatorTintColor = nil
            UIPageControl.appearance().pageIndicatorTintColor = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .sheet(item: $sessionResult, onDismiss: { isTracking = false }) { result in
            SessionResultsView(result: result)
        }
    }

    // MARK: - Page 1: Timer + Speed

    private var timerSpeedPage: some View {
        GeometryReader { geo in
            let room = isLandscape ? geo.size.height - dotsHeight - 12 : min(geo.size.width - 60, geo.size.height - dotsHeight - 150)
            let layout = isLandscape ? AnyLayout(HStackLayout(spacing: 24)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                Spacer(minLength: 0)
                Text(stats.map { formatDuration($0.durationSeconds) } ?? "0:00")
                    .font(.system(size: 88, weight: .semibold, design: .monospaced))
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(.horizontal, 20)
                Spacer(minLength: 0)
                Dial(value: max(0, location.speed * 3.6), max: 200, unit: "km/h", label: "speed",
                     size: max(120, min(250, room)), zone: .accentColor, bigValue: true)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, dotsHeight)
        }
        .background(Color(.systemBackground))
    }

    // MARK: - Page 2: G-force diagram and table

    private var ggPage: some View {
        GeometryReader { geo in
            let side = isLandscape ? geo.size.height - dotsHeight - 8 : min(geo.size.width - 32, geo.size.height * 0.48)
            let layout = isLandscape ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 16))
            ScrollView {
                layout {
                    GGDiagram(points: ggTrail, gmax: 0.7, size: max(120, side), showTrail: true, current: ggCurrent,
                              isFelt: feltDirection, hardThreshold: motion.hardThresholdG)
                    gTable
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, minHeight: geo.size.height - dotsHeight)
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.bottom, dotsHeight)
        }
        .background(Color(.systemBackground))
    }

    private var gTable: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("G-Force").foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                Text("Live").foregroundStyle(.secondary).frame(minWidth: 96, alignment: .trailing)
                Text("Peak").foregroundStyle(Color.accentColor).frame(minWidth: 96, alignment: .trailing)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Divider()

            gTableRow("Forward",  liveValue: liveForwardStr,  peakValue: peakForwardStr)
            gTableRow("Lateral",  liveValue: liveLateralStr,  peakValue: peakLateralStr)
            gTableRow("Vertical", liveValue: liveVerticalStr, peakValue: peakVerticalStr)
            gTableRow("Net",      liveValue: liveNetStr,      peakValue: peakNetStr, isLast: true)
        }
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    // MARK: - Page 3: Session Stats

    private var sessionStatsPage: some View {
        ScrollView {
            VStack(spacing: 16) {
                StatGrid(columns: 2) {
                    StatCell(label: "Distance",    value: stats.map { formatDistance($0.totalDistanceM) } ?? "—",        cardBackground: Color(.secondarySystemBackground), valueSize: 28)
                    StatCell(label: "Moving time", value: stats.map { formatDuration($0.movingTimeSeconds) } ?? "—",     cardBackground: Color(.secondarySystemBackground), valueSize: 28)
                    StatCell(label: "Max speed",   value: stats.map { String(format: "%.0f km/h", $0.maxSpeedMps * 3.6) } ?? "—", cardBackground: Color(.secondarySystemBackground), valueSize: 28)
                    StatCell(label: "Stops",       value: stats.map { "\($0.stopCount)" } ?? "—",                        cardBackground: Color(.secondarySystemBackground), valueSize: 28)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Hard Events")
                            .font(.subheadline.weight(.medium))
                            .textCase(.uppercase)
                            .foregroundStyle(.secondary)
                            .tracking(0.3)
                        Spacer()
                        Text(String(format: "over %.2f g", motion.hardThresholdG))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    StatGrid {
                        StatCell(label: "Accel",  value: "\(stats?.hardAccelCount ?? 0)",     accent: true, cardBackground: Color(.secondarySystemBackground), valueSize: 28)
                        StatCell(label: "Brake",  value: "\(stats?.hardBrakingCount ?? 0)",   accent: true, cardBackground: Color(.secondarySystemBackground), valueSize: 28)
                        StatCell(label: "Corner", value: "\(stats?.hardCorneringCount ?? 0)", accent: true, cardBackground: Color(.secondarySystemBackground), valueSize: 28)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
        }
        .scrollBounceBehavior(.basedOnSize)
        .padding(.bottom, dotsHeight)
        .background(Color(.systemBackground))
    }

    // MARK: - G Table Row

    @ViewBuilder
    private func gTableRow(_ label: String, liveValue: String, peakValue: String, isLast: Bool = false) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text(label)
                    .font(.headline)
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .foregroundStyle(Color(.label))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(liveValue)
                    .font(.system(.title3, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .frame(minWidth: 96, alignment: .trailing)
                Text(peakValue)
                    .font(.system(.title3, design: .monospaced))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1).minimumScaleFactor(0.6)
                    .frame(minWidth: 96, alignment: .trailing)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, isLandscape ? 7 : 15)
            .accessibilityElement(children: .combine)
            if !isLast {
                Divider().padding(.leading, 16)
            }
        }
    }

    // MARK: - Live G values

    private var liveForwardStr: String {
        let s = feltDirection ? -1.0 : 1.0
        return motion.displayAcceleration.map { String(format: "%+.2f g", $0.forward * s) } ?? "—"
    }

    private var liveLateralStr: String {
        let s = feltDirection ? -1.0 : 1.0
        return motion.displayAcceleration.map { String(format: "%+.2f g", $0.lateral * s) } ?? "—"
    }

    private var liveVerticalStr: String {
        motion.displayAcceleration.map { String(format: "%+.2f g", $0.vertical) } ?? "—"
    }

    private var liveNetStr: String {
        motion.displayAcceleration.map { a in
            let net = (a.forward * a.forward + a.lateral * a.lateral + a.vertical * a.vertical).squareRoot()
            return String(format: "%.2f g", net)
        } ?? "—"
    }

    // MARK: - Peak G values (session max in each axis)

    private var peakForwardStr: String {
        guard let s = stats else { return "—" }
        return String(format: "%.2f g", max(s.peakForward, abs(s.peakBraking)))
    }

    private var peakLateralStr: String {
        guard let s = stats else { return "—" }
        return String(format: "%.2f g", max(abs(s.peakRight), abs(s.peakLeft)))
    }

    private var peakVerticalStr: String {
        // Not measured while bumps are ignored.
        guard let s = stats, !motion.suppressVerticalEvents else { return "—" }
        return String(format: "%.2f g", max(s.peakUp, abs(s.peakDown)))
    }

    private var peakNetStr: String {
        stats.map { String(format: "%.2f g", $0.peakNetAccel) } ?? "—"
    }

    // MARK: - GG helpers

    private var ggTrail: [GGPoint] {
        let s = feltDirection ? -1.0 : 1.0
        return motion.recentSamples.map { GGPoint(lat: $0.lateral * s, fwd: $0.forward * s) }
    }

    private var ggCurrent: GGPoint? {
        guard let a = motion.displayAcceleration else { return nil }
        let s = feltDirection ? -1.0 : 1.0
        return GGPoint(lat: a.lateral * s, fwd: a.forward * s)
    }

    // MARK: - Stop

    private func stopSession() {
        recorder.cancelTimer()
        motion.endSession()
        location.stopTrack()
        guard let stats = motion.sessionStats else { return }
        sessionResult = SessionResult(
            stats: stats,
            track: location.trackPoints,
            peakEvents: motion.peakEvents,
            ggSamples: motion.ggSamples,
            rawFwd: motion.rawSessionFwd,
            rawLat: motion.rawSessionLat,
            rawVert: motion.rawSessionVert,
            lapSplits: location.lapSplits
        )
    }
}
