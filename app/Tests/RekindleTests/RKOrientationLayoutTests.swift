import XCTest
import AppKit
@testable import Rekindle

final class RKOrientationLayoutTests: XCTestCase {
    private let toolbarHeight: CGFloat = 55
    private let largeVisibleFrame = NSSize(width: 2_560, height: 1_600)

    func testLandscapePortraitLandscapeDoesNotAccumulateToolbarHeight() {
        let initial = NSSize(width: 1_152, height: 703)

        let portrait = rkOrientationLayout(
            currentContentSize: initial,
            visibleFrameSize: largeVisibleFrame,
            portrait: true,
            toolbarHeight: toolbarHeight
        )
        XCTAssertEqual(portrait.contentSize, NSSize(width: 648, height: 1_207))

        let landscape = rkOrientationLayout(
            currentContentSize: portrait.contentSize,
            visibleFrameSize: largeVisibleFrame,
            portrait: false,
            toolbarHeight: toolbarHeight
        )
        XCTAssertEqual(landscape.contentSize, initial)
    }

    func testPortraitTargetAndMinimumIncludeToolbar() {
        let layout = rkOrientationLayout(
            currentContentSize: NSSize(width: 1_152, height: 703),
            visibleFrameSize: largeVisibleFrame,
            portrait: true,
            toolbarHeight: toolbarHeight
        )

        XCTAssertEqual(layout.contentSize, NSSize(width: 648, height: 1_207))
        XCTAssertEqual(layout.minimumContentSize, NSSize(width: 540, height: 1_015))
        XCTAssertEqual(
            layout.contentSize.width * 16,
            (layout.contentSize.height - toolbarHeight) * 9
        )
    }

    func testLandscapeTargetAndMinimumIncludeToolbar() {
        let layout = rkOrientationLayout(
            currentContentSize: NSSize(width: 648, height: 1_207),
            visibleFrameSize: largeVisibleFrame,
            portrait: false,
            toolbarHeight: toolbarHeight
        )

        XCTAssertEqual(layout.contentSize, NSSize(width: 1_152, height: 703))
        XCTAssertEqual(layout.minimumContentSize, NSSize(width: 960, height: 595))
        XCTAssertEqual(
            layout.contentSize.width * 9,
            (layout.contentSize.height - toolbarHeight) * 16
        )
    }

    func testVisibleFrameLimitsLongSideInBothOrientations() {
        let current = NSSize(width: 2_000, height: 1_180)
        let visible = NSSize(width: 1_440, height: 1_200)

        let landscape = rkOrientationLayout(
            currentContentSize: current,
            visibleFrameSize: visible,
            portrait: false,
            toolbarHeight: toolbarHeight
        )
        XCTAssertEqual(landscape.contentSize, NSSize(width: 1_400, height: 842.5))

        let portrait = rkOrientationLayout(
            currentContentSize: current,
            visibleFrameSize: visible,
            portrait: true,
            toolbarHeight: toolbarHeight
        )
        XCTAssertEqual(portrait.contentSize, NSSize(width: 621.5625, height: 1_160))
    }

    func testSmallVisibleFrameStillUses960LongSideLowerBound() {
        let current = NSSize(width: 320, height: 235)
        let visible = NSSize(width: 800, height: 700)

        let landscape = rkOrientationLayout(
            currentContentSize: current,
            visibleFrameSize: visible,
            portrait: false,
            toolbarHeight: toolbarHeight
        )
        XCTAssertEqual(landscape.contentSize, NSSize(width: 960, height: 595))
        XCTAssertEqual(landscape.minimumContentSize, NSSize(width: 960, height: 595))

        let portrait = rkOrientationLayout(
            currentContentSize: current,
            visibleFrameSize: visible,
            portrait: true,
            toolbarHeight: toolbarHeight
        )
        XCTAssertEqual(portrait.contentSize, NSSize(width: 540, height: 1_015))
        XCTAssertEqual(portrait.minimumContentSize, NSSize(width: 540, height: 1_015))
    }
}

final class RKADBParsingTests: XCTestCase {
    func testDisplaySizeUsesLastOverrideAndRejectsMalformedOutput() {
        let size = RKVMController.lastSize(
            in: "Physical size: 1920x1080\r\nOverride size: 1080x1920\r\n"
        )
        XCTAssertEqual(size?.width, 1_080)
        XCTAssertEqual(size?.height, 1_920)

        XCTAssertNil(RKVMController.lastSize(in: "Physical size: 1920×1080"))
        XCTAssertNil(RKVMController.lastSize(in: "Override size: 1920x"))
        XCTAssertNil(RKVMController.lastSize(in: "999999999999999999999x1080"))
    }

