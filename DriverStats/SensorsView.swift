//
//  SensorsView.swift
//  DriverStats
//
//  Created by Pierce Oxley on 7/6/26.
//

import Charts
import SwiftUI

/// Stops reading sensor values while another tab is showing, so hidden charts aren't redrawn.
struct SensorsView: View {
    let motion: MotionManager
    let location: LocationManager
    @State private var isVisible = false

    var body: some View {
        Group {
            if isVisible { LiveSensorsList(motion: motion, location: location) } else { Color(.systemGroupedBackground) }
        }
        .navigationTitle("Live Sensors")
        .onAppear { isVisible = true }
        .onDisappear { isVisible = false }
    }
}

private struct LiveSensorsList: View {
    let motion: MotionManager
    let location: LocationManager
    @AppStorage("ds.feltDirection") private var feltDirection = false

    var body: some View {
        List {

            if !location.isCourseReliable {
                Section {
                    HStack(spacing: 10) {
                        Image(systemName: "location.slash.fill")
                            .foregroundStyle(.orange)
                        Text("Start driving for accurate readings")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .listRowBackground(Color.orange.opacity(0.08))
                }
            }

            Section("G-Force") {
                VStack(spacing: 18) {
                    GravityBubble(
                        forward: fwdValue,
                        lateral: latValue,
                        gmax: 0.6, size: 200,
                        isStable: motion.isStable,
                        isFelt: feltDirection
                    )
                    VStack(spacing: 9) {
                        BarMeter(label: "Lateral", value: latValue, max: 0.6,
                                 display: barDisplay(latValue), color: .green, bidirectional: true)
                        BarMeter(label: "Longitudinal", value: fwdValue, max: 0.6,
                                 display: barDisplay(fwdValue), color: .accentColor, bidirectional: true)
                        BarMeter(label: "Vertical", value: vertValue, max: 0.6,
                                 display: barDisplay(vertValue), color: .purple, bidirectional: true)
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                AccelStrip(title: feltDirection ? "Pushed forward / back" : "Forward / brake",
                           samples: motion.recentSamples, value: \.forward,
                           color: .accentColor, scale: feltDirection ? -1.0 : 1.0)
                AccelStrip(title: feltDirection ? "Pushed left / right" : "Right / left",
                           samples: motion.recentSamples, value: \.lateral,
                           color: .green, scale: feltDirection ? -1.0 : 1.0)
                AccelStrip(title: "Up / down",
                           samples: motion.recentSamples, value: \.vertical,
                           color: .purple)
            } header: {
                HStack {
                    Text("Acceleration")
                    Spacer()
                    Text("last 15 s").font(.caption2).foregroundStyle(.secondary)
                }
                .textCase(nil)
            }

            Section {
                LabeledContent("Heading", value: headingText)
            }
        }
        .listStyle(.insetGrouped)
    }

    // Felt-direction-adjusted axis values, shared by the bubble and the bars.
    private var latValue: Double {
        let v = motion.displayAcceleration?.lateral ?? 0
        return feltDirection ? -v : v
    }
    private var fwdValue: Double {
        let v = motion.displayAcceleration?.forward ?? 0
        return feltDirection ? -v : v
    }
    private var vertValue: Double { motion.displayAcceleration?.vertical ?? 0 }

    private func barDisplay(_ v: Double) -> String {
        motion.displayAcceleration == nil ? "—" : String(format: "%+.2f g", v)
    }

    private var headingText: String {
        switch motion.headingStatus {
        case .noFix: return "No fix"
        case .gpsFix(let c, _, _): return String(format: "%.0f° · GPS", c)
        case .propagated(_, let cur, _): return String(format: "%.0f° · estimated", cur)
        }
    }
}
