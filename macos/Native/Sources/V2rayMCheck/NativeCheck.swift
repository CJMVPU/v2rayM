import Foundation
import Darwin
import V2rayMKit

/// This development executable is not shipped in the .app. It exercises the same native
/// controller/client as SwiftUI using a disposable data directory and loopback-only fixtures.
@main struct NativeCheck {
    static func main() async {
        do { try await run() }
        catch { FileHandle.standardError.write(Data(("Native check failed: " + error.localizedDescription + "\n").utf8)); exit(1) }
    }

    static func run() async throws {
        let args = CommandLine.arguments
        if args.count == 5 && args[1] == "--serve-embedded-fixture", let descriptor = Int32(args[4]), descriptor >= 0 {
            let core = try EmbeddedXray(bundle: URL(fileURLWithPath: args[2]))
            let directory = URL(fileURLWithPath: args[3], isDirectory: true)
            let tunnel = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            while let action = readLine() {
                switch action {
                case "proxy", "tun":
                    let file = directory.appendingPathComponent(action + ".json")
                    let config = try JSONDecoder().decode(SettingsValue.self, from: Data(contentsOf: file))
                    do { try await core.start(config: config, assets: directory, tunnel: action == "tun" ? tunnel : nil) }
                    catch let failure as ClientFailure {
                        if let detail = failure.detail { FileHandle.standardError.write(Data((detail + "\n").utf8)) }
                        throw failure
                    }
                case "stop": try await core.stop()
                default: throw ClientFailure("fixture_command_invalid")
                }
                let version = core.version.components(separatedBy: .newlines).first ?? ""
                let response: SettingsValue = .object(["action": .string(action), "pid": .number(Double(getpid())), "version": .string(version)])
                FileHandle.standardOutput.write(try JSONEncoder().encode(response) + Data([10]))
            }
            try await core.stop()
            return
        }
        if args.count == 7 && args[1] == "--check-geo-fixture",
           let server = Int(args[4]), let proxy = Int(args[5]), let peer = Int(args[6]) {
            try await checkGeoFixture(bundle: URL(fileURLWithPath: args[2]), data: URL(fileURLWithPath: args[3]),
                                      serverPort: server, proxyPort: proxy, peerPort: peer)
            return
        }
        if args.count == 6 && args[1] == "--check-custom-fixture", let target = Int(args[4]), let inbound = Int(args[5]) {
            try await checkCustomFixture(bundle: URL(fileURLWithPath: args[2]), data: URL(fileURLWithPath: args[3]), target: target, inbound: inbound)
            return
        }
        if args.count == 4 && args[1] == "--serve-group-edit-fixture" {
            try await serveGroupEditFixture(bundle: URL(fileURLWithPath: args[2]), data: URL(fileURLWithPath: args[3]))
            return
        }
        if args.count == 5 && args[1] == "--serve-host-fixture" {
            try await serveHostFixture(data: URL(fileURLWithPath: args[2]), node: args[3],
                                       bundle: URL(fileURLWithPath: args[4]))
            return
        }
        if args.count == 4 && args[1] == "--export-fixture" {
            let store = NativeConfigurationStore(dataDirectory: URL(fileURLWithPath: args[2]))
            let documents = try await store.exportProfiles(.object(["profileIds": .array([.string(args[3])]),
                "includeInnerUri": .bool(true), "includeClientConfig": .bool(true)]), metricsPort: 59280)
            FileHandle.standardOutput.write(try JSONEncoder().encode(documents))
            return
        }
        if args.count == 4 && ["--generate-client", "--generate-tun-client"].contains(args[1]) {
            let store = NativeConfigurationStore(dataDirectory: URL(fileURLWithPath: args[2], isDirectory: true))
            let config = try await store.generateXrayConfiguration(nodeID: args[3], metricsPort: nil,
                tunnelInterface: args[1] == "--generate-tun-client" ? "utun9999" : nil)
            FileHandle.standardOutput.write(try JSONEncoder().encode(config))
            return
        }
        guard args.count == 6, let fixturePort = Int(args[3]),
              let proxyPort = Int(args[4]), let socksPort = Int(args[5]) else {
            fatalError("V2rayMCheck <app> <temporary-data> <http-fixture-port> <proxy-port> <socks-fixture-port>")
        }
        let bundle = URL(fileURLWithPath: args[1]), data = URL(fileURLWithPath: args[2])
        try await checkLifecycle(bundle: bundle, data: data, fixturePort: fixturePort, proxyPort: proxyPort, socksPort: socksPort)
    }

    static func require(_ condition: Bool, _ label: String) throws {
        guard condition else { throw ClientFailure("check_failed", label) }
        print("PASS: \(label)")
    }
}
extension NativeCheck {
    static func fixtureInbound(port: Int) -> SettingsValue {
        .object(["localPort": .number(Double(port)), "secondLocalPortEnabled": .bool(false),
                 "udpEnabled": .bool(true), "sniffingEnabled": .bool(false), "destOverride": .array([.string("http"), .string("tls")]),
                 "routeOnly": .bool(false), "allowLANConn": .bool(false), "newPort4LAN": .bool(false)])
    }
}