    func testForegroundPackageComesFromResumedActivity() {
        let dump = """
          TaskRecord{abc #9 A=cc.rekindle.launcher}
            ActivityRecord{old u0 cc.rekindle.launcher/.MainActivity}
          mResumedActivity: ActivityRecord{current u0 com.netease.dhxy/.GameActivity}
        """
        XCTAssertEqual(RKVMController.foregroundPackage(in: dump), "com.netease.dhxy")
        XCTAssertNil(RKVMController.foregroundPackage(in: "ActivityRecord{old u0 cc.rekindle.launcher/.MainActivity}"))
    }

    func testForegroundWindowOrientationDoesNotLeakAcrossWindows() {
        let dump = """
          Window #0 Window{aaa cc.rekindle.launcher/.MainActivity}:
              mFullConfiguration={1.0 420dpi land}
          Window #1 Window{bbb com.netease.dhxy/.GameActivity}:
              mFullConfiguration={1.0 420dpi port}
        """
        XCTAssertEqual(
            RKVMController.foregroundWindowOrientation(in: dump, package: "com.netease.dhxy"),
            1
        )
        XCTAssertEqual(
            RKVMController.foregroundWindowOrientation(in: dump, package: "cc.rekindle.launcher"),
            0
        )
        XCTAssertNil(RKVMController.foregroundWindowOrientation(in: dump, package: "missing.package"))
    }

    func testRequestedOrientationMappingRejectsUnknownValues() {
        for value in [0, 6, 8, 11] {
            XCTAssertEqual(RKVMController.orientation(for: value)?.rawValue, "landscape")
        }
        for value in [1, 7, 9, 12] {
            XCTAssertEqual(RKVMController.orientation(for: value)?.rawValue, "portrait")
        }
        for value in [-1, 2, 3, 4, 5, 10, 13] {
            XCTAssertNil(RKVMController.orientation(for: value))
        }
        XCTAssertNil(RKVMController.orientation(for: nil))
    }

    func testSystemUIReadinessRequiresDrawnStatusBar() {
        let dump = """
          Window #1 WindowStateAnimator{27ed4f5 u0 StatusBar}:
              mDrawState=HAS_DRAWN
          Window #2 WindowStateAnimator{7d48334 u0 NavigationBar}:
              mDrawState=HAS_DRAWN
        """
        XCTAssertTrue(rkSystemUIIsReady(pidOutput: "14876\n", windowDump: dump))
        XCTAssertFalse(rkSystemUIIsReady(pidOutput: "\n", windowDump: dump))
        XCTAssertFalse(rkSystemUIIsReady(
            pidOutput: "14876\n",
            windowDump: dump.replacingOccurrences(of: "mDrawState=HAS_DRAWN", with: "mDrawState=COMMIT_DRAW_PENDING")
        ))
    }

    func testSystemUIReadinessAllowsIntentionallyHiddenStatusBarAfterWallpaperDraws() {
        let dump = """
        WINDOW MANAGER WINDOWS
          Window #0 WindowStateAnimator{27ed4f5 u0 StatusBar}:
              mDrawState=READY_TO_SHOW mLastHidden=true
              isVisible=false
          Window #1 WindowStateAnimator{1a2b3c u0 com.android.systemui.ImageWallpaper}:
              mDrawState=HAS_DRAWN
        """
        XCTAssertTrue(rkSystemUIIsReady(pidOutput: "14876\n", windowDump: dump))
        XCTAssertFalse(rkSystemUIIsReady(
            pidOutput: "14876\n",
            windowDump: dump.replacingOccurrences(
                of: "com.android.systemui.ImageWallpaper",
                with: "com.android.systemui.OtherWindow"
            )
        ))
    }

    func testSystemUIReadinessRejectsOutstandingANR() {
        let dump = """
          Window #0 Application Not Responding: com.android.systemui:
              mDrawState=HAS_DRAWN
          Window #1 WindowStateAnimator{27ed4f5 u0 StatusBar}:
              mDrawState=HAS_DRAWN
        """
        XCTAssertFalse(rkSystemUIIsReady(pidOutput: "14876\n", windowDump: dump))
    }

    func testWindowReadinessDoesNotUseAnotherWindowsDrawState() {
        let dump = """
          Window #1 WindowStateAnimator{27ed4f5 u0 StatusBar}:
              mDrawState=HAS_DRAWN
          Window #2 WindowStateAnimator{1a2b3c u0 cc.rekindle.launcher/cc.rekindle.launcher.MainActivity}:
              mDrawState=COMMIT_DRAW_PENDING
        """
        XCTAssertTrue(rkWindowHasDrawn(dump, named: "StatusBar"))
        XCTAssertFalse(rkWindowHasDrawn(dump, named: "cc.rekindle.launcher/cc.rekindle.launcher.MainActivity"))
    }
}
