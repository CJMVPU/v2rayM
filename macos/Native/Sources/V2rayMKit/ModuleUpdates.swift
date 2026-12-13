import Foundation

import V2rayMDomain
import V2rayMApplication

public typealias RuntimeUpdateActivity = V2rayMDomain.RuntimeUpdateActivity
public typealias NativeModuleUpdateRuntime = V2rayMApplication.NativeModuleUpdateRuntime
public typealias NativeModuleUpdateService = V2rayMApplication.NativeModuleUpdateService

public struct ModuleUpdateProgress: Equatable, Sendable {
    public var phase: String
    public var isComplete = false
    public var success = false
    public var version: String?
    public var detail: String?
    public var downloadedBytes: Int64?
    public var totalBytes: Int64?
    public var completedFiles: Int?
    public var totalFiles: Int?
    public var downloadFraction: Double? {
        let current = totalBytes.flatMap { total in
            total > 0 ? downloadedBytes.map { min(1, max(0, Double($0) / Double(total))) } : nil
        }
        guard let totalFiles, totalFiles > 0, let completedFiles else { return current }
        guard current != nil || completedFiles > 0 else { return nil }
        return min(1, (Double(max(0, completedFiles)) + (current ?? 0)) / Double(totalFiles))
    }
    public var phaseLabel: String {
        if isComplete { return success ? "已完成" : "更新失败" }
        switch phase {
        case "queued", "waiting": return "等待更新"
        case "checking": return "检查版本"
        case "waiting-to-apply": return "等待应用规则"
        case "downloading":
            guard let completedFiles, let totalFiles, totalFiles > 0 else { return "下载中" }
            if completedFiles >= totalFiles { return "下载完成" }
            let file = "下载 \(max(0, completedFiles) + 1)/\(totalFiles)"
            guard totalBytes.map({ $0 <= 0 }) ?? true, let downloadedBytes else { return file }
            return file + " · " + ByteCountFormatter.string(fromByteCount: max(0, downloadedBytes), countStyle: .file)
        case "verifying": return "校验分流规则数据"
        case "stopping-core": return "停止旧内核"
        case "restarting-core": return "启动新内核"
        case "rolling-back": return "恢复旧版本"
        default: return "处理中"
        }
    }
}
