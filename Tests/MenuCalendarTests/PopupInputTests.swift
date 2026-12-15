import AppKit
import Combine
import XCTest
@testable import MenuCalendar

@MainActor
final class PopupInputTests: XCTestCase {
    func testTrackerIgnoresMayBeginAndTracksPinchScale() throws {
        var tracker = PopupPinch.Tracker()
        let bounds = CGRect(x: 0, y: 0, width: 270, height: 221)
        let center = CGPoint(x: 135, y: 110)

        // Two-finger rest sends .mayBegin; it must not start a pinch or lock out scrolling.
        XCTAssertNil(tracker.update(phase: .mayBegin, delta: 0, point: center, bounds: bounds))

        let began = try XCTUnwrap(tracker.update(phase: .began, delta: 0, point: center, bounds: bounds))
        XCTAssertEqual(began.scale, 1.0, accuracy: 0.0001)

        let changed = try XCTUnwrap(tracker.update(phase: .changed, delta: 0.5, point: center, bounds: bounds))
        XCTAssertEqual(changed.scale, 1.5, accuracy: 0.0001)

        let ended = try XCTUnwrap(tracker.update(phase: .ended, delta: 0, point: center, bounds: bounds))
        XCTAssertEqual(ended.scale, 1.5, accuracy: 0.0001)
    }

    func testGlobeViewportHitAndPinchDelivery() throws {
        _ = NSApplication.shared
        DaylightMapView.prepareGlobe()
        let location = LocalGlobeLocation()
        let panel = CalendarPanel(location: location, showOptions: { _ in })
        panel.setFrameOrigin(CGPoint(x: 200, y: 200))
        panel.orderFrontRegardless()
        for _ in 0..<30 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let mirror = Mirror(reflecting: panel)
        let input = try XCTUnwrap(mirror.children.first { $0.label == "input" }?.value as? PopupInput)
        XCTAssertNotNil(input.viewport, "Globe viewport should be registered")
        XCTAssertNotNil(input.calendarViewport, "Calendar viewport should be registered")

        let globeWindowPoint = NSPoint(x: 142, y: 180)
        XCTAssertEqual(input.scrollSurface(at: globeWindowPoint), .globe)

        var received: [PopupPinch] = []
        let bag = input.globePinches.sink { received.append($0) }
        defer { bag.cancel() }

        let view = try XCTUnwrap(input.viewport)
        let localPt = view.convert(globeWindowPoint, from: nil)
        XCTAssertTrue(view.bounds.contains(localPt))

        var tracker = PopupPinch.Tracker()
        let p1 = try XCTUnwrap(tracker.update(phase: .began, delta: 0, point: localPt, bounds: view.bounds))
        let p2 = try XCTUnwrap(tracker.update(phase: .changed, delta: 0.5, point: localPt, bounds: view.bounds))
        let p3 = try XCTUnwrap(tracker.update(phase: .ended, delta: 0, point: localPt, bounds: view.bounds))
        input.globePinches.send(p1)
        input.globePinches.send(p2)
        input.globePinches.send(p3)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(received.count, 3)

        panel.closePopup()
    }

    func testWorldClockStripKeepsPopupActiveForGlobePinch() throws {
        _ = NSApplication.shared
        DaylightMapView.prepareGlobe()
        let location = LocalGlobeLocation()
        let panel = CalendarPanel(location: location, showOptions: { _ in })
        panel.setFrameOrigin(CGPoint(x: 200, y: 200))
        panel.orderFrontRegardless()
        for _ in 0..<20 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }

        let mirror = Mirror(reflecting: panel)
        let input = try XCTUnwrap(mirror.children.first { $0.label == "input" }?.value as? PopupInput)

        // Move pointer over the globe, then down onto the world-clock strip (e.g. clicking London).
        let globeScreen = CGPoint(x: panel.frame.minX + 120, y: panel.frame.maxY - 90)
        let clockStripScreen = CGPoint(x: panel.frame.minX + 60, y: panel.frame.minY + 28)
        XCTAssertTrue(panel.frame.contains(clockStripScreen))

        panel.updatePointer(globeScreen)
        panel.updatePointer(clockStripScreen)
        let inputMirror = Mirror(reflecting: input)
        let stillOverSurface = try XCTUnwrap(inputMirror.children.first { $0.label == "overGestureSurface" }?.value as? Bool)
        XCTAssertTrue(stillOverSurface, "Moving to the World Clock strip must not deactivate the popup")

        // Moving outside the panel frame should still deactivate cleanly.
        panel.updatePointer(CGPoint(x: panel.frame.minX - 40, y: panel.frame.minY - 40))
        let afterLeave = try XCTUnwrap(Mirror(reflecting: input).children.first { $0.label == "overGestureSurface" }?.value as? Bool)
        XCTAssertFalse(afterLeave)

        panel.closePopup()
    }
}
