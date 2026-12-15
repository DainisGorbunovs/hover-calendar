import AppKit
import MetalKit
import SwiftUI

struct LookAroundMetalView: NSViewRepresentable {
    @ObservedObject var store: LookAroundStore

    func makeNSView(context: Context) -> InteractiveLookAroundMTKView {
        let view = InteractiveLookAroundMTKView(renderer: store.renderer)
        view.store = store
        store.attach(mtkView: view)
        return view
    }

    func updateNSView(_ nsView: InteractiveLookAroundMTKView, context: Context) {
        nsView.store = store
        // Only sync discrete state changes (slots/split/debug) without interrupting live 120fps drag!
        nsView.syncDiscreteStateFromStore()
    }
}

final class InteractiveLookAroundMTKView: MTKView {
    weak var store: LookAroundStore?
    private let renderer: LookAroundPanoramaRenderer
    private var trackingArea: NSTrackingArea?

    private var dragStartPoint: NSPoint = .zero
    private var lastDragPoint: NSPoint = .zero
    private var totalDragDistance: CGFloat = 0
    private var isPointerDown = false
    private var isDragging = false

    // Sliding 60ms velocity window so inertia is butter-smooth and never spikes/jumps.
    private struct DragSample {
        let time: CFTimeInterval
        let dHeading: Double
        let dPitch: Double
    }
    private var dragSamples: [DragSample] = []

    init(renderer: LookAroundPanoramaRenderer) {
        self.renderer = renderer
        super.init(frame: .zero, device: renderer.device)
        colorPixelFormat = .bgra8Unorm_srgb
        clearColor = MTLClearColor(red: 0.05, green: 0.07, blue: 0.10, alpha: 1.0)
        framebufferOnly = true
        autoResizeDrawable = false
        enableSetNeedsDisplay = false
        isPaused = true
        preferredFramesPerSecond = 120
        delegate = renderer
        allowedTouchTypes = [.indirect]
        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.presentsWithTransaction = false
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
        syncDrawableSize()
        requestImmediateRedraw()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncDrawableSize()
        requestImmediateRedraw()
    }

