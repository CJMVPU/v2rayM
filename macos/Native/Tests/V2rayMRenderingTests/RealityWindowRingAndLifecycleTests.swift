import XCTest
import AppKit
import SwiftUI
import RealityKit
@testable import V2rayM
@testable import V2rayMKit

extension RealityWindowTests {
    func testRingRetargetsFromDisplayedLengthAndSettlesWhenMotionStops() throws {
        let scene = RealityWindowScene(), id = UUID()
        let stage = RealityStageView(owner: scene)
        defer { stage.stop() }
        let frame = CGRect(x: 0, y: 0, width: 260, height: 260)
        func set(_ value: Double, animated: Bool = true) {
            scene.update(id, frame: frame, visible: frame, style: .init(shape: .ring(value), animatesRing: animated))
        }
        set(0)
        let entity = try XCTUnwrap(scene.root.findEntity(named: "surface-" + id.uuidString) as? ModelEntity)
        let mesh = try XCTUnwrap(entity.model?.mesh.lowLevelMesh)
        set(1)
        scene.advanceMotion(by: 0.6)
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity / 2)
        set(0)
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity / 2)
        scene.advanceMotion(by: 0.6)
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity / 4)
        set(1, animated: false)
        scene.advanceMotion(by: 1)
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity)
        XCTAssertEqual(scene.meshBuilds, 1)
    }

    func testRingFreezesAtDisplayedFractionOnSuspendAndGlidesToCurrentOnResume() throws {
        let scene = RealityWindowScene(), id = UUID()
        let stage = RealityStageView(owner: scene)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = stage
        defer { stage.stop(); window.close() }
        scene.resize(stage.bounds.size)
        let frame = CGRect(x: 20, y: 20, width: 260, height: 260)
        func set(_ value: Double, paused: Bool = false) {
            scene.update(id, frame: frame, visible: frame,
                         style: .init(shape: .ring(value), animatesRing: true, pausesRing: paused))
        }
        set(0)
        let entity = try XCTUnwrap(scene.root.findEntity(named: "surface-" + id.uuidString) as? ModelEntity)
        let mesh = try XCTUnwrap(entity.model?.mesh.lowLevelMesh)
        set(1)
        scene.advanceMotion(by: 0.6)
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity / 2)

        // Background / Stage Manager tuck stops animation right at 0.5 instead of snapping to 1.0.
        stage.suspend()
        XCTAssertNil(scene.rings[id])
        XCTAssertEqual(scene.ringDisplayedFractions[id] ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity / 2)

        // Updates arriving while paused keep the frozen visual angle.
        set(0.8, paused: true)
        XCTAssertNil(scene.rings[id])
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity / 2)

        // Foreground return wakes the stage first, then smoothly glides from 0.5 -> 0.8.
        stage.resume()
        set(0.8, paused: false)
        XCTAssertEqual(scene.rings[id]?.from ?? -1, 0.5, accuracy: 0.001)
        XCTAssertEqual(scene.rings[id]?.to ?? -1, 0.8, accuracy: 0.001)
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity / 2)
        scene.advanceMotion(by: 0.6)
        XCTAssertEqual(scene.rings[id]?.fraction ?? -1, 0.65, accuracy: 0.01)
        scene.advanceMotion(by: 0.6)
        XCTAssertNil(scene.rings[id])
        XCTAssertEqual(scene.ringDisplayedFractions[id] ?? -1, 0.8, accuracy: 0.001)
        XCTAssertEqual(mesh.parts.first?.indexCount,
                       Int((0.8 * Double(RealityRingMesh.segments)).rounded()) * 8 * 6)
    }

    func testLongBackgroundFirstFrameDeltaDoesNotSnapRingsOrNumberFaces() throws {
        let scene = RealityWindowScene(), ringID = UUID(), cardID = UUID()
        let stage = RealityStageView(owner: scene)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 300),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = stage
        defer { stage.stop(); window.close() }
        scene.resize(stage.bounds.size)
        let frame = CGRect(x: 20, y: 20, width: 260, height: 260)
        scene.update(ringID, frame: frame, visible: frame, style: .init(shape: .ring(0.2), animatesRing: true))
        scene.advanceMotion(by: 1.2)
        scene.update(cardID, frame: frame, visible: frame, style: .init(shape: .dashboard(.card), depth: 10))
        let numberView = NumericLayerView(frame: CGRect(x: 0, y: 0, width: 120, height: 32))
        numberView.configure(scene, parent: cardID, local: CGRect(x: 20, y: 20, width: 120, height: 32))
        numberView.update("00:01:05", size: 24, color: .white, animate: true)

        stage.suspend()
        numberView.freeze()
        scene.update(ringID, frame: frame, visible: frame, style: .init(shape: .ring(0.9), animatesRing: true, pausesRing: true))
        stage.resume()
        numberView.thaw()
        scene.update(ringID, frame: frame, visible: frame, style: .init(shape: .ring(0.9), animatesRing: true, pausesRing: false))
        numberView.update("02:15:57", size: 24, color: .white, animate: true)

        // Simulate RealityKit reporting a huge deltaTime on the first frame after long background.
        scene.advanceLiveMotion(by: 3600)
        XCTAssertNotNil(scene.rings[ringID], "A huge wake delta must not snap ring transitions in one frame")
        XCTAssertLessThan(scene.rings[ringID]?.fraction ?? 1, 0.25)
        XCTAssertFalse(scene.numberFaces.isEmpty, "A huge wake delta must not snap numeric transitions in one frame")
        numberView.stop()
    }

    func testRingRoundedCapsSeedBeadAndTrackAnchorTick() throws {
        let scene = RealityWindowScene(), trackID = UUID(), ringID = UUID()
        let stage = RealityStageView(owner: scene)
        defer { stage.stop() }
        let frame = CGRect(x: 0, y: 0, width: 260, height: 260)
        scene.update(trackID, frame: frame, visible: frame, style: .init(shape: .ringTrack, depth: 5, level: 16))
        let track = try XCTUnwrap(scene.root.findEntity(named: "surface-" + trackID.uuidString))
        XCTAssertNotNil(track.findEntity(named: "ring-track-anchor"), "Track should display 6 o'clock micro anchor tick")

        // Running with zero traffic shows the resting 6 o'clock seed bead without an end cap.
        scene.update(ringID, frame: frame, visible: frame,
                     style: .init(shape: .ring(0), color: .green, animatesRing: false, ringActive: true))
        let ring = try XCTUnwrap(scene.root.findEntity(named: "surface-" + ringID.uuidString))
        let startCap = try XCTUnwrap(ring.findEntity(named: "ring-start-cap"))
        let endCap = try XCTUnwrap(ring.findEntity(named: "ring-end-cap"))
        let glow = try XCTUnwrap(ring.findEntity(named: "ring-leading-glow"))
        XCTAssertTrue(startCap.isEnabled)
        XCTAssertFalse(endCap.isEnabled)
        XCTAssertTrue(glow.isEnabled)

        // Stopped proxy hides all ring caps and glow.
        scene.update(ringID, frame: frame, visible: frame,
                     style: .init(shape: .ring(0), color: .green, animatesRing: false, ringActive: false))
        XCTAssertFalse(startCap.isEnabled)
        XCTAssertFalse(endCap.isEnabled)
        XCTAssertFalse(glow.isEnabled)

        // Half circle places start cap at 6 o'clock (-radius) and end cap at 12 o'clock (+radius).
        scene.update(ringID, frame: frame, visible: frame,
                     style: .init(shape: .ring(0.5), color: .green, animatesRing: false, ringActive: true))
        let (radius, _) = RealityRingMesh.metrics(for: frame.size)
        XCTAssertTrue(startCap.isEnabled)
        XCTAssertTrue(endCap.isEnabled)
        XCTAssertTrue(glow.isEnabled)
        XCTAssertEqual(startCap.position.y, -radius, accuracy: 0.0001)
        XCTAssertEqual(endCap.position.y, radius, accuracy: 0.0001)
        XCTAssertEqual(endCap.position.x, 0, accuracy: 0.0001)
    }

    func testReturnPreparesTwoTexturedCubeFacesAndKeepsTitleStill() async throws {
        let model = AppModel(dataDirectory: FileManager.default.temporaryDirectory)
        model.ready = true
        let content = ContentView().environmentObject(model)
            .environment(\.dashboardVisibilityOverride, true)
            .environment(\.pageTurnReduceMotionOverride, false)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: CGRect(x: 80, y: 80, width: 860, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        defer { window.close() }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func button(_ page: Page) -> NSButton? {
            views(host).compactMap { $0 as? NSButton }.first { $0.identifier?.rawValue == page.rawValue }
        }
        func select(_ page: Page) throws {
            let control = try XCTUnwrap(button(page))
            control.sendAction(control.action, to: control.target)
        }
        try await Task.sleep(for: .milliseconds(350))
        try select(.logs)
        let deadline = ContinuousClock.now + .seconds(5)
        let pageFace = try XCTUnwrap(views(host).compactMap { $0 as? PageFaceView }.first)
        while (pageFace.page != .logs || button(.home)?.isEnabled != true), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(pageFace.page, .logs)
        XCTAssertEqual(button(.home)?.isEnabled, true)
        let stage = try XCTUnwrap(views(host).compactMap { $0 as? RealityStageView }.first)
        let anchors = views(host).compactMap { $0 as? RealitySurfaceAnchor }
        let title = try XCTUnwrap(anchors.first { $0.style.shape == .dashboard(.titleBar) && $0.style.level == 50 })
        let titleX = title.convert(title.bounds, to: stage).midX
        try select(.home)
        var sawSourceCover = false, sawCube = false
        let animationDeadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < animationDeadline {
            if let overlay = views(host).compactMap({ $0 as? PageCubeOverlay }).first,
               let cube = overlay.layer?.sublayers?.first as? CATransformLayer {
                let faces = cube.sublayers ?? []
                if faces.count == 1 && faces[0].contents != nil { sawSourceCover = true }
                if cube.animation(forKey: "pageTurn") != nil {
                    XCTAssertEqual(faces.count, 2)
                    XCTAssertTrue(faces.allSatisfy { $0.contents != nil && $0.bounds == overlay.bounds })
                    XCTAssertEqual(stage.owner.nativePage?.page, .home)
                    sawCube = true
                }
            } else if sawCube { break }
            XCTAssertEqual(title.convert(title.bounds, to: stage).midX, titleX, accuracy: 0.01)
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(sawSourceCover)
        XCTAssertTrue(sawCube)
        XCTAssertEqual(pageFace.page, .home)
        XCTAssertNotNil(button(.logs))
    }

    func testRingUpdatesOnlyItsVisibleIndexRange() throws {
        let scene = RealityWindowScene(), id = UUID()
        let frame = CGRect(x: 0, y: 0, width: 280, height: 280)
        func set(_ fraction: Double) { scene.update(id, frame: frame, visible: frame, style: .init(shape: .ring(fraction))) }
        set(0)
        let entity = try XCTUnwrap(scene.root.findEntity(named: "surface-" + id.uuidString) as? ModelEntity)
        let mesh = try XCTUnwrap(entity.model?.mesh.lowLevelMesh)
        XCTAssertEqual(mesh.parts.first?.indexCount, 0)
        mesh.withUnsafeBytes(bufferIndex: 0) { bytes in
            let stride = mesh.descriptor.vertexLayouts[0].bufferStride
            let start = bytes.loadUnaligned(as: SIMD3<Float>.self)
            let quarter = bytes.loadUnaligned(fromByteOffset: mesh.vertexCapacity / 4 * stride, as: SIMD3<Float>.self)
            XCTAssertEqual(start.x, 0, accuracy: 0.00001)
            XCTAssertLessThan(start.y, 0, "Start at six o'clock")
            XCTAssertLessThan(quarter.x, 0, "Reach nine o'clock after a quarter turn")
            XCTAssertEqual(quarter.y, 0, accuracy: 0.00001)
        }
        for percent in 1...100 { set(Double(percent)/100) }
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity)
        set(0.5)
        XCTAssertEqual(mesh.parts.first?.indexCount, mesh.indexCapacity/2)
        set(0)
        XCTAssertEqual(mesh.parts.first?.indexCount, 0, "The original buffer must reflect the final range")
        XCTAssertEqual(scene.meshBuilds, 1)
    }

    func testRingTracksShareGeometryButAnimatedRangesAreIndependent() throws {
        let scene = RealityWindowScene()
        let frame = CGRect(x: 0, y: 0, width: 280, height: 280)
        func mesh(_ shape: RealityShape) throws -> MeshResource {
            let id = UUID()
            scene.update(id, frame: frame, visible: frame, style: .init(shape: shape))
            let entity = scene.root.findEntity(named: "surface-" + id.uuidString) as? ModelEntity
            return try XCTUnwrap(entity?.model?.mesh)
        }
        let track = try mesh(.ringTrack)
        XCTAssertTrue(try mesh(.ringTrack) === track)
        let arc = try mesh(.ring(1))
        let otherArc = try mesh(.ring(1))
        RealityRingMesh.reveal(0, on: arc)
        for resource in [track, otherArc] {
            let buffer = try XCTUnwrap(resource.lowLevelMesh)
            XCTAssertEqual(buffer.parts.first?.indexCount, buffer.indexCapacity)
        }
    }

    func testBundledControlsHaveDepthAndProgressKeepsOneFill() throws {
        for asset in ControlAsset.allCases {
            let mesh = try asset.mesh()
            XCTAssertGreaterThan(mesh.bounds.extents.z, 0, asset.rawValue)
        }
        let scene = RealityWindowScene(), id = UUID()
        let frame = CGRect(x: 0, y: 0, width: 200, height: 6)
        for value in [0.0, 0.25, 1, 0] {
            scene.update(id, frame: frame, visible: frame, style: .init(shape: .well(3), progress: value))
            let fill = try XCTUnwrap(scene.root.findEntity(named: ControlAsset.progressFill.rawValue) as? ModelEntity)
            XCTAssertEqual(fill.isEnabled, value > 0)
            if value > 0 {
                let leftCap = try XCTUnwrap(fill.findEntity(named: "left-cap") as? ModelEntity)
                let body = try XCTUnwrap(fill.findEntity(named: "body") as? ModelEntity)
                let rightCap = try XCTUnwrap(fill.findEntity(named: "right-cap") as? ModelEntity)
                XCTAssertEqual(leftCap.scale.x, leftCap.scale.y, accuracy: 0.00001)
                XCTAssertEqual(rightCap.scale.x, rightCap.scale.y, accuracy: 0.00001)
                let totalSpan = leftCap.scale.x + body.scale.y + rightCap.scale.x
                XCTAssertEqual(totalSpan, Float(value) * 0.197, accuracy: 0.00001)
            }
        }
        XCTAssertEqual(scene.meshBuilds, 1)
    }

    func testProgressTrackMotionGlidesSmoothlyAndRetiresClock() throws {
        let scene = RealityWindowScene(), id = UUID()
        let stage = RealityStageView(owner: scene)
        scene.attach(stage)
        defer { scene.detach(stage) }
        let frame = CGRect(x: 0, y: 0, width: 400, height: 6)
        scene.update(id, frame: frame, visible: frame, style: .init(shape: .well(3), progress: 0, progressAnimated: true))
        XCTAssertTrue(scene.progressTracks.isEmpty)
        scene.update(id, frame: frame, visible: frame, style: .init(shape: .well(3), progress: 0.6, progressAnimated: true))
        XCTAssertNotNil(scene.progressTracks[id])
        scene.advanceMotion(by: 1.0 / 60.0)
        let first = try XCTUnwrap(scene.progressDisplayed[id])
        XCTAssertGreaterThan(first, 0)
        XCTAssertLessThan(first, 0.6)
        for _ in 0..<180 { scene.advanceMotion(by: 1.0 / 60.0) }
        XCTAssertNil(scene.progressTracks[id])
        XCTAssertEqual(scene.progressDisplayed[id] ?? 0, 0.6, accuracy: 0.001)
        scene.update(id, frame: frame, visible: frame, style: .init(shape: .well(3), progress: 0, progressIndeterminate: true, progressAnimated: true))
        XCTAssertEqual(scene.progressTracks[id]?.indeterminate, true)
        scene.advanceMotion(by: 0.1)
        XCTAssertGreaterThan(scene.progressTracks[id]?.phase ?? 0, 0)
        scene.update(id, frame: frame, visible: frame, style: .init(shape: .well(3), progress: 0, progressIndeterminate: true, progressAnimated: false))
        XCTAssertNil(scene.progressTracks[id])
    }

    func testMeshesReuseGeometryAcrossHoverAndRotationAndRetire() throws {
        let scene = RealityWindowScene()
        scene.resize(CGSize(width: 860, height: 600))
        let id = UUID(), rect = CGRect(x: 12, y: 40, width: 260, height: 150)
        var style = RealitySurfaceStyle()
        scene.update(id, frame: rect, visible: rect, style: style)
        XCTAssertEqual(scene.meshBuilds, 1)
        for i in 0..<180 {
            style.angle = Double(i); style.highlighted = i % 2 == 0
            scene.update(id, frame: rect, visible: rect, style: style)
        }
        XCTAssertEqual(scene.meshBuilds, 1, "Animation must transform an existing entity, not rebuild a mesh")
        XCTAssertEqual(scene.entityCount, 1)
        scene.remove(id)
        XCTAssertEqual(scene.entityCount, 0)
    }

    func testShapesStayWithinTheirNativeLayoutBounds() throws {
        for shape in [RealityShape.panel(14), .panel(100), .disc] {
            let polygon = RealityGeometry.outline(shape: shape, size: CGSize(width: 50, height: 20))
            XCTAssertFalse(polygon.isEmpty)
            for point in polygon {
                XCTAssertLessThanOrEqual(abs(point.x), 0.02501)
                XCTAssertLessThanOrEqual(abs(point.y), 0.01001)
                XCTAssertTrue(point.x.isFinite && point.y.isFinite)
            }
        }
        for fraction in [Double.nan, -Double.infinity, -1, 0, 0.5, 1, 2] {
            _ = try RealityGeometry.mesh(shape: .ring(fraction), size: CGSize(width: 100, height: 100), depth: 5)
        }
    }

    func testWholeWindowOfflineRenderingAndLifecycle() async throws {
        guard let output = ProcessInfo.processInfo.environment["V2RAYM_REALITY_RENDER_DIRECTORY"] else {
            throw XCTSkip("Set V2RAYM_REALITY_RENDER_DIRECTORY for GPU window acceptance")
        }
        AppFont.register()
        let folder = URL(fileURLWithPath: output)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = FileManager.default.temporaryDirectory.appendingPathComponent("v2raym-reality-fixture-" + UUID().uuidString)
        let model = AppModel(dataDirectory: data)
        defer { try? FileManager.default.removeItem(at: data) }
        model.ready = true
        model.routes = try JSONDecoder().decode([RoutingProfile].self, from: Data("""
        [{"id":"allow","remarks":"白名单","isActive":true},
         {"id":"deny","remarks":"黑名单","isActive":false},
         {"id":"all","remarks":"全局代理","isActive":false}]
        """.utf8))
        model.profiles = try JSONDecoder().decode([Profile].self, from: Data("""
        [{"indexId":"fixture","remarks":"测试节点","city":"洛杉矶","protocol":"vless","address":"example.invalid","port":443,
        "network":"xhttp","streamSecurity":"tls","coreType":"Xray","delay":42,"isCurrent":true,"totalUp":1024,"totalDown":2048,"canTest":true}]
        """.utf8))
        let now = Date(), formatter = ISO8601DateFormatter()
        model.systemProxyEnabled = true
        model.lastStatusRefresh = now
        for i in 0...60 {
            let date = now.addingTimeInterval(Double(i-60)*5)
            let payload: [String: Any] = ["coreRunning": true, "xrayAvailable": true, "runtimeState": "running",
                "runningProfileId": "fixture", "coreStartedAt": formatter.string(from: now.addingTimeInterval(-360)),
                "trafficEnabled": true, "statisticsEnabled": true, "installedXrayVersion": "26.11.9",
                "traffic": ["proxyUp": Double(20+i%13)*60, "proxyDown": Double(800+i%19*100)*60,
                    "directUp": Double(100+i%17*20)*60, "directDown": Double(400+i%23*50)*60,
                    "sampleSeconds": 60, "sampledAt": formatter.string(from: date)]]
            let state = try JSONDecoder().decode(RuntimeStatus.self, from: JSONSerialization.data(withJSONObject: payload))
            model.telemetry.record(state, now: date); model.status = state
        }
        let entries = (1...7).map { i in LogEntry(timestamp: formatter.string(from: now), source: "core",
            message: "from tcp:127.0.0.1:1234 accepted tcp:192.0.2.\(i):443 [socks >> \(i > 4 ? "direct" : "proxy")]", sequence: Int64(i)) }
        model.dashboard.update(state: try XCTUnwrap(model.status), recent: RecentConnection.recent(entries, previous: [], since: .distantPast))
        model.logState.entries = entries
        let window = NSWindow(contentRect: CGRect(x: 100, y: 100, width: 860, height: 600), styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden; window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: .darkAqua)
        defer { window.close() }
        for page in Page.allCases {
            func content(bottomInset: CGFloat) -> some View {
                ContentView(initialPage: page).environmentObject(model)
                    .environment(\.dashboardVisibilityOverride, true)
                    .font(AppFont.body).buttonStyle(HoverButtonStyle()).environment(\.colorScheme, .dark)
                    .padding(.bottom, bottomInset)
                    .background(WindowTracker { _ in })
            }
            let host = NSHostingView(rootView: content(bottomInset: 0))
            window.contentView = host
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] { window.standardWindowButton(kind)?.isHidden = true }
            window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            try await Task.sleep(for: .milliseconds(1500))
            host.layoutSubtreeIfNeeded()
            func stage(_ view: NSView) -> RealityStageView? {
                if let found = view as? RealityStageView { return found }
                return view.subviews.compactMap(stage).first
            }
            let renderer = try XCTUnwrap(stage(host))
            let projectedOrigin = try XCTUnwrap(renderer.renderer.project(.zero))
            XCTAssertEqual(projectedOrigin.x, renderer.bounds.midX, accuracy: 0.1)
            XCTAssertEqual(projectedOrigin.y, renderer.bounds.midY, accuracy: 0.1)
            XCTAssertGreaterThan(renderer.owner.entityCount, 5, "Every page must share the window's RealityKit scene")
            XCTAssertNil(renderer.hitTest(.zero), "The renderer must not intercept native controls")
            let path = folder.appendingPathComponent(page.id + ".png")
            let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            capture.arguments = ["-x", "-l", String(window.windowNumber), path.path]
            try runWindowCapture(capture)
            if page == .settings {
                func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }
                func settingsScroll() -> NSScrollView? {
                    descendants(host).compactMap { $0 as? SettingsWheelScroll.Anchor }
                        .compactMap { $0.enclosingScrollView }.first { ($0.documentView?.bounds.height ?? 0) > 400 }
                }
                let overview = try XCTUnwrap(settingsScroll())
                let overviewHeight = try XCTUnwrap(overview.documentView).bounds.height
                XCTAssertLessThanOrEqual(overviewHeight, overview.contentView.bounds.height + 1,
                                         "Both footer cards should fit in the standard window")
                // Keep the full-size snapshot above. Exercise wheel motion and
                // RealityKit clipping in a deliberately shorter viewport.
                host.rootView = content(bottomInset: 96)
                host.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(150))
                let scroll = try XCTUnwrap(settingsScroll())
                let document = try XCTUnwrap(scroll.documentView)
                let maxY = document.bounds.height - scroll.contentView.bounds.height
                XCTAssertGreaterThan(maxY, 30)
                let wheelAnchor = try XCTUnwrap(descendants(document).compactMap { $0 as? SettingsWheelScroll.Anchor }.first { $0.enclosingScrollView === scroll })
                let nativeWheel = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .line,
                    wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))
                let wheelEvent = try XCTUnwrap(NSEvent(cgEvent: nativeWheel))
                let location = scroll.convert(CGPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
                let origin = scroll.contentView.bounds.minY
                XCTAssertTrue(wheelAnchor.consume(wheelEvent, at: location))
                XCTAssertEqual(scroll.contentView.bounds.minY, origin)
                try await Task.sleep(for: .milliseconds(210))
                XCTAssertEqual(scroll.contentView.bounds.minY, min(maxY, origin + 3 * scroll.verticalLineScroll), accuracy: 1)
                let precise = try XCTUnwrap(CGEvent(scrollWheelEvent2Source: nil, units: .pixel,
                    wheelCount: 1, wheel1: -3, wheel2: 0, wheel3: 0))
                precise.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                XCTAssertFalse(wheelAnchor.consume(try XCTUnwrap(NSEvent(cgEvent: precise)), at: location))
                for (index, offset) in [min(90, maxY), maxY, 0].enumerated() {
                    scroll.contentView.scroll(to: CGPoint(x: 0, y: offset))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    try await Task.sleep(for: .milliseconds(100))
                    for anchor in descendants(document).compactMap({ $0 as? RealitySurfaceAnchor }) {
                        var rect = anchor.convert(anchor.bounds, to: renderer)
                            .intersection(anchor.convert(anchor.visibleRect, to: renderer)).intersection(renderer.bounds)
                        if let viewportID = anchor.style.viewportID {
                            let viewport = try XCTUnwrap(descendants(host).compactMap { $0 as? RealityViewportAnchor }.first { $0.id == viewportID })
                            let visible = viewport.convert(viewport.bounds, to: renderer).intersection(renderer.bounds)
                            XCTAssertGreaterThanOrEqual(visible.minY, TitleBarGeometry.topMargin + TitleBarGeometry.height, "Settings must stay below the title bar")
                            rect = rect.intersection(visible)
                        }
                        let existing = renderer.owner.root.findEntity(named: "surface-" + anchor.surfaceID.uuidString)
                        if rect.isEmpty || !anchor.style.visible {
                            XCTAssertFalse(existing?.isEnabled ?? false, "Offscreen settings must not paint over navigation")
                            continue
                        }
                        guard anchor.style.parentID == nil else { continue }
                        let entity = try XCTUnwrap(existing)
                        let fullFrame = anchor.convert(anchor.bounds, to: renderer)
                        let usesClip = RealityViewportClip.supported && anchor.style.viewportID != nil
                        let expected = RealityWindowScene.position(usesClip ? fullFrame : rect, viewport: renderer.bounds.size, level: anchor.style.level)
                        #if compiler(>=6.4)
                        if #available(macOS 27, *), usesClip, rect != fullFrame {
                            let clipping = try XCTUnwrap(entity.components[ClippingComponent.self])
                            XCTAssertEqual(clipping.bounds.max.y, Float(fullFrame.midY-rect.minY)/1000, accuracy: 0.00001)
                            XCTAssertEqual(clipping.bounds.min.y, Float(fullFrame.midY-rect.maxY)/1000, accuracy: 0.00001)
                        }
                        #endif
                        XCTAssertEqual(entity.position.x, expected.x, accuracy: 0.00001)
                        XCTAssertEqual(entity.position.y, expected.y, accuracy: 0.00001, "Card background must follow native text at scroll offset \(offset)")
                    }
                    let capture = Process(); capture.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                    capture.arguments = ["-x", "-l", String(window.windowNumber), folder.appendingPathComponent("settings-scroll-\(index).png").path]
                    try runWindowCapture(capture)
                }
            }
            let before = renderer.owner.entityCount
            renderer.suspend(); renderer.resume()
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertFalse(renderer.suspended)
            XCTAssertNotNil(renderer.renderer.superview, "A stale snapshot must not remove a resumed render view")
            XCTAssertEqual(renderer.owner.entityCount, before)
        }
    }

    func testHomeDashboardSharesSingleWindowVisibilityObserverThroughPageTurnHost() async throws {
        let model = AppModel(dataDirectory: FileManager.default.temporaryDirectory)
        model.ready = true
        let host = NSHostingView(rootView: ContentView().environmentObject(model))
        let window = NSWindow(contentRect: CGRect(x: 60, y: 60, width: 860, height: 600),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(200))
        func watchers(_ view: NSView) -> [DashboardVisibilityObserver.Watcher] {
            ([view as? DashboardVisibilityObserver.Watcher].compactMap { $0 }) + view.subviews.flatMap(watchers)
        }
        XCTAssertEqual(watchers(host).count, 1,
                       "PageTurnHost must forward windowVisibility so HomeDashboard shares RealityWindow's single visibility observer")
    }

    func testWindowControlHoverUsesUnifiedClockWithoutPollutingMaterialCache() throws {
        let scene = RealityWindowScene()
        let stage = RealityStageView(owner: scene)
        defer { stage.stop() }
        scene.resize(CGSize(width: 200, height: 100))
        let discID = UUID(), markID = UUID()
        let discFrame = CGRect(x: 10, y: 10, width: 16, height: 16)
        let markFrame = CGRect(x: 14, y: 14, width: 7, height: 7)
        scene.update(discID, frame: discFrame, visible: discFrame,
                     style: .init(shape: .disc, color: NSColor(DashboardTheme.graphite), depth: 4, level: 90, enabled: true))
        scene.update(markID, frame: markFrame, visible: markFrame,
                     style: .init(shape: .glyph(.close), color: NSColor(white: 0.09, alpha: 1), depth: 0.8, level: 93, visible: false))
        let initialCacheCount = scene.materialCacheCount
        let markEntity = try XCTUnwrap(scene.root.findEntity(named: "surface-" + markID.uuidString))
        XCTAssertFalse(markEntity.isEnabled)

        scene.setControlHover(discID, markID: markID, highlight: NSColor(DashboardTheme.error),
                              target: 1, enabled: true, animated: true)
        XCTAssertNotNil(scene.controlHovers[discID])
        // Mid-transition steps must not insert intermediate blended colors into surfaceMaterials.
        for _ in 0..<10 {
            scene.advanceMotion(by: 0.02)
            XCTAssertEqual(scene.materialCacheCount, initialCacheCount,
                           "Intermediate hover blend materials must not pollute the shared cache")
            XCTAssertTrue(markEntity.isEnabled)
        }
        // Finish the transition; only the steady-state endpoint enters the cache.
        for _ in 0..<10 { scene.advanceMotion(by: 0.02) }
        XCTAssertNil(scene.controlHovers[discID])
        XCTAssertLessThanOrEqual(scene.materialCacheCount, initialCacheCount + 2)
        XCTAssertTrue(markEntity.isEnabled)

        // Synchronizing anchors while hovered must preserve mark visibility.
        scene.update(markID, frame: markFrame, visible: markFrame,
                     style: .init(shape: .glyph(.close), color: NSColor(white: 0.09, alpha: 1), depth: 0.8, level: 93, visible: false))
        XCTAssertTrue(markEntity.isEnabled)

        // Hover off returns to resting state and hides the mark.
        scene.setControlHover(discID, markID: markID, highlight: NSColor(DashboardTheme.error),
                              target: 0, enabled: true, animated: true)
        scene.cancelNavigationAnimations()
        XCTAssertNil(scene.controlHovers[discID])
        XCTAssertFalse(markEntity.isEnabled)
    }
}
