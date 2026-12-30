import AppKit
import Foundation
import V2rayMKit

public enum LogKind: Equatable, Sendable {
    case error, warning, lifecycle, debug, info, normal
    public static func classify(_ entry: LogEntry) -> Self {
        let source = entry.source.lowercased()
        let message = entry.message.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Match level tokens, not words in hostnames, URLs or ordinary payloads.
        func level(_ names: [String]) -> Bool {
            names.contains { name in
                source == name || source.hasSuffix("." + name) || source.hasSuffix("/" + name)
                || message.range(of: "[" + name + "]", options: .literal) != nil
                || message.hasPrefix(name + ":") || message.hasPrefix(name + " ")
            }
        }
        if level(["error", "fatal", "panic", "critical"]) { return .error }
        if level(["warning", "warn"]) { return .warning }
        let event = message.split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""
        if ["core.startfailed", "core.stopfailed", "core.binarymissing", "core.portinuse", "core.unsupported"].contains(event) { return .error }
        if ["core.notrunning", "core.runtimebusy", "core.tunnotsupported"].contains(event) { return .warning }
        let lifecycle = ["core.start", "core.stop", "core.restart", "core.started", "core.stopped", "core.restarted"]
        if lifecycle.contains(source) || lifecycle.contains(event) { return .lifecycle }
        if level(["debug", "trace"]) { return .debug }
        if level(["info", "information"]) { return .info }
        return .normal
    }
    private static let lightError = NSColor(srgbRed: 0.72, green: 0.10, blue: 0.14, alpha: 1)
    private static let lightWarning = NSColor(srgbRed: 0.49, green: 0.28, blue: 0, alpha: 1)
    private static let lightLifecycle = NSColor(srgbRed: 0.04, green: 0.40, blue: 0.25, alpha: 1)
    private static let lightDebug = NSColor(srgbRed: 0.43, green: 0.32, blue: 0.56, alpha: 1)
    private static let lightInfo = NSColor(srgbRed: 0.08, green: 0.35, blue: 0.62, alpha: 1)
    private static let lightNormal = NSColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1)

    private static let adaptiveColors: [LogKind: NSColor] = [
        .error: adaptive("error", light: lightError, dark: InterfacePalette.error),
        .warning: adaptive("warning", light: lightWarning, dark: InterfacePalette.directDownload),
        .lifecycle: adaptive("lifecycle", light: lightLifecycle, dark: InterfacePalette.directUpload),
        .debug: adaptive("debug", light: lightDebug, dark: InterfacePalette.proxyDownload),
        .info: adaptive("info", light: lightInfo, dark: InterfacePalette.proxyUpload),
        .normal: adaptive("normal", light: lightNormal, dark: InterfacePalette.text),
    ]

    public func resolvedColor(dark: Bool) -> NSColor {
        switch self {
        case .error: return dark ? InterfacePalette.error : Self.lightError
        case .warning: return dark ? InterfacePalette.directDownload : Self.lightWarning
        case .lifecycle: return dark ? InterfacePalette.directUpload : Self.lightLifecycle
        case .debug: return dark ? InterfacePalette.proxyDownload : Self.lightDebug
        case .info: return dark ? InterfacePalette.proxyUpload : Self.lightInfo
        case .normal: return dark ? InterfacePalette.text : Self.lightNormal
        }
    }

    public var color: NSColor { Self.adaptiveColors[self] ?? Self.lightNormal }

    private static func adaptive(_ name: String, light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: NSColor.Name("v2rayM.log." + name)) { appearance in
            if appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua { return dark }
            return light
        }
    }
}
