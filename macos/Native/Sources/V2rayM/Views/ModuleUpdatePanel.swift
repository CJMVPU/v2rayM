import SwiftUI
import V2rayMKit

struct ModuleUpdatePanel: View {
    @EnvironmentObject var model: AppModel
    var body: some View { ModuleUpdateContent(observation: model.moduleObservation) }
}

@MainActor final class ModuleObservation: ObservableObject {
    @Published var progress: ModuleUpdateProgress?
    @Published var error: String?
}

private struct ModuleUpdateContent: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var observation: ModuleObservation
    @State private var showingError = false
    var body: some View {
        SettingsCard(title: "模块更新", fillHeight: true, headerAction: {
            HStack(spacing: 6) {
                if let error = observation.error {
                    Text(error).font(AppFont.caption).foregroundStyle(DashboardTheme.warning)
                        .lineLimit(1).truncationMode(.tail).help(error)
                    Button("详情") { showingError = true }
                        .font(AppFont.caption)
                        .popover(isPresented: $showingError) { UpdateDetails(text: error) }
                } else {
                    Text("内置引擎").font(AppFont.caption).foregroundStyle(DashboardTheme.muted)
                }
            }.frame(height: 22)
        }) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    RealityLabel(title: "Xray 内核", asset: .package, color: DashboardTheme.directUpload)
                        .font(AppFont.body)
                    Spacer(minLength: 6)
                    Text(model.status?.installedXrayVersion ?? "—")
                        .font(AppFont.caption)
                        .foregroundStyle(DashboardTheme.text)
                        .lineLimit(1).truncationMode(.middle)
                    Text("随 App")
                        .font(AppFont.caption)
                        .foregroundStyle(DashboardTheme.muted)
                        .lineLimit(1)
                }.frame(height: 22)
                Rectangle().fill(DashboardTheme.line.opacity(0.45)).frame(height: 0.5)
                ModuleUpdateRow(progress: observation.progress,
                    queued: model.moduleUpdateActive,
                    disabled: !model.canMutate,
                    update: { model.updateGeoFiles() },
                    proxied: { model.updateGeoFiles(useProxy: true) },
                    direct: { model.updateGeoFiles(useProxy: false) })
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }
}

/// Every update phase occupies the same row and the same columns. Only the
/// reserved progress slot changes its drawing, never the surrounding layout.
struct ModuleUpdateRow: View {
    let progress: ModuleUpdateProgress?
    let queued: Bool
    let disabled: Bool
    let update: () -> Void
    var proxied: (() -> Void)? = nil
    var direct: (() -> Void)? = nil
    @State private var showingDetails = false
    private var active: Bool { progress.map { !$0.isComplete } ?? false }
    private var detail: String? { progress?.detail.flatMap { $0.isEmpty ? nil : $0 } }
    private var phaseColor: Color {
        if progress?.isComplete == true {
            return progress?.success == true ? DashboardTheme.directUpload : DashboardTheme.warning
        }
        return active || queued ? DashboardTheme.text : DashboardTheme.muted
    }
    private var trackTint: Color {
        progress?.isComplete == true && progress?.success == true ? DashboardTheme.directUpload : DashboardTheme.accent
    }
    private var percentageText: String {
        guard active, progress?.phase == "downloading", let fraction = progress?.downloadFraction else { return "" }
        return "\(Int((min(1, max(0, fraction)) * 100).rounded(.down)))%"
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                RealityLabel(title: "分流规则数据", asset: .globe, color: DashboardTheme.muted)
                    .font(AppFont.body)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Button { showingDetails = true } label: {
                    Text("详情").frame(width: 32)
                }
                .font(AppFont.caption)
                .disabled(detail == nil)
                .help(detail == nil ? "当前没有可查看的更新详情" : "查看更新详情")
                .popover(isPresented: $showingDetails) { UpdateDetails(text: detail ?? "") }
                Button(action: update) {
                    Text("更新数据").frame(width: 62)
                }
                .font(AppFont.caption)
                .buttonStyle(HoverButtonStyle(emphasis: disabled ? .standard : .primary))
                .contextMenu {
                    if let proxied { Button("仅本次经代理更新", action: proxied).disabled(disabled) }
                    if let direct { Button("仅本次直连更新", action: direct).disabled(disabled) }
                }
                .disabled(disabled)
            }.frame(height: 24)
            HStack(spacing: 6) {
                Text(progress?.phaseLabel ?? (queued ? "等待更新" : "尚未检查"))
                    .foregroundStyle(phaseColor)
                    .lineLimit(1)
                    .help(detail ?? progress?.phaseLabel ?? "")
                if let version = progress?.version, !version.isEmpty {
                    Text("· " + version)
                        .foregroundStyle(DashboardTheme.muted)
                        .lineLimit(1).truncationMode(.middle)
                        .help(version)
                }
                Spacer(minLength: 0)
                Text(percentageText)
                    .foregroundStyle(DashboardTheme.accent)
                    .monospacedDigit()
                    .frame(width: 36, alignment: .trailing)
            }
            .font(AppFont.caption)
            .frame(height: 16)
            RealityProgressTrack(
                fraction: active
                    ? (progress?.phase == "downloading" ? progress?.downloadFraction : nil)
                    : (progress?.success == true ? 1 : 0),
                tint: trackTint
            )
        }
    }
}

private struct UpdateDetails: View {
    let text: String
    var body: some View {
        ScrollView(showsIndicators: false) {
            Text(text).font(AppFont.body).foregroundStyle(DashboardTheme.text)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                .background(SettingsWheelScroll())
        }
        .scrollIndicators(.never)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(DashboardTheme.panel)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(DashboardTheme.line.opacity(0.6), lineWidth: 0.5)
                )
        )
        .padding(3)
        .background(DashboardTheme.background)
        .environment(\.colorScheme, .dark)
        .frame(width: 390, height: 180)
    }
}
