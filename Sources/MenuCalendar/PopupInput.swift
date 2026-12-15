import AppKit
import Combine
import SwiftUI

struct PopupPinch {
    let phase: NSEvent.Phase
    let scale: CGFloat
    let anchor: CGPoint
    let size: CGSize

    struct Tracker {
        private var anchor: CGPoint?
        private var size: CGSize = .zero
        private var scale: CGFloat = 1

        mutating func update(phase: NSEvent.Phase, delta: CGFloat, point: CGPoint, bounds: CGRect) -> PopupPinch? {
            guard !phase.contains(.mayBegin) else { return nil }
            if phase.contains(.began) { reset() }
            if anchor == nil {
                guard !phase.contains(.ended), !phase.contains(.cancelled), bounds.contains(point) else { return nil }
                anchor = point
                size = bounds.size
            }

            guard let anchor else { return nil }
            if delta.isFinite, !phase.contains(.cancelled) {
                scale = min(100, max(0.01, scale * max(0.1, 1 + delta)))
            }
            let pinch = PopupPinch(phase: phase, scale: scale, anchor: anchor, size: size)
            if phase.contains(.ended) || phase.contains(.cancelled) { reset() }
            return pinch
        }

        mutating func reset() {
            anchor = nil
            size = .zero
            scale = 1
        }
    }
}

struct IndirectPinch {
    struct ContactPair {
        let center: CGPoint
        let distance: CGFloat

        init(_ first: CGPoint, _ second: CGPoint) {
            center = CGPoint(x: (first.x + second.x) / 2, y: (first.y + second.y) / 2)
            distance = hypot(second.x - first.x, second.y - first.y)
        }
    }

    private var base: ContactPair?
    private var previousDistance: CGFloat?
    var isPinching: Bool { previousDistance != nil }

    mutating func update(_ contacts: ContactPair) -> (phase: NSEvent.Phase, delta: CGFloat)? {
        guard contacts.distance > 0.025 else { return nil }
        guard let base else {
            self.base = contacts
            return nil
        }
        if let previousDistance {
            self.previousDistance = contacts.distance
            return (.changed, contacts.distance / previousDistance - 1)
        }
        let separation = abs(contacts.distance - base.distance)
        let centerMovement = hypot(contacts.center.x - base.center.x, contacts.center.y - base.center.y)
        guard separation >= 0.022, separation > centerMovement * 1.25 else { return nil }
        previousDistance = contacts.distance
        return (.began, contacts.distance / base.distance - 1)
    }

    mutating func reset() {
        base = nil
        previousDistance = nil
    }
}

@MainActor
final class PopupInput {
    enum ScrollSurface { case calendar, globe }

    weak var panel: NSPanel?
    weak var weatherViewport: NSView?

    func overWeatherMap(at point: NSPoint) -> Bool {
        guard let view = weatherViewport, view.window === panel else { return false }
        return view.bounds.contains(view.convert(point, from: nil))
    }

    weak var viewport: NSView?
    weak var calendarViewport: NSView?
    let calendarPinches = PassthroughSubject<PopupPinch, Never>()
    let globePinches = PassthroughSubject<PopupPinch, Never>()

    private enum Source { case native, contacts }
    private var source: Source?
    private var tracker = PopupPinch.Tracker()
    private var indirect = IndirectPinch()
    private var active = true
    private var overGestureSurface = false
    private var pinchSurface: ScrollSurface?
    private var previousApp: NSRunningApplication?
    private var restoreTask: Task<Void, Never>?
    private var activationPending = false
    private var lastActivationAttempt: TimeInterval = 0
    private var lastContactPinchTime: TimeInterval = 0

    var isPinching: Bool { source != nil }

    func focusCalendarControls() {
        panel?.makeKey()
    }

    func scrollSurface(at point: NSPoint) -> ScrollSurface? {
        for (surface, view) in [(ScrollSurface.globe, viewport), (.calendar, calendarViewport)] {
            if let view, view.window === panel, view.bounds.contains(view.convert(point, from: nil)) {
                return surface
            }
        }
        return nil
    }

