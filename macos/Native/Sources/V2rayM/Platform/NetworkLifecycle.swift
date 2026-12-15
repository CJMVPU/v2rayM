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

    private var monitor: NWPathMonitor?
    private var observers: [NSObjectProtocol] = []
    private var signature: String?
    func observe(sleep: @escaping @MainActor @Sendable (Bool) -> Void,
         change: @escaping @MainActor @Sendable (Bool) -> Void, resume: @escaping @MainActor @Sendable () -> Void) {
        stop()
        let center = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [(NSWorkspace.willSleepNotification, true), (NSWorkspace.didWakeNotification, false)] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { sleep(asleep) }
            })
        }
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { resume() }
            })
        }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let physical = path.availableInterfaces
                .filter { !$0.name.hasPrefix("utun") && $0.type != .loopback }
                .map(\.name)
                .sorted()
            let available = path.status == .satisfied && !physical.isEmpty
            let value = available
                ? physical.joined(separator: ",") + "|" + path.gateways.map { String(describing: $0) }.sorted().joined(separator: ",")
                : ""
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                guard value != self.signature else { return }
                self.signature = value
                change(available)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "v2rayM.physical-path"))
        monitor = pathMonitor
    }
    private func stop() {
        monitor?.cancel(); monitor = nil
        signature = nil
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
    }
    isolated deinit { stop() }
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
