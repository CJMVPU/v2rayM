import SwiftUI
import V2rayMKit

enum DashboardTheme {
    static let background = Color(nsColor: InterfacePalette.background)
    static let panel = Color(nsColor: InterfacePalette.panel)
    static let well = Color(nsColor: InterfacePalette.well)
    static let raised = Color(nsColor: InterfacePalette.raised)
    static let cardEdge = Color(nsColor: InterfacePalette.cardEdge)
    static let line = Color(nsColor: InterfacePalette.edge)
    static let graphite = Color(nsColor: InterfacePalette.graphite)
    static let selectedPanel = Color(nsColor: InterfacePalette.selectedPanel)
    static let text = Color(nsColor: InterfacePalette.text)
    static let muted = Color(nsColor: InterfacePalette.secondary)
    static let accent = Color(nsColor: InterfacePalette.accent)
    static let proxyUpload = Color(.sRGB, red: 0.48, green: 0.70, blue: 0.77)
    static let proxyDownload = Color(.sRGB, red: 0.66, green: 0.60, blue: 0.75)
    static let directUpload = Color(.sRGB, red: 0.59, green: 0.72, blue: 0.63)
    static let directDownload = Color(.sRGB, red: 0.77, green: 0.67, blue: 0.51)
    static let warning = Color(nsColor: InterfacePalette.directDownload)
    static let error = Color(nsColor: InterfacePalette.error)
}
