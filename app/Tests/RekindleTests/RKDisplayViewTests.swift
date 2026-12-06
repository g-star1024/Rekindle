import XCTest
@testable import Rekindle

final class RKDisplayViewTests: XCTestCase {
    private struct KeyEvent: Equatable {
        let key: String
        let down: Bool
    }

    private var expectedModifierKeyUps: [KeyEvent] {
        ["shift", "shift_r", "ctrl", "ctrl_r", "alt", "alt_r", "meta_l", "meta_r"]
            .map { KeyEvent(key: $0, down: false) }
    }

    func testFocusLossReleasesAllGuestModifiersAndLeftButton() {
        var keyEvents: [KeyEvent] = []
        var leftButtonEvents: [Bool] = []

        RKMetalView.releaseGuestInput(
            sendKey: { keyEvents.append(KeyEvent(key: $0, down: $1)) },
            pressLeft: { leftButtonEvents.append($0) }
        )

        XCTAssertEqual(keyEvents, expectedModifierKeyUps)
        XCTAssertEqual(leftButtonEvents, [false])
    }

    func testCommandReleaseStillSendsAllGuestModifierKeyUps() {
        var keyEvents: [KeyEvent] = []

        RKMetalView.releaseGuestModifiers {
            keyEvents.append(KeyEvent(key: $0, down: $1))
        }

        XCTAssertEqual(keyEvents, expectedModifierKeyUps)
    }

    func testAspectFitAndInputShareLetterboxGeometry() {
        let view = CGSize(width: 1_000, height: 1_000)
        let content = CGSize(width: 1_280, height: 720)
        let fitted = RKDisplayGeometry.aspectFit(viewSize: view, contentSize: content)
        XCTAssertEqual(fitted.origin.x, 0, accuracy: 0.001)
        XCTAssertEqual(fitted.origin.y, 218.75, accuracy: 0.001)
        XCTAssertEqual(fitted.width, 1_000, accuracy: 0.001)
        XCTAssertEqual(fitted.height, 562.5, accuracy: 0.001)

        let centre = RKDisplayGeometry.guestPercent(
            point: CGPoint(x: 500, y: 500), viewSize: view, contentSize: content, clamp: false
        )
        XCTAssertEqual(centre?.x ?? -1, 50, accuracy: 0.001)
        XCTAssertEqual(centre?.y ?? -1, 50, accuracy: 0.001)
        XCTAssertNil(RKDisplayGeometry.guestPercent(
            point: CGPoint(x: 500, y: 100), viewSize: view, contentSize: content, clamp: false
        ))
    }

    func testMetalInFlightLimiterBackpressuresReportsStallAndRecovers() {
        var now: CFAbsoluteTime = 0
        let limiter = RKMetalInFlightLimiter(stallTimeout: 2, now: { now })

        XCTAssertEqual(limiter.acquire(), .acquired)
        XCTAssertEqual(limiter.acquire(), .acquired)
        XCTAssertEqual(limiter.acquire(), .busy)
        now = 1.9
        XCTAssertEqual(limiter.acquire(), .busy)
        now = 2
        XCTAssertEqual(limiter.acquire(), .stalled)
        XCTAssertEqual(limiter.acquire(), .busy)

        limiter.complete()
        XCTAssertEqual(limiter.acquire(), .acquired)
        limiter.complete()
        limiter.complete()
    }
}
