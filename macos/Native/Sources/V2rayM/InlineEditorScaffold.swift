import SwiftUI

/// Shared in-window editor layout for settings sub-panes, node editing and import.
/// Keeps a single header/footer rhythm and one macOS alert style for unsaved edits.
struct InlineEditorScaffold<Content: View, FooterActions: View>: View {
    let backTitle: String
    var backHelp: String? = nil
    let title: String
    var subtitle: String = ""
    let dirty: Bool
    let working: Bool
    let statusText: String
    let statusIsError: Bool
    var discardTitle: String = "放弃未保存的修改？"
    var discardConfirmTitle: String = "放弃修改"
    @Binding var confirmingDiscard: Bool
    let onBack: () -> Void
    let onConfirmDiscard: () -> Void
    @ViewBuilder let content: Content
    @ViewBuilder let footerActions: FooterActions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button(action: onBack) {
                    RealityLabel(title: backTitle, asset: .back)
                }
                .disabled(working)
                .help(backHelp ?? backTitle)
                Divider().frame(height: 20)
                if subtitle.isEmpty {
                    Text(title).font(AppFont.title)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(AppFont.title)
                        Text(subtitle).font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                            .lineLimit(1)
                    }
                }
                Spacer()
                Text(dirty ? "未保存" : "").font(AppFont.caption).foregroundStyle(DashboardTheme.warning)
                    .frame(width: 56)
            }
            Divider()
            content
            Divider()
            HStack {
                Text(statusText).font(AppFont.caption)
                    .foregroundStyle(statusIsError ? DashboardTheme.warning : DashboardTheme.muted)
                    .lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                InlineActivityIndicator(active: working)
                footerActions
            }.frame(height: 32)
        }
        .padding(16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .font(AppFont.body).buttonStyle(HoverButtonStyle())
        .alert(discardTitle, isPresented: $confirmingDiscard) {
            Button("继续编辑", role: .cancel) {}
            Button(discardConfirmTitle, role: .destructive, action: onConfirmDiscard)
        }
    }
}