    func updatePointer(_ screenPoint: CGPoint) {
        guard active, let panel, panel.isVisible else {
            if overGestureSurface { leaveCanvas() }
            return
        }
        // Keep the popup active across its entire frame (globe, calendar, and
        // world-clock strip) so moving down to click a city like London never
        // yields app activation and breaks subsequent trackpad pinches.
        if panel.frame.contains(screenPoint) {
            ensureActive()
        } else if overGestureSurface {
            leaveCanvas()
        }
    }

    func ensureActive() {
        guard active, let panel, panel.isVisible else { return }
        let wasHovered = overGestureSurface
        overGestureSurface = true
        restoreTask?.cancel()
        if !NSApp.isActive, !activationPending {
            let now = ProcessInfo.processInfo.systemUptime
            if !wasHovered || now - lastActivationAttempt >= 0.4 {
                if previousApp == nil {
                    previousApp = NSWorkspace.shared.frontmostApplication
                }
                lastActivationAttempt = now
                requestActivation()
            }
        }
        if !wasHovered || !panel.isKeyWindow {
            panel.makeKey()
        }
    }

    func close() {
        active = false
        leaveCanvas()
    }

    private func requestActivation() {
        // LSUIElement floating panels need non-cooperative activation to reliably
        // reclaim key-window focus for trackpad magnification gestures.
        NSApp.activate(ignoringOtherApps: true)
        guard !NSApp.isActive, Bundle.main.bundleURL.pathExtension == "app" else { return }

        // A hover can be rejected by cooperative activation. Launch Services can foreground the running instance.
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        configuration.createsNewApplicationInstance = false
        configuration.addsToRecentItems = false
        activationPending = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, _ in
            Task { @MainActor in
                self.activationPending = false
                if self.active, self.overGestureSurface {
                    self.panel?.makeKey()
                } else {
                    self.restorePreviousApp()
                }
            }
        }
    }

    private func leaveCanvas() {
        overGestureSurface = false
        if let surface = pinchSurface, let view = view(for: surface),
           let pinch = tracker.update(phase: .cancelled, delta: 0, point: .zero, bounds: view.bounds) {
            emit(pinch, to: surface)
        }
        pinchSurface = nil
        tracker.reset()
        indirect.reset()
        source = nil
        restorePreviousApp()
    }

    private func restorePreviousApp() {
        guard !activationPending, previousApp != nil else { return }
        restoreTask?.cancel()
        restoreTask = Task { @MainActor in
            // Let an outside click or an app switch settle before restoring the previous application.
            try? await Task.sleep(nanoseconds: 65_000_000)
            guard !Task.isCancelled, !overGestureSurface, let previousApp else { return }
            self.previousApp = nil
            if NSApp.isActive, !previousApp.isTerminated,
               previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                if #available(macOS 14, *) { NSApp.yieldActivation(to: previousApp) }
                previousApp.activate(options: [])
            }
        }
    }

    private func view(for surface: ScrollSurface) -> NSView? {
        let view = surface == .calendar ? calendarViewport : viewport
        return view?.window === panel ? view : nil
    }

    private func emit(_ pinch: PopupPinch, to surface: ScrollSurface) {
        switch surface {
        case .calendar: calendarPinches.send(pinch)
        case .globe: globePinches.send(pinch)
        }
    }

    func send(_ event: NSEvent) -> Bool {
        guard active, event.type == .magnify || event.type == .endGesture else { return false }
        let phase = event.type == .endGesture ? NSEvent.Phase.ended : event.phase
        guard !phase.contains(.mayBegin) else { return false }

        let complete = phase.contains(.ended) || phase.contains(.cancelled)
        if source == .contacts {
            let now = ProcessInfo.processInfo.systemUptime
            if !complete, now - lastContactPinchTime < 0.12 {
                return true
            }
            // Indirect touch updates stopped arriving (e.g., AppKit promoted the
            // gesture to native `.magnify` or dropped `touchesEnded`); hand off
            // cleanly instead of swallowing native magnification events.
            indirect.reset()
            if complete {
                if let surface = pinchSurface, let view = view(for: surface),
                   let pinch = tracker.update(phase: phase, delta: 0, point: .zero, bounds: view.bounds) {
                    emit(pinch, to: surface)
                }
                source = nil
                pinchSurface = nil
                return true
            }
            source = nil
        }

        let delta = event.type == .magnify ? event.magnification : 0
        let windowPoint = scrollSurface(at: event.locationInWindow) != nil
            ? event.locationInWindow
            : panel.map { $0.convertPoint(fromScreen: NSEvent.mouseLocation) } ?? event.locationInWindow
        let directHit = scrollSurface(at: windowPoint)
        let inPanel = panel?.frame.contains(NSEvent.mouseLocation) == true && !overWeatherMap(at: windowPoint)
        let fallbackHit: ScrollSurface? = directHit ?? (inPanel ? .globe : nil)
        guard let surface = phase.contains(.began) ? fallbackHit : pinchSurface ?? fallbackHit,
              let view = view(for: surface) else { return false }

        let rawPoint = view.convert(windowPoint, from: nil)
        let point = view.bounds.contains(rawPoint)
            ? rawPoint
            : CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        guard let pinch = tracker.update(phase: phase, delta: delta, point: point, bounds: view.bounds)
        else { return false }

        source = complete ? nil : .native
        pinchSurface = complete ? nil : surface
        indirect.reset()
        emit(pinch, to: surface)
        return true
    }

    func observeTouches(_ event: NSEvent, in view: NSView, ending: Bool = false, cancelled: Bool = false) -> Bool {
        guard active, let panel else { return false }
        let screenPoint = NSEvent.mouseLocation
        let windowPoint = panel.convertPoint(fromScreen: screenPoint)
        let directHit = scrollSurface(at: windowPoint)
        let inPanel = panel.frame.contains(screenPoint) && !overWeatherMap(at: windowPoint)
        let fallbackHit: ScrollSurface? = directHit ?? (inPanel ? .globe : nil)
        guard let surface = pinchSurface ?? fallbackHit,
              let target = self.view(for: surface) else { return false }

        let fingers = Array(event.touches(matching: .touching, in: view))
        let rawPoint = target.convert(windowPoint, from: nil)
        let point = target.bounds.contains(rawPoint)
            ? rawPoint
            : CGPoint(x: target.bounds.midX, y: target.bounds.midY)
        if source == .native {
            if ending, cancelled || fingers.count < 2 {
                let phase: NSEvent.Phase = cancelled ? .cancelled : .ended
                if let pinch = tracker.update(phase: phase, delta: 0, point: point, bounds: target.bounds) {
                    emit(pinch, to: surface)
                }
                source = nil
                pinchSurface = nil
                indirect.reset()
            }
            return false
        }
        guard !cancelled, fingers.count == 2 else {
            let wasPinching = source == .contacts
            if wasPinching {
                let phase: NSEvent.Phase = cancelled ? .cancelled : .ended
                if let pinch = tracker.update(phase: phase, delta: 0, point: point, bounds: target.bounds) {
                    emit(pinch, to: surface)
                }
                source = nil
                pinchSurface = nil
            }
            indirect.reset()
            return wasPinching
        }

        let device = fingers[0].deviceSize
        let aspect = device.width > 0 && device.height > 0 ? device.height / device.width : 0.65
        func position(_ touch: NSTouch) -> CGPoint {
            CGPoint(x: touch.normalizedPosition.x, y: touch.normalizedPosition.y * aspect)
        }
        let pair = IndirectPinch.ContactPair(position(fingers[0]), position(fingers[1]))
        guard let motion = indirect.update(pair),
              let pinch = tracker.update(phase: motion.phase, delta: motion.delta, point: point, bounds: target.bounds)
        else { return source == .contacts }

        source = .contacts
        pinchSurface = surface
        lastContactPinchTime = ProcessInfo.processInfo.systemUptime
        emit(pinch, to: surface)
        return true
    }
}

struct PopupSurface: NSViewRepresentable {
    let input: PopupInput
    let kind: PopupInput.ScrollSurface

    func makeNSView(context: Context) -> NSView {
        let view = Viewport()
        register(view)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        register(view)
    }

    private func register(_ view: NSView) {
        switch kind {
        case .calendar: input.calendarViewport = view
        case .globe: input.viewport = view
        }
    }

    private final class Viewport: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
