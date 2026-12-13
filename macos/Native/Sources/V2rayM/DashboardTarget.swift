import SwiftUI

enum PageLayout {
    static let gap: CGFloat = 8
}

private struct OpenDashboardPage: EnvironmentKey {
    static let defaultValue: @MainActor @Sendable (Page) -> Void = { _ in }
}

extension EnvironmentValues {
    @Entry var dashboardNavigationLocked = false
    var openDashboardPage: @MainActor @Sendable (Page) -> Void {
        get { self[OpenDashboardPage.self] }
        set { self[OpenDashboardPage.self] = newValue }
    }
}

/// Invisible native target over existing dashboard artwork. Keyboard and
/// accessibility activations originate at the center of the same artwork.
struct DashboardTarget: View {
    let page: Page
    var circular = false
    @Environment(\.openDashboardPage) private var open
    @Environment(\.isEnabled) private var enabled
    @Environment(\.dashboardNavigationLocked) private var locked
    var body: some View {
        NavigationButton(label: page.rawValue, enabled: enabled && !locked, circular: circular) { _ in open(page) }
    }
}
