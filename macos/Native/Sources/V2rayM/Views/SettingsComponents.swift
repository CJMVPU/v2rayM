import SwiftUI

/// Shared presentation only; settings persistence stays in AppModel's command path.
struct SettingsCard<Content: View, HeaderAction: View>: View {
    let title: String
    let symbol: ControlAsset?
    let symbolColor: Color
    let subtitle: String
    let fillHeight: Bool
    let headerAction: HeaderAction
    let content: Content

    init(title: String, symbol: ControlAsset? = nil, symbolColor: Color = DashboardTheme.muted,
         subtitle: String = "", fillHeight: Bool = false,
         @ViewBuilder headerAction: () -> HeaderAction = { EmptyView() }, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.symbolColor = symbolColor
        self.subtitle = subtitle
        self.fillHeight = fillHeight
        self.headerAction = headerAction()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Group {
                        if let symbol { RealityLabel(title: title, asset: symbol, color: symbolColor) }
                        else { Text(title) }
                    }.font(AppFont.size(13)).foregroundStyle(DashboardTheme.text).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    headerAction
                }
                if !subtitle.isEmpty { Text(subtitle).font(AppFont.caption).foregroundStyle(DashboardTheme.muted) }
            }
            content
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .frame(maxWidth: .infinity, maxHeight: fillHeight ? .infinity : nil, alignment: .topLeading)
        .realityCard()
    }
}

struct SettingsFormSection<Content: View>: View {
    let title: String
    var subtitle: String = ""
    @ViewBuilder var content: Content

    var body: some View {
        SettingsCard(title: title, subtitle: subtitle) { content }
    }
}

struct SettingsFieldRow<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        HStack(spacing: 12) {
            Text(title).frame(width: 180, alignment: .leading)
                .foregroundStyle(enabled ? DashboardTheme.text : DashboardTheme.muted.opacity(0.6))
            content
        }.frame(minHeight: 26)
    }
}

struct SettingsToggleRow: View {
    let title: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        HStack {
            Text(title)
                .foregroundStyle(enabled ? DashboardTheme.text : DashboardTheme.muted.opacity(0.6))
            Spacer(minLength: 12)
            Toggle(title, isOn: $isOn)
                .labelsHidden().toggleStyle(RealityToggleStyle(showsLabel: false)).controlSize(.small)
        }.frame(minHeight: 24)
    }
}

struct SettingsMultilineField: View {
    let title: String
    @Binding var text: String
    @Environment(\.isEnabled) private var enabled
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).foregroundStyle(enabled ? DashboardTheme.muted : DashboardTheme.muted.opacity(0.55))
            TextEditor(text: $text).font(AppFont.caption).scrollIndicators(.never)
                .scrollContentBackground(.hidden).padding(6).frame(height: 96)
                .modifier(RealityEditorSurface())
                .accessibilityLabel(title)
        }
    }
}

/// A busy indicator must not take width from adjacent status text when it starts.
struct InlineActivityIndicator: View {
    let active: Bool
    var body: some View {
        Color.clear.frame(width: 16, height: 16).overlay {
            if active { RealityBusyIndicator() }
        }.accessibilityHidden(!active)
    }
}
