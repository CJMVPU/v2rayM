import AppKit
import Combine
import V2rayMKit

@MainActor final class StatusBarController: NSObject, NSMenuDelegate {
    private let item: NSStatusItem
    private let model: () -> AppModel?
    private let show: () -> Void
    private weak var observedModel: AppModel?
    private var subscriptions: [AnyCancellable] = []
    private var refreshQueued = false
    private var stalenessTask: Task<Void, Never>?
    private var scheduledStalenessRefresh: Date?
    private var lastMode: MenuBarMode?
    private var lastLabel: String?

    init(model: @escaping () -> AppModel?, show: @escaping () -> Void) {
        self.model = model; self.show = show
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()
        item.autosaveName = "v2rayM.MenuBar"
        item.isVisible = true
        if let button = item.button {
            button.image = MenuBarIcon.image(for: .inactive)
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "v2rayM"
            button.setAccessibilityLabel("v2rayM")
            button.setAccessibilityIdentifier("v2rayM.statusItem")
        }
        let menu = NSMenu(title: "v2rayM"); menu.delegate = self; menu.autoenablesItems = false
        menu.font = NSFont(name: AppFont.postScriptName, size: 13) ?? .menuFont(ofSize: 13)
        item.menu = menu
        bindModelIfNeeded()
        refreshAppearance()
    }
    deinit { stalenessTask?.cancel() }

    func bindModelIfNeeded() {
        guard let current = model(), observedModel !== current else { return }
        observedModel = current
        subscriptions.removeAll()
        for publisher in [current.objectWillChange, current.telemetry.objectWillChange] {
            subscriptions.append(publisher.sink { [weak self] _ in
                self?.scheduleRefresh()
            })
        }
        refreshAppearance()
    }

    private func scheduleRefresh() {
        guard !refreshQueued else { return }
        refreshQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshQueued = false
            self.refreshAppearance()
        }
    }

    private func scheduleStalenessCheck(for current: AppModel, state: DashboardStatus, now: Date) {
        guard current.ready, let lastRefresh = current.lastStatusRefresh, state != .stale, state != .offline else {
            stalenessTask?.cancel()
            stalenessTask = nil
            scheduledStalenessRefresh = nil
            return
        }
        if scheduledStalenessRefresh == lastRefresh && stalenessTask != nil { return }
        stalenessTask?.cancel()
        stalenessTask = nil
        let remaining = 8.05 - now.timeIntervalSince(lastRefresh)
        guard remaining > 0 else {
            scheduledStalenessRefresh = nil
            return
        }
        scheduledStalenessRefresh = lastRefresh
        stalenessTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
            self?.stalenessTask = nil
            self?.scheduledStalenessRefresh = nil
            self?.refreshAppearance()
        }
    }

    private func refreshAppearance() {
        bindModelIfNeeded()
        guard let current = model() else { return }
        let now = Date()
        let state = current.displayStatus(at: now)
        let mode = MenuBarMode(state)
        if mode != lastMode {
            item.button?.image = MenuBarIcon.image(for: mode)
            lastMode = mode
        }
        let label = "v2rayM · " + (mode == .attention ? state.title : mode.label)
        if label != lastLabel {
            item.button?.toolTip = label
            item.button?.setAccessibilityLabel(label)
            lastLabel = label
        }
        scheduleStalenessCheck(for: current, state: state, now: now)
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        refreshAppearance()
        menu.removeAllItems()
        let current = model()
        let stateTitle = current.map { $0.displayStatus(at: Date()).title } ?? "离线"
        let profileName = current?.status?.runningProfileName
            ?? current?.status?.currentProfileName
            ?? current?.profiles.first(where: \.isCurrent)?.remarks
        let summaryTitle: String
        if let profileName, !profileName.isEmpty {
            summaryTitle = "\(stateTitle) · \(profileName)"
        } else {
            summaryTitle = stateTitle
        }
        let summary = NSMenuItem(title: summaryTitle, action: nil, keyEquivalent: "")
        summary.isEnabled = false
        menu.addItem(summary)
        menu.addItem(.separator())
        let open = NSMenuItem(title: "显示主页", action: #selector(showWindow), keyEquivalent: "")
        open.target = self; menu.addItem(open)
        menu.addItem(.separator())
        let system = NSMenuItem(title: "系统代理", action: #selector(toggleSystemProxy), keyEquivalent: "")
        system.target = self
        system.state = systemRequested(current) ? .on : .off
        system.isEnabled = current?.canToggle(.system) == true
        menu.addItem(system)
        let tun = NSMenuItem(title: "TUN", action: #selector(toggleTunMode), keyEquivalent: "")
        tun.target = self
        tun.state = current?.desiredMode == .tun ? .on : .off
        tun.isEnabled = current?.canToggle(.tun) == true && current?.tun != nil
        menu.addItem(tun)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "退出", action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self; menu.addItem(quit)
    }
    private func systemRequested(_ current: AppModel?) -> Bool {
        current?.desiredMode == .system
    }
    @objc private func toggleSystemProxy() {
        guard let current = model(), current.canToggle(.system) else { return }
        current.toggleProxy(!systemRequested(current))
        refreshAppearance()
    }
    @objc private func toggleTunMode() {
        guard let current = model(), current.canToggle(.tun), current.tun != nil else { return }
        current.toggleTun(current.desiredMode != .tun)
        refreshAppearance()
    }
    @objc private func showWindow() { show() }
    @objc private func quitApp() { NSApp.terminate(nil) }
}
