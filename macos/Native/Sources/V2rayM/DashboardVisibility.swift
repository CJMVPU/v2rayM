import AppKit
import SwiftUI
import CoreGraphics

struct DashboardVisibilityState: Equatable {
    var windowVisible = false
    var minimized = false
    var minimizing = false
    var preparingToMinimize = false
    var surfaceRevision = 0
    var occluded = true
    var appHidden = false
    var appActive = true
    var locked = false
    var sleeping = false
    var sessionActive = true
    var requiresImmediatePause: Bool { !windowVisible || minimized || minimizing || preparingToMinimize || appHidden || locked || sleeping || !sessionActive }
    var permitsRendering: Bool { !requiresImmediatePause && !occluded && appActive }
}

/// An override is useful for offline compositor tests; production uses OS events.
private struct DashboardVisibilityOverrideKey: EnvironmentKey { static let defaultValue: Bool? = nil }
extension EnvironmentValues {
    var dashboardVisibilityOverride: Bool? {
        get { self[DashboardVisibilityOverrideKey.self] }
        set { self[DashboardVisibilityOverrideKey.self] = newValue }
    }
}

/// Keeps observation alive while the expensive dashboard subtree is suspended.
struct DashboardVisibilityObserver: NSViewRepresentable {
    var rendering = true
    let changed: (DashboardVisibilityState) -> Void
    func makeNSView(context: Context) -> Watcher { Watcher(changed: changed) }
    func updateNSView(_ view: Watcher, context: Context) {
        view.changed = changed
        if rendering { view.thaw() }
    }
    static func dismantleNSView(_ view: Watcher, coordinator: ()) { view.stop() }

