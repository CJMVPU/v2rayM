import SwiftUI
import V2rayMKit

struct ImportPane: View {
    @EnvironmentObject private var model: AppModel
    let navigationRequest: Int
    var parentExitRequest = 0
    let navigate: () -> Void
    let close: () -> Void
    let save: (String) async throws -> Void
    @StateObject private var draft = ImportDraft()
    private func requestClose(_ target: EditorDestination) {
        if draft.requestClose(target) { finishReturn() }
    }
    private func finishReturn() { (draft.exit.destination == .page ? navigate : close)() }
    private var hasInput: Bool { !draft.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        InlineEditorScaffold(
            backTitle: "返回", backHelp: "返回节点列表",
            title: "导入节点",
            dirty: hasInput, working: draft.saving,
            statusText: draft.error ?? (draft.saving ? "正在导入…" : ""),
            statusIsError: draft.error != nil,
            discardTitle: "放弃尚未导入的内容？", discardConfirmTitle: "放弃内容",
            confirmingDiscard: $draft.exit.confirming,
            onBack: { requestClose(.parent) },
            onConfirmDiscard: finishReturn
        ) {
            VStack(alignment: .leading, spacing: 10) {
                Text("粘贴分享链接或兼容的配置内容，可一次导入多个节点。").foregroundStyle(DashboardTheme.muted)
                TextEditor(text: $draft.content).font(AppFont.body).scrollIndicators(.never).scrollContentBackground(.hidden)
                    .padding(10).frame(maxHeight: .infinity)
                    .modifier(RealityEditorSurface())
                    .accessibilityLabel("节点分享链接或配置").disabled(draft.saving)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } footerActions: {
            Button("取消") { requestClose(.parent) }.keyboardShortcut(.cancelAction).disabled(draft.saving)
            Button("导入") { Task { if await draft.submit(save) { close() } } }
                .buttonStyle(HoverButtonStyle(emphasis: .primary))
                .keyboardShortcut(.defaultAction)
                .disabled(!hasInput || draft.saving || !model.canMutate)
        }
        .onChange(of: navigationRequest) { requestClose(.page) }
        .onChange(of: parentExitRequest) { requestClose(.parent) }
    }
}

@MainActor final class ImportDraft: ObservableObject {
    @Published var content = ""
    @Published private(set) var saving = false
    @Published private(set) var error: String?
    @Published var exit = EditorExit(EditorDestination.parent)

    func requestClose(_ target: EditorDestination) -> Bool {
        exit.request(target, dirty: !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, blocked: saving)
    }
    func submit(_ save: (String) async throws -> Void) async -> Bool {
        guard !saving else { return false }
        saving = true; error = nil
        defer { saving = false }
        do { try await save(content); return true }
        catch { self.error = error.localizedDescription; return false }
    }
}
