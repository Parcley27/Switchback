import SwiftData
import SwiftUI
import UIKit

@main struct BenchApp: App {
    @State private var status = "Running…"
    var body: some Scene {
        WindowGroup {
            Text(status).font(.headline)
                .task {
                    UIApplication.shared.isIdleTimerDisabled = true
                    print("DEVICE|\(ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] ?? machine())|\(benchVariant)|thermal \(ProcessInfo.processInfo.thermalState.rawValue)")
                    Bench.startMemoryLog()
                    await runBenchmarks()
                    print("DONE|thermal \(ProcessInfo.processInfo.thermalState.rawValue)"); fflush(stdout)
                    status = "Done"
                    exit(0)
                }
        }
    }
    private func machine() -> String {
        var u = utsname(); uname(&u)
        return withUnsafeBytes(of: &u.machine) { String(cString: $0.bindMemory(to: CChar.self).baseAddress!) }
    }
}

/// Lays a view out and draws it in a real window, the way the app would show it.
@MainActor func renderInWindow<V: View>(_ view: V, size: CGSize = CGSize(width: 402, height: 874)) {
    let scene = UIApplication.shared.connectedScenes.first as! UIWindowScene
    let w = UIWindow(windowScene: scene); w.frame = CGRect(origin: .zero, size: size)
    let host = UIHostingController(rootView: view); w.rootViewController = host; w.isHidden = false
    w.layoutIfNeeded(); CATransaction.flush()
    w.isHidden = true; w.rootViewController = nil
}

/// Keeps a view on screen so state changes can be timed the way they happen in use.
@MainActor final class LiveHost {
    private let window: UIWindow
    init<V: View>(_ view: V) {
        window = UIWindow(windowScene: UIApplication.shared.connectedScenes.first as! UIWindowScene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 200)
        window.rootViewController = UIHostingController(rootView: view); window.isHidden = false
        update()
    }
    func update() { window.rootViewController!.view.setNeedsLayout(); window.layoutIfNeeded(); CATransaction.flush() }
    func pixels() -> Data {
        UIGraphicsImageRenderer(bounds: window.bounds).pngData { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
    }
    func close() { window.isHidden = true; window.rootViewController = nil }
}

/// Waits for the next display frame, so SwiftUI has finished whatever a state change caused.
@MainActor func nextFrame() async {
    final class Target: NSObject { var done: (() -> Void)?; @objc func tick(_ l: CADisplayLink) { l.invalidate(); done?() } }
    await withCheckedContinuation { c in let t = Target(); t.done = { c.resume() }; CADisplayLink(target: t, selector: #selector(Target.tick)).add(to: .main, forMode: .common) }
}

/// Main-thread CPU time per finger movement, over real frames. An idle run is subtracted, so
/// waiting for the display is not counted as work.
@MainActor func timeScrub<V: View>(_ view: V, set: @escaping (Double) -> Void) async {
    func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }
    let host = LiveHost(view)
    func pixels(_ f: Double) async -> Data { set(f); for _ in 0..<10 { await nextFrame() }; return host.pixels() }
    let a = await pixels(0.2), b = await pixels(0.8)
    print("CHECK|scrubbing changes the screen|\(a != b)")
    func perFrame(_ move: Bool) async -> Double {
        let t = cpu(); for i in 0..<60 { if move { set(Double(i % 50) / 50) }; await nextFrame() }; return (cpu() - t) / 60
    }
    var cost: [Double] = []
    for _ in 0..<7 { let idle = await perFrame(false); cost.append(max(0, await perFrame(true) - idle)) }
    Bench.record("scrub: main-thread work per finger movement", cost, note: "live chart")
    host.close()
}

/// Saves what a view looks like, for comparing the two versions side by side.
@MainActor func saveLook<V: View>(_ name: String, _ view: V) async throws {
    let host = LiveHost(view.padding().background(Color.white)); for _ in 0..<20 { await nextFrame() }
    try host.pixels().write(to: URL.applicationSupportDirectory.appending(path: "look-\(name)-\(benchVariant).png")); host.close()
}
let lookSamples: [AccelerationSample] = (0..<300).map { i in
    let t = Double(i)
    return AccelerationSample(id: i, elapsedSeconds: t / 20, forward: sin(t / 9) * 0.4, lateral: 0, vertical: 0)
}
let lookSpeeds: [Double] = (0..<1300).map { i in
    let t = Double(i), slow: Double = 30 * sin(t / 60), quick: Double = 10 * sin(t / 7)
    return 40 + slow + quick
}