    final class Watcher: NSView {
        var changed: (DashboardVisibilityState) -> Void
        private var state = DashboardVisibilityState()
        private var observations: [(NotificationCenter, NSObjectProtocol)] = []
        private var distributed: [NSObjectProtocol] = []
        private var lastValue: DashboardVisibilityState?
        private var minimizeRequestedAt: TimeInterval?
        private var frozenNotified = false
        private var resigning = false
        private var hiding = false
        private let querySession: () -> (locked: Bool, onConsole: Bool)?
        private let displayAsleep: (NSWindow) -> Bool
        init(changed: @escaping (DashboardVisibilityState) -> Void,
             querySession: @escaping () -> (locked: Bool, onConsole: Bool)? = {
                 (CGSessionCopyCurrentDictionary() as? [String: Any]).map {
                     ($0["CGSSessionScreenIsLocked"] as? Bool ?? false, $0[kCGSessionOnConsoleKey as String] as? Bool ?? true)
                 }
             }, displayAsleep: @escaping (NSWindow) -> Bool = { window in
                 let screen = window.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
                 return CGDisplayIsAsleep(screen?.uint32Value ?? CGMainDisplayID()) != 0
             }) {
            self.changed = changed
            self.querySession = querySession
            self.displayAsleep = displayAsleep
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) unavailable") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow(); stop()
            guard let window else { return }
            // Wake and fast-user-switch notifications can occur while this view is detached.
            state.sleeping = displayAsleep(window)
            state.sessionActive = true
            state.preparingToMinimize = WindowMinimizeCoordinator.shared.isPreparing(window)
            for name in [Notification.Name.windowMinimizePreparationBegan, .windowMinimizePreparationEnded] {
                observe(.default, name, object: window) { [weak self] note in
                    self?.state.preparingToMinimize = note == .windowMinimizePreparationBegan
                    self?.refresh(synchronous: true)
                }
            }
            // Stage Manager can move the key window to its strip without
            // miniaturization or application deactivation notifications.
            // Only latch a key loss caused by our explicit minimize request.
            observe(.default, .windowMinimizeSubmitted, object: window) { [weak self] _ in
                self?.minimizeRequestedAt = ProcessInfo.processInfo.systemUptime
            }
            observe(.default, NSWindow.didResignKeyNotification, object: window) { [weak self] _ in
                guard let self, let requested = self.minimizeRequestedAt else { return }
                self.minimizeRequestedAt = nil
                guard self.state.preparingToMinimize || ProcessInfo.processInfo.systemUptime - requested < 0.25 else { return }
                self.state.minimizing = true
                self.refresh(synchronous: true)
            }
            observe(.default, NSWindow.didBecomeKeyNotification, object: window) { [weak self] _ in
                self?.minimizeRequestedAt = nil
                guard let self, self.state.minimizing else { return }
                self.state.minimizing = false
                self.refresh(synchronous: true)
            }
            for name in [NSWindow.willMiniaturizeNotification, NSWindow.didMiniaturizeNotification,
                         NSWindow.didDeminiaturizeNotification, NSWindow.didMoveNotification,
                         NSWindow.didResizeNotification, NSWindow.didChangeScreenNotification,
                         NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification] {
                observe(.default, name, object: window) { [weak self] note in
                    guard let self else { return }
                    if note == NSWindow.willMiniaturizeNotification { self.state.minimizing = true }
                    if note == NSWindow.didMiniaturizeNotification || note == NSWindow.didDeminiaturizeNotification {
                        self.minimizeRequestedAt = nil
                        self.state.minimizing = false
                    }
                    self.state.surfaceRevision += 1
                    self.refresh(closing: note == NSWindow.willCloseNotification, synchronous: true)
                }
            }
            for name in [NSApplication.willHideNotification, NSApplication.didHideNotification, NSApplication.didUnhideNotification,
                         NSApplication.willResignActiveNotification, NSApplication.didBecomeActiveNotification,
                         NSApplication.didResignActiveNotification] {
                observe(.default, name) { [weak self] note in
                    guard let self else { return }
                    if note == NSApplication.willResignActiveNotification { self.resigning = true }
                    if note == NSApplication.didBecomeActiveNotification { self.resigning = false }
                    if note == NSApplication.willHideNotification { self.hiding = true }
                    if note == NSApplication.didUnhideNotification { self.hiding = false }
                    self.refresh(reconcileSession: note == NSApplication.didBecomeActiveNotification, synchronous: true)
                }
            }
            let workspace = NSWorkspace.shared.notificationCenter
            for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification] {
                observe(workspace, name) { [weak self] _ in self?.state.sleeping = true; self?.refresh() }
            }
            for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
                observe(workspace, name) { [weak self] _ in self?.state.sleeping = false; self?.refresh(reconcileSession: true) }
            }
            observe(workspace, NSWorkspace.sessionDidResignActiveNotification) { [weak self] _ in self?.state.sessionActive = false; self?.refresh() }
            observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] _ in self?.state.sessionActive = true; self?.refresh(reconcileSession: true) }
            // Distributed notifications cover lock/unlock even if the window's
            // occlusion notification arrives later. Initial state is queried too.
            for (name, locked) in [("com.apple.screenIsLocked", true), ("com.apple.screenIsUnlocked", false)] {
                distributed.append(DistributedNotificationCenter.default().addObserver(forName: Notification.Name(name), object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.state.locked = locked; self?.refresh(reconcileSession: false) }
                })
            }
            refresh(reconcileSession: true)
        }
        private func observe(_ center: NotificationCenter, _ name: Notification.Name, object: Any? = nil,
                             action: @escaping @MainActor @Sendable (Notification.Name) -> Void) {
            observations.append((center, center.addObserver(forName: name, object: object, queue: .main) { _ in
                MainActor.assumeIsolated { action(name) }
            }))
        }
        private func refresh(closing: Bool = false, reconcileSession: Bool = false, synchronous: Bool = false) {
            state.windowVisible = !closing && window?.isVisible == true
            state.minimized = window?.isMiniaturized == true
            state.occluded = window?.occlusionState.contains(.visible) != true
            state.appHidden = hiding || NSApplication.shared.isHidden
            state.appActive = !resigning && NSApplication.shared.isActive
            // Query at attachment/return/wake. Departure and geometry events use
            // the lock notifications' cached state, without a session-state query
            // on the critical path before invalidating the display link.
            if reconcileSession, let session = querySession() {
                state.locked = session.locked
                state.sessionActive = session.onConsole
            }
            let value = state
            guard value != lastValue else { return }
            lastValue = value
            if !value.permitsRendering {
                frozenNotified = true
                NotificationCenter.default.post(name: .dashboardWillFreeze, object: window)
            }
            // Early AppKit notifications must stop publication in this same turn.
            // Only initial attachment is deferred to avoid mutating a view update.
            if synchronous { changed(value); return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.lastValue == value else { return }
                self.changed(value)
            }
        }
        func thaw() {
            guard frozenNotified, state.permitsRendering, let window else { return }
            frozenNotified = false
            NotificationCenter.default.post(name: .dashboardDidThaw, object: window)
        }
        func stop() {
            observations.forEach { $0.0.removeObserver($0.1) }; observations.removeAll()
            distributed.forEach { DistributedNotificationCenter.default().removeObserver($0) }; distributed.removeAll()
            lastValue = nil; frozenNotified = false; resigning = false; hiding = false
            minimizeRequestedAt = nil
            state.minimizing = false; state.preparingToMinimize = false
        }
        isolated deinit { stop() }
    }
}

