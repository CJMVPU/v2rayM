import SwiftUI

/// One hover treatment for app buttons, including sheets; disabled controls stay inert.
struct HoverButtonStyle: ButtonStyle {
    static let horizontalPadding: CGFloat = 7
    static let verticalPadding: CGFloat = 2
    var plain = false
    func makeBody(configuration: Configuration) -> some View {
        HoverLabel(configuration: configuration, plain: plain)
    }
    private struct HoverLabel: View {
        let configuration: ButtonStyleConfiguration
        let plain: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduced
        @State private var hovering = false
        var body: some View {
            configuration.label
                .padding(.horizontal, plain ? 0 : HoverButtonStyle.horizontalPadding)
                .padding(.vertical, plain ? 0 : HoverButtonStyle.verticalPadding)
                .background {
                    if !plain {
                        RealitySurface(style: .init(shape: .panel(5), depth: 3, level: 75,
                            highlighted: enabled && (hovering || configuration.isPressed), enabled: enabled))
                    }
                }
                .brightness(enabled && hovering ? 0.13 : 0)
                .opacity(!enabled ? 0.72 : configuration.isPressed ? 0.65 : 1)
                .contentShape(Rectangle())
                .onHover { hovering = $0 }
                .animation(reduced ? nil : .easeOut(duration: 0.12), value: hovering)
        }
    }
}
