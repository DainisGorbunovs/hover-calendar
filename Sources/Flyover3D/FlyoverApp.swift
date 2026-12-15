import AppKit
import Metal
import SwiftUI

@main
struct Flyover3DApp {
    static func main() {
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--render-preview") {
            let outDir = (idx + 1 < args.count) ? args[idx + 1] : "/tmp/flyover-preview"
            runHeadlessPreview(outDir: outDir)
            return
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = FlyoverAppDelegate()
        app.delegate = delegate
        app.run()
    }

    static func runHeadlessPreview(outDir: String) {
        let outURL = URL(fileURLWithPath: outDir)
        try? FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        guard let device = MTLCreateSystemDefaultDevice(),
              let renderer = FlyoverMetalRenderer(device: device) else {
            fputs("error: failed to initialize Metal device/renderer\n", stderr)
            exit(1)
        }

        MainActor.assumeIsolated {
            let store = FlyoverStore()

            // 1) Vauxhall / Nine Elms (h=0 + h=1 London Skyscrapers)
            let vauxhall = FlyoverPreset.curated[0]
            store.loadBlockingForPreview(preset: vauxhall)
            renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
            let vSpan = store.elevationSpanMeters
            renderer.minUpMeters = vSpan.0
            renderer.maxUpMeters = vSpan.1
            renderer.snapCamera(
                yawDeg: vauxhall.initialYawDeg,
                pitchDeg: vauxhall.initialPitchDeg,
                distance: vauxhall.initialDistance,
                target: vauxhall.initialTargetHeight > 0 ? SIMD3<Float>(0, 0, vauxhall.initialTargetHeight) : .zero
            )

            let modes: [(FlyoverRenderMode, String)] = [
                (.photogrammetry, "vauxhall-3d.png"),
                (.xrayOctree, "vauxhall-4d-xray.png"),
                (.wireframe, "vauxhall-wireframe.png"),
            ]
            for (mode, file) in modes {
                renderer.renderMode = mode
                let dst = outURL.appendingPathComponent(file)
                do {
                    try renderer.renderPreviewPNG(width: 1440, height: 900, to: dst)
                    print("wrote \(dst.path) (\(store.loadedTiles.count) tiles, \(store.totalTriangles) tris)")
                } catch {
                    fputs("error writing \(file): \(error)\n", stderr)
                    exit(1)
                }
            }

            // 2) Midtown Manhattan (Empire State Building h=0 + h=1)
            if let nyc = FlyoverPreset.curated.first(where: { $0.id == "manhattan" }) {
                store.loadBlockingForPreview(preset: nyc)
                renderer.uploadTilesIfNeeded(store.loadedTiles, revision: store.sceneRevision)
                let nSpan = store.elevationSpanMeters
                renderer.minUpMeters = nSpan.0
                renderer.maxUpMeters = nSpan.1
                renderer.snapCamera(
                    yawDeg: nyc.initialYawDeg,
                    pitchDeg: nyc.initialPitchDeg,
                    distance: nyc.initialDistance,
                    target: SIMD3<Float>(0, 0, nyc.initialTargetHeight)
                )
                renderer.renderMode = .photogrammetry
                let dst = outURL.appendingPathComponent("manhattan-3d.png")
                do {
                    try renderer.renderPreviewPNG(width: 1440, height: 900, to: dst)
                    print("wrote \(dst.path) (\(store.loadedTiles.count) tiles, \(store.totalTriangles) tris)")
                } catch {
                    fputs("error writing manhattan-3d.png: \(error)\n", stderr)
                    exit(1)
                }
            }
        }
    }
}

final class FlyoverAppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var store: FlyoverStore?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let store = FlyoverStore()
        self.store = store

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Flyover 3D"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.14, alpha: 1.0)
        window.contentView = NSHostingView(rootView: FlyoverContentView(store: store))
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        self.window = window

        // Load Vauxhall / Nine Elms (h=0 + h=1 London skyscrapers) immediately on startup
        store.selectPreset(FlyoverPreset.curated[0])
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
