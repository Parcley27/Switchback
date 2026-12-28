//
//  DriveAnalysis.swift
//  DriverStats
//
//  Pure, thread-safe versions of the per-drive computations.
//

import Foundation

/// The user's detection settings, captured once so work can run off the main thread.
nonisolated struct AnalysisSettings: Equatable, Sendable {
    var hardThreshold = 0.3
    var surfaceThreshold = 0.4
    var autoSmooth = true
    var smoothWindowSeconds = 0.5
    var suppressVertical = true

    static func stored(in ud: UserDefaults = .standard) -> AnalysisSettings {
        AnalysisSettings(
            hardThreshold:       (ud.object(forKey: "ds.hardThreshold")    as? Double) ?? 0.3,
            surfaceThreshold:    (ud.object(forKey: "ds.surfaceThreshold") as? Double) ?? 0.4,
            autoSmooth:          (ud.object(forKey: "ds.autoSmooth")       as? Bool)   ?? true,
            smoothWindowSeconds: (ud.object(forKey: "ds.autoSmoothWindow") as? Double) ?? 0.5,
            suppressVertical:    (ud.object(forKey: "ds.suppressVertical") as? Bool)   ?? true)
    }
}

nonisolated struct AccelerationSummary: Equatable, Sendable {
    var hardAccel = 0, hardBraking = 0, hardCornering = 0, surface = 0
    var peakForward = 0.0, peakBraking = 0.0, peakRight = 0.0, peakLeft = 0.0
    var peakUp = 0.0, peakDown = 0.0, peakNet = 0.0
    var rmsForward = 0.0, rmsLateral = 0.0, rmsVertical = 0.0, rmsNet = 0.0
    var avgForward = 0.0, avgLateral = 0.0, avgVertical = 0.0, avgNet = 0.0
    var jerkForward = 0.0, jerkBraking = 0.0, jerkRight = 0.0, jerkLeft = 0.0, jerkNet = 0.0

    /// Returns nil when there are no usable raw samples (the stored stats then stay as they are).
    ///
    /// The window is at most 10 samples, so it is re-summed oldest-to-newest at each step. That keeps
    /// results bit-identical to earlier versions, where a running sum would accumulate rounding error.
    init?(_ s: SensorSamples, _ cfg: AnalysisSettings) {
        let count = s.fwd.count
        guard count > 0, s.lat.count == count, s.vert.count == count else { return nil }
        let rate = 10.0
        let window = cfg.autoSmooth ? max(1, Int(cfg.smoothWindowSeconds * rate)) : 1
        let dt = 1.0 / rate, hard = cfg.hardThreshold
        var inHA = false, inHB = false, inHC = false, inSE = false
        var sqF = 0.0, sqL = 0.0, sqV = 0.0, sqN = 0.0
        var prev = SIMD3<Double>.zero

        s.fwd.withUnsafeBufferPointer { fwd in
        s.lat.withUnsafeBufferPointer { lat in
        s.vert.withUnsafeBufferPointer { vert in
            for i in 0..<count {
                let first = max(0, i - window + 1)
                var sum = SIMD3<Double>.zero
                for j in first...i { sum += SIMD3(Double(fwd[j]), Double(lat[j]), Double(vert[j])) }
                let sv = sum / Double(i - first + 1)
                let f = sv.x, l = sv.y, v = cfg.suppressVertical ? 0.0 : sv.z
                let net = (f*f + l*l + v*v).squareRoot()

                sqF += f*f; sqL += l*l; sqV += v*v; sqN += net*net
                avgForward += abs(f); avgLateral += abs(l); avgVertical += abs(v); avgNet += net
                peakForward = max(peakForward, f); peakBraking = min(peakBraking, f)
                peakRight = max(peakRight, l); peakLeft = min(peakLeft, l)
                peakUp = max(peakUp, sv.z); peakDown = min(peakDown, sv.z)
                peakNet = max(peakNet, net)

                let ha = f > hard;                                  if ha && !inHA { hardAccel += 1 };     inHA = ha
                let hb = f < -hard;                                 if hb && !inHB { hardBraking += 1 };   inHB = hb
                let hc = abs(l) > hard;                             if hc && !inHC { hardCornering += 1 }; inHC = hc
                let se = abs(Double(vert[i])) > cfg.surfaceThreshold; if se && !inSE { surface += 1 };     inSE = se

                if i > 0 {
                    let jF = (sv.x - prev.x)/dt, jL = (sv.y - prev.y)/dt, jV = cfg.suppressVertical ? 0 : (sv.z - prev.z)/dt
                    jerkForward = max(jerkForward, jF); jerkBraking = min(jerkBraking, jF)
                    jerkRight = max(jerkRight, jL); jerkLeft = min(jerkLeft, jL)
                    jerkNet = max(jerkNet, (jF*jF + jL*jL + jV*jV).squareRoot())
                }
                prev = sv
            }
        }}}

        let n = Double(count)
        rmsForward = (sqF/n).squareRoot(); rmsLateral = (sqL/n).squareRoot()
        rmsVertical = (sqV/n).squareRoot(); rmsNet = (sqN/n).squareRoot()
        avgForward /= n; avgLateral /= n; avgVertical /= n; avgNet /= n
    }
}

extension EventSamples {
    /// Replaces the surface-event entries with ones detected from the raw vertical samples (rising
    /// edges, mapped to the proportional route point). Unchanged without samples or a route.
    nonisolated func replacingSurfaceEvents(vertical: [Float], route: RouteSamples, threshold: Double) -> EventSamples {
        guard !vertical.isEmpty, route.count >= 2, route.lons.count >= route.count else { return self }
        let surface = 5  // PeakEventType.surface
        var out = EventSamples()
        for i in 0..<count where types[i] != surface { out.append(type: types[i], lat: lats[i], lon: lons[i], text: text[i]) }
        var inEvent = false
        for (i, sample) in vertical.enumerated() {
            let g = abs(Double(sample))
            let now = g > threshold
            if now && !inEvent {
                let frac = Double(i) / Double(max(1, vertical.count - 1))
                let at = min(route.count - 1, max(0, Int(frac * Double(route.count - 1))))
                out.append(type: surface, lat: route.lats[at], lon: route.lons[at], text: String(format: "%.2f g", g))
            }
            inEvent = now
        }
        return out
    }
}
