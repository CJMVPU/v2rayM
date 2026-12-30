import Foundation
import TunShared

/// The active pointer changes only after both DAT files pass Xray validation and the
/// replacement session starts. A crash while downloading or testing leaves the old pointer intact.
struct NativeGeoAssets {
    let dataDirectory: URL
    let bundled: URL
    var root: URL { dataDirectory.appendingPathComponent("native-geo", isDirectory: true) }
    private var marker: URL { root.appendingPathComponent("current") }
    static let names = ["geoip", "geosite"]

    func active() throws -> URL {
        if FileManager.default.fileExists(atPath: marker.path) {
            let id = try String(contentsOf: marker, encoding: .utf8)
            guard UUID(uuidString: id)?.uuidString == id else { throw ClientFailure("geo_store_invalid") }
            let dir = root.appendingPathComponent(id)
            guard Self.hasFiles(dir) else { throw ClientFailure("geo_store_invalid") }
            return dir
        }
        let legacy = dataDirectory.appendingPathComponent("bin")
        return Self.hasFiles(legacy) ? legacy : bundled
    }

    private static func hasFiles(_ directory: URL) -> Bool {
        names.allSatisfy { name in
            let props = try? directory.appendingPathComponent(name + ".dat").resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            return props?.isRegularFile == true && props?.isSymbolicLink != true && (props?.fileSize ?? 0) > 0
        }
    }

    func newGeneration() throws -> URL {
        let dir = root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }

    func commit(_ dir: URL) throws {
        guard dir.deletingLastPathComponent().standardizedFileURL.path == root.standardizedFileURL.path,
              UUID(uuidString: dir.lastPathComponent)?.uuidString == dir.lastPathComponent, Self.hasFiles(dir) else {
            throw ClientFailure("geo_store_invalid")
        }
        try Data(dir.lastPathComponent.utf8).write(to: marker, options: .atomic)
    }

    func currentGeneration() throws -> String? {
        guard FileManager.default.fileExists(atPath: marker.path) else { return nil }
        return try active().lastPathComponent
    }

    func matchesActive(_ candidate: URL) throws -> Bool {
        let current = try active()
        return Self.names.allSatisfy { name in
            let file = name + ".dat"
            return FileManager.default.contentsEqual(atPath: candidate.appendingPathComponent(file).path,
                andPath: current.appendingPathComponent(file).resolvingSymlinksInPath().path)
        }
    }

    static func restoreGeneration(_ generation: String?, in data: URL) throws {
        let store = NativeGeoAssets(dataDirectory: data, bundled: data)
        if let generation {
            guard UUID(uuidString: generation)?.uuidString == generation else { throw ClientFailure("geo_store_invalid") }
            try store.commit(store.root.appendingPathComponent(generation))
        } else if FileManager.default.fileExists(atPath: store.marker.path) {
            try FileManager.default.removeItem(at: store.marker)
        }
    }

    func cleanUnused() throws {
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        let keep = try active().standardizedFileURL.path
        for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            where UUID(uuidString: url.lastPathComponent)?.uuidString == url.lastPathComponent && url.standardizedFileURL.path != keep {
            try FileManager.default.removeItem(at: url)
        }
    }

    static func download(to dir: URL, source: String, proxyEndpoints: ProxyEndpoints?,
                         idleTimeout: TimeInterval = 30, fileTimeout: TimeInterval = 600,
                         progress: @escaping @Sendable (Int, Int64, Int64?) async -> Void) async throws {
        let pattern = source.isEmpty ? "https://github.com/Loyalsoldier/v2ray-rules-dat/releases/latest/download/{0}.dat" : source
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = idleTimeout
        config.timeoutIntervalForResource = fileTimeout
        config.connectionProxyDictionary = SystemProxyController.connectionProxyDictionary(proxyEndpoints)
        for (i, name) in names.enumerated() {
            try Task.checkCancellation()
            guard let url = URL(string: pattern.replacingOccurrences(of: "{0}", with: name)),
                  ["https", "http"].contains(url.scheme?.lowercased()), url.host != nil else { throw ClientFailure("geo_source_invalid") }
            await progress(i, 0, nil)
            let fileName = name + ".dat"
            let failed: @Sendable (String) -> ClientFailure = { reason in
                ClientFailure("geo_download_failed", "\(fileName)\(reason)")
            }
            let transfer = ChunkedHTTPDownload(
                destination: .atomicFile(dir.appendingPathComponent(fileName)),
                policy: .init(
                    maximumBytes: Int64(HelperContract.resourceBytes),
                    allowRedirects: true,
                    requireNonEmpty: true,
                    httpStatusError: { status in
                        failed(status.map { " 下载失败（HTTP \($0)）。" } ?? " 的下载响应无效。")
                    },
                    tooLargeError: { failed(" 超过单个规则文件的大小上限。") },
                    ioError: { failed(" 无法写入规则文件。") },
                    emptyError: { failed(" 下载内容为空。") },
                    networkError: { error in
                        let code = (error as NSError).code
                        return failed(code == NSURLErrorTimedOut ? " 下载超时。" : " 网络下载失败（错误码 \(code)）。")
                    }
                ),
                progress: { received, total in await progress(i, received, total) }
            )
            _ = try await transfer.run(request: URLRequest(url: url), configuration: config)
            await progress(i + 1, 0, nil)
        }
    }
}
