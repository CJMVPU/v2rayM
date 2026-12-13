import AppKit
import Metal
import IOKit
import SwiftUI
import XCTest
@testable import V2rayM
@testable import V2rayMKit

/// Real NSWindow and RealityKit stage with an isolated, offline dashboard.
/// CPU and memory are per process. GPU utilization is a device-wide sample,
/// which can include unrelated applications and the window compositor.
@MainActor final class WindowResourceTests: XCTestCase {
    private struct Sample {
        let wall = ProcessInfo.processInfo.systemUptime
        let cpu: Double
        let gpu: UInt64
        let resident: UInt64
        let footprint: UInt64

        init() throws {
            var usage = rusage()
            guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw CocoaError(.fileReadUnknown) }
            cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
                + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
            var power = task_power_info_v2_data_t()
            var info = task_vm_info_data_t()
            func read<T>(_ value: inout T, _ flavor: Int32) throws {
                var count = mach_msg_type_number_t(MemoryLayout<T>.size / MemoryLayout<integer_t>.size)
                let result = withUnsafeMutablePointer(to: &value) { ptr in
                    ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                        task_info(mach_task_self_, task_flavor_t(flavor), $0, &count)
                    }
                }
                guard result == KERN_SUCCESS else { throw CocoaError(.fileReadUnknown) }
            }
            try read(&power, TASK_POWER_INFO_V2)
            try read(&info, TASK_VM_INFO)
            gpu = power.gpu_energy.task_gpu_utilisation
            resident = info.resident_size
            footprint = info.phys_footprint
        }
    }

    func testWindowResources() async throws {
        guard let path = ProcessInfo.processInfo.environment["V2RAYM_WINDOW_RESOURCES"] else {
            throw XCTSkip("Set V2RAYM_WINDOW_RESOURCES for offline CPU, GPU and memory sampling")
        }
        let policy = NSApplication.shared.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        defer { NSApp.setActivationPolicy(policy) }
        NSApp.finishLaunching()
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
        defer { if service != 0 { IOObjectRelease(service) } }
        let gpu = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        AppFont.register()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let model = AppModel(dataDirectory: root)
        model.ready = true
        model.systemProxyEnabled = true
        model.status = try JSONDecoder().decode(RuntimeStatus.self, from: Data(#"{"coreRunning":true,"runtimeState":"running","xrayAvailable":true,"runningProfileId":"offline","statisticsEnabled":true,"trafficEnabled":true}"#.utf8))
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 860, height: 600),
                              styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.titlebarAppearsTransparent = true
        let host = NSHostingView(rootView: ContentView().environmentObject(model).font(AppFont.body)
            .buttonStyle(HoverButtonStyle()).environment(\.colorScheme, .dark))
        window.contentView = host
        defer { window.close() }
        var report = [String: [String: Double]]()
        func settle(_ ticks: Int = 30) async throws {
            for _ in 0..<ticks {
                while let event = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        func stage(in view: NSView) -> RealityStageView? {
            if let stage = view as? RealityStageView { return stage }
            for child in view.subviews {
                if let found = stage(in: child) { return found }
            }
            return nil
        }
        func measure(_ name: String) async throws {
            try await settle()
            let before = try Sample()
            var deviceLoads = [Double]()
            for i in 0..<6 {
                if service != 0, let stats = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, nil, 0)?.takeRetainedValue() as? NSDictionary,
                   let load = stats["Device Utilization %"] as? NSNumber { deviceLoads.append(load.doubleValue) }
                let now = Date()
                let traffic = RuntimeTraffic(proxyUp: 1000, proxyDown: Double(1000 + i * 300),
                                             directUp: 200, directDown: 500, sampleSeconds: 60,
                                             sampledAt: ISO8601DateFormatter().string(from: now))
                model.status?.traffic = traffic
                model.lastStatusRefresh = now
                if let value = model.status { model.telemetry.record(value, now: now) }
                try await settle(10)
            }
            let after = try Sample()
            let seconds = after.wall - before.wall
            let renderer = try XCTUnwrap(stage(in: host))
            report[name] = ["miniaturized": window.isMiniaturized ? 1 : 0,
                            "appActive": NSApp.isActive ? 1 : 0,
                            "key": window.isKeyWindow ? 1 : 0, "suspended": renderer.suspended ? 1 : 0,
                            "seconds": seconds, "cpuPercentOneCore": (after.cpu - before.cpu) * 100 / seconds,
                            "metalAllocatedMiB": Double(gpu.currentAllocatedSize) / 1048576,
                            "taskGPUCounterDelta": Double(after.gpu) - Double(before.gpu),
                            "rssMiB": Double(after.resident) / 1048576, "footprintMiB": Double(after.footprint) / 1048576]
            if !deviceLoads.isEmpty {
                report[name]?["systemGPUPercent"] = deviceLoads.reduce(0, +) / Double(deviceLoads.count)
            }
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await measure("visible")
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(report["visible"]?["suspended"], 0)
        window.orderOut(nil)
        try await measure("hidden")
        XCTAssertFalse(window.isVisible)
        XCTAssertEqual(report["hidden"]?["suspended"], 1)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await settle()
        XCTAssertTrue(window.isKeyWindow)
        WindowMinimizeCoordinator.shared.request(window)
        try await settle()
        // Stage Manager can move a window to its strip without setting the
        // Dock miniaturization bit. Record the two outcomes separately.
        if window.isMiniaturized {
            try await measure("minimized")
            XCTAssertTrue(window.isMiniaturized)
            XCTAssertEqual(report["minimized"]?["suspended"], 1)
            window.deminiaturize(nil)
        } else {
            try await measure("minimizeToStage")
            XCTAssertFalse(window.isKeyWindow)
            XCTAssertEqual(report["minimizeToStage"]?["suspended"], 1)
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        try await measure("restored")
        XCTAssertFalse(window.isMiniaturized)
        XCTAssertTrue(window.isVisible)
        XCTAssertEqual(report["restored"]?["suspended"], 0)
        try JSONEncoder().encode(report).write(to: URL(fileURLWithPath: path))
    }
}