    /// Force an immediate pixel-exact Metal frame whenever the split pane or window resizes so
    /// the framebuffer is never stretched across a wider/narrower frame.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        syncDrawableSize()
        requestImmediateRedraw()
    }

    override func layout() {
        super.layout()
        syncDrawableSize()
        requestImmediateRedraw()
    }

    private func syncDrawableSize() {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        let target = CGSize(
            width: max(round(bounds.width * scale), 1),
            height: max(round(bounds.height * scale), 1)
        )
        if drawableSize != target {
            drawableSize = target
        }
    }

    func syncDiscreteStateFromStore() {
        guard let store else { return }
        // While the user is actively dragging, renderer.camera is the live 120fps source of truth.
        if !isDragging && !store.isCoasting {
            renderer.camera = store.camera
        }
        renderer.primarySlot = store.primarySlot
        renderer.secondarySlot = store.secondarySlot
        renderer.splitCompare = store.splitCompareEnabled && store.comparisonStop != nil
        renderer.splitPosition = Float(store.splitPosition)
        renderer.debugSeams = store.debugSeams
        renderer.showDepthMesh = store.showDepthMesh
        renderer.updateDepthMesh(store.activeMesh)
        if renderer.splitCompare {
            renderer.walkHoverTarget = nil
        }
        requestImmediateRedraw()
    }

    func requestImmediateRedraw() {
        if isPaused {
            draw()
        }
    }

    func startAnimating() {
        if isPaused {
            isPaused = false
        }
    }

    // MARK: - Live Road-Surface Hover Raycasting (Zero SwiftUI Rebuild Overhead)

    private func normalizedCursorPoint(from event: NSEvent) -> CGPoint? {
        let pt = convert(event.locationInWindow, from: nil)
        guard bounds.contains(pt), bounds.width > 0, bounds.height > 0 else { return nil }
        let x = pt.x - bounds.minX
        let y = isFlipped ? (bounds.maxY - pt.y) : (pt.y - bounds.minY)
        return CGPoint(x: x, y: y)
    }

    override func mouseMoved(with event: NSEvent) {
        guard !isPointerDown, let store, !store.splitCompareEnabled else {
            clearHoverTarget()
            return
        }
        guard let pt = normalizedCursorPoint(from: event) else {
            clearHoverTarget()
            return
        }
        let ray = renderer.rayEnuForPoint(point: pt, viewSize: bounds.size)
        let target = store.resolveWalkTarget(forRayEnu: ray)
        let changed = (renderer.walkHoverTarget != target)
        renderer.walkHoverTarget = target
        store.updateHoverHint(target)
        if target?.isGroundLike == true {
            NSCursor.pointingHand.set()
        } else {
            NSCursor.openHand.set()
        }
        if changed {
            requestImmediateRedraw()
        }
    }

    override func mouseExited(with event: NSEvent) {
        clearHoverTarget()
        NSCursor.arrow.set()
    }

    private func clearHoverTarget() {
        if renderer.walkHoverTarget != nil {
            renderer.walkHoverTarget = nil
            store?.updateHoverHint(nil)
            requestImmediateRedraw()
        }
    }

    // MARK: - Pointer & Trackpad Gestures (Zero-Lag Direct Metal Panning)

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let pt = convert(event.locationInWindow, from: nil)
        isPointerDown = true
        isDragging = false
        dragStartPoint = pt
        lastDragPoint = pt
        totalDragDistance = 0
        dragSamples.removeAll(keepingCapacity: true)
        store?.stopInertia()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isPointerDown, let store else { return }
        let cur = convert(event.locationInWindow, from: nil)
        let dx = Double(cur.x - lastDragPoint.x)
        let dy = Double(cur.y - lastDragPoint.y)
        lastDragPoint = cur
        totalDragDistance += hypot(CGFloat(dx), CGFloat(dy))

        if !isDragging && totalDragDistance >= 3.5 {
            isDragging = true
            clearHoverTarget()
            NSCursor.closedHand.set()
            startAnimating()
        }

        guard isDragging else { return }

        // Diagonal-locked angular sensitivity matches the Metal optical projection 1:1.
        let diag = max(hypot(Double(bounds.width), Double(bounds.height)), 320.0)
        let degPerPt = (renderer.camera.fovDeg / diag) * 0.96
        let dHeading = -dx * degPerPt
        let dPitch = -dy * degPerPt

        renderer.camera.headingDeg += dHeading
        renderer.camera.pitchDeg += dPitch
        renderer.camera.normalize()

        let now = CACurrentMediaTime()
        dragSamples.append(DragSample(time: now, dHeading: dHeading, dPitch: dPitch))
        let cutoff = now - 0.065
        if let firstValid = dragSamples.firstIndex(where: { $0.time >= cutoff }) {
            if firstValid > 0 {
                dragSamples.removeFirst(firstValid)
            }
        }

        // Update GPU-rotated map FOV cone immediately and throttle SwiftUI HUD updates to ~20Hz.
        store.notifyLiveCamera(renderer.camera, forceHUD: false)
        requestImmediateRedraw()
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            isPointerDown = false
            isDragging = false
            dragSamples.removeAll(keepingCapacity: true)
        }
        guard let store else { return }

        // Single click (no meaningful drag) -> Walk straight to the clicked road/path point!
        if totalDragDistance < 4.5 && !store.splitCompareEnabled {
            if let pt = normalizedCursorPoint(from: event) {
                let ray = renderer.rayEnuForPoint(point: pt, viewSize: bounds.size)
                if let target = store.resolveWalkTarget(forRayEnu: ray) {
                    store.walk(to: target)
                }
            }
            return
        }

        // Drag release -> compute smooth, bounded coast velocity (only if still moving at release).
        let now = CACurrentMediaTime()
        let recent = dragSamples.filter { now - $0.time <= 0.055 }
        if recent.count >= 2, let first = recent.first, let last = recent.last, (now - last.time) < 0.045 {
            let span = max(last.time - first.time, 0.016)
            let sumH = recent.reduce(0.0) { $0 + $1.dHeading }
            let sumP = recent.reduce(0.0) { $0 + $1.dPitch }
            let vh = min(max(sumH / span, -180.0), 180.0)
            let vp = min(max(sumP / span, -120.0), 120.0)
            if hypot(vh, vp) > 18.0 {
                store.startInertia(velHeading: vh, velPitch: vp)
                startAnimating()
            }
        }
        store.notifyLiveCamera(renderer.camera, forceHUD: true)
        NSCursor.openHand.set()
    }

    override func scrollWheel(with event: NSEvent) {
        guard let store else { return }
        store.stopInertia()
        if event.hasPreciseScrollingDeltas {
            if event.modifierFlags.contains(.option) {
                renderer.camera.fovDeg += Double(event.scrollingDeltaY) * -0.18
            } else {
                let diag = max(hypot(Double(bounds.width), Double(bounds.height)), 320.0)
                let degPerPt = (renderer.camera.fovDeg / diag) * 1.05
                renderer.camera.headingDeg -= Double(event.scrollingDeltaX) * degPerPt
                renderer.camera.pitchDeg += Double(event.scrollingDeltaY) * degPerPt
            }
        } else {
            renderer.camera.fovDeg += Double(event.scrollingDeltaY) * -1.8
        }
        renderer.camera.normalize()
        store.notifyLiveCamera(renderer.camera, forceHUD: false)
        requestImmediateRedraw()
    }

    override func magnify(with event: NSEvent) {
        guard let store else { return }
        renderer.camera.fovDeg *= (1.0 - Double(event.magnification))
        renderer.camera.normalize()
        store.notifyLiveCamera(renderer.camera, forceHUD: false)
        requestImmediateRedraw()
    }

    // MARK: - Keyboard Navigation

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 126, 13: // Up arrow / W
            store?.stepForward()
        case 125, 1: // Down arrow / S
            store?.stepBackward()
        case 123, 0: // Left arrow / A
            store?.nudgeCamera(dHeading: -14.0, dPitch: 0.0)
        case 124, 2: // Right arrow / D
            store?.nudgeCamera(dHeading: 14.0, dPitch: 0.0)
        case 24, 69: // + / =
            store?.zoomFov(delta: -6.0)
        case 27, 78: // -
            store?.zoomFov(delta: 6.0)
        case 45: // N
            store?.faceNorth()
        case 46: // M
            store?.showDepthMesh.toggle()
        case 49: // Space
            store?.toggleSplitCompare()
        default:
            super.keyDown(with: event)
        }
    }
}
