import AppKit
import Network

/// Observe physical paths separately so our own utun restart does not trigger
/// another recovery. No SSIDs or network credentials are read.
@MainActor protocol NetworkEvents: AnyObject {
    var displaysAsleep: Bool { get }
    func observe(sleep: @escaping @MainActor @Sendable (Bool) -> Void, change: @escaping @MainActor @Sendable (Bool) -> Void,
                 resume: @escaping @MainActor @Sendable () -> Void)
}

@MainActor final class NetworkLifecycle: NetworkEvents {
    var displaysAsleep: Bool {
        let screens = NSScreen.screens
        return !screens.isEmpty && screens.allSatisfy { screen in
            let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return CGDisplayIsAsleep(id?.uint32Value ?? CGMainDisplayID()) != 0
        }
    }

    private var monitors: [NWPathMonitor] = []
    private var observers: [NSObjectProtocol] = []
    private var paths: [Int: String] = [:]
    private var signature: String?
    func observe(sleep: @escaping @MainActor @Sendable (Bool) -> Void,
         change: @escaping @MainActor @Sendable (Bool) -> Void, resume: @escaping @MainActor @Sendable () -> Void) {
        let center = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in sleep(asleep) }
            })
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                Task { @MainActor in resume() }
            })
        }
        for (index, type) in [NWInterface.InterfaceType.wifi, .wiredEthernet].enumerated() {
            let monitor = NWPathMonitor(requiredInterfaceType: type)
            monitor.pathUpdateHandler = { [weak self] path in
                let value = path.status == .satisfied
                    ? path.availableInterfaces.map(\.name).sorted().joined(separator: ",") + "|" + path.gateways.map { String(describing: $0) }.sorted().joined(separator: ",")
                    : ""
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.paths[index] = value
                    guard self.paths.count == 2 else { return }
                    let signature = (0..<2).map { self.paths[$0] ?? "" }.joined(separator: ";")
                    guard signature != self.signature else { return }
                    self.signature = signature
                    change(self.paths.values.contains { !$0.isEmpty })
                }
            }
            monitor.start(queue: DispatchQueue(label: "v2rayM.physical-path.\(index)"))
            monitors.append(monitor)
        }
    }
    isolated deinit {
        monitors.forEach { $0.cancel() }
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
    }
}

/// Continuous time includes system sleep. Suspending time excludes it. A busy
/// main thread delays both clocks equally, so rendering stalls don't look like sleep.
struct NetworkSleepDetector {
    private var continuous = ContinuousClock.now
    private var awake = SuspendingClock.now

    mutating func sample(continuous next: ContinuousClock.Instant = .now,
                         awake active: SuspendingClock.Instant = .now) -> Bool {
        defer { continuous = next; awake = active }
        return continuous.duration(to: next) - awake.duration(to: active) > .seconds(5)
    }
}