/// Stage Manager thumbnails can remain unoccluded. Observe foreground activity
/// as well; neither event is a transition-completion signal. Keep the
/// existing surface frozen until return has remained stable; never remove its tree.
enum DashboardPresentationPhase: Equatable {
    case live, suspended, returning, catchingUp
    var rendersMotion: Bool { self == .live || self == .catchingUp }
    var acceptsData: Bool { self == .live || self == .catchingUp }
    var permitsFlips: Bool { self == .live }
}

@MainActor final class DashboardVisibilityCoordinator: ObservableObject {
    /// Window-stage listeners run before dashboard data publishers so the RealityKit
    /// renderer is awake before catch-up ring fractions and plot frames arrive.
    var stagePhaseChanged: ((DashboardPresentationPhase) -> Void)?
    var phaseChanged: ((DashboardPresentationPhase) -> Void)?
    @Published private(set) var phase: DashboardPresentationPhase = .suspended {
        didSet {
            if phase != oldValue {
                stagePhaseChanged?(phase)
                phaseChanged?(phase)
            }
        }
    }
    private var worker: Task<Void, Never>?
    private var lastState: DashboardVisibilityState?
    private var hasPresented = false
    let returnDelay: TimeInterval
    let catchUpDuration: TimeInterval
    init(returnDelay: TimeInterval = 0.85, catchUpDuration: TimeInterval = 0.45) {
        self.returnDelay = returnDelay; self.catchUpDuration = catchUpDuration
    }
    func update(_ state: DashboardVisibilityState) {
        guard state != lastState else { return }
        let wasVisible = lastState?.permitsRendering == true
        lastState = state
        if wasVisible && state.permitsRendering && phase == .live { return }
        worker?.cancel(); worker = nil
        if !state.permitsRendering {
            transition(to: .suspended)
        } else if !hasPresented {
            hasPresented = true; transition(to: .live)
        } else {
            transition(to: .returning)
            worker = Task { @MainActor [weak self] in
                guard let self else { return }
                do { try await Task.sleep(for: .seconds(self.returnDelay)) } catch { return }
                guard !Task.isCancelled else { return }
                self.transition(to: .catchingUp)
                do { try await Task.sleep(for: .seconds(self.catchUpDuration)) } catch { return }
                guard !Task.isCancelled else { return }
                self.transition(to: .live)
            }
        }
    }
    private func transition(to next: DashboardPresentationPhase) {
        // @Published emits even when equal; geometry bursts must not invalidate
        // the dashboard again while it is already suspended or returning.
        if phase != next { phase = next }
    }
    func stop() { worker?.cancel(); worker = nil; lastState = nil; transition(to: .suspended) }
    deinit { worker?.cancel() }
}

private struct DashboardMotionEnabledKey: EnvironmentKey { static let defaultValue = true }
private struct DashboardFlipsEnabledKey: EnvironmentKey { static let defaultValue = true }
private struct WindowVisibilityCoordinatorKey: EnvironmentKey { static let defaultValue: DashboardVisibilityCoordinator? = nil }
extension EnvironmentValues {
    var dashboardMotionEnabled: Bool {
        get { self[DashboardMotionEnabledKey.self] }
        set { self[DashboardMotionEnabledKey.self] = newValue }
    }
    var dashboardFlipsEnabled: Bool {
        get { self[DashboardFlipsEnabledKey.self] }
        set { self[DashboardFlipsEnabledKey.self] = newValue }
    }
    var windowVisibility: DashboardVisibilityCoordinator? {
        get { self[WindowVisibilityCoordinatorKey.self] }
        set { self[WindowVisibilityCoordinatorKey.self] = newValue }
    }
}

extension Notification.Name {
    static let dashboardDidThaw = Notification.Name("v2rayM.dashboardDidThaw")
    static let dashboardWillFreeze = Notification.Name("v2rayM.dashboardWillFreeze")
}
