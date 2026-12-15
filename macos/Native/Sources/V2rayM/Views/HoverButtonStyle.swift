import SwiftUI
import AppKit

/// One hover treatment for app buttons, including sheets; disabled controls stay inert.
struct HoverButtonStyle: ButtonStyle {
    enum Emphasis {
        case standard, primary, warning, destructive
        var surfaceColor: NSColor {
            switch self {
            case .standard: return InterfacePalette.panel
            case .primary: return InterfacePalette.primarySurface
            case .warning: return InterfacePalette.warningSurface
            case .destructive: return InterfacePalette.destructiveSurface
            }
        }
        var labelColor: Color? {
            switch self {
            case .standard: return nil
            case .primary: return DashboardTheme.accent
            case .warning: return DashboardTheme.warning
            case .destructive: return DashboardTheme.error
            }
        }
    }
    static let horizontalPadding: CGFloat = 7
    static let verticalPadding: CGFloat = 2
    var plain = false
    var emphasis: Emphasis = .standard
    func makeBody(configuration: Configuration) -> some View {
        HoverLabel(configuration: configuration, plain: plain, emphasis: emphasis)
    }
    private struct HoverLabel: View {
        let configuration: ButtonStyleConfiguration
        let plain: Bool
        let emphasis: Emphasis
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduced
        @State private var hovering = false
        var body: some View {
            Group {
                if !enabled && !plain {
                    configuration.label.foregroundStyle(DashboardTheme.muted)
                } else if enabled, let color = emphasis.labelColor {
                    configuration.label.foregroundStyle(color)
                } else {
                    configuration.label
                }
            }
                .padding(.horizontal, plain ? 0 : HoverButtonStyle.horizontalPadding)
                .padding(.vertical, plain ? 0 : HoverButtonStyle.verticalPadding)
                .background {
                    if !plain {
                        RealitySurface(style: .init(shape: .panel(5),
                            color: enabled ? emphasis.surfaceColor : InterfacePalette.panel,
                            depth: 3, level: 75,
                            highlighted: enabled && (hovering || configuration.isPressed), enabled: enabled))
                    }
                }
                .brightness(enabled && hovering ? 0.13 : 0)
                .opacity(!enabled ? 0.68 : configuration.isPressed ? 0.65 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 && enabled }
                .onChange(of: enabled) { _, on in if !on { hovering = false } }
                .animation(reduced ? nil : .easeOut(duration: 0.12), value: hovering)
        }
    }
}
