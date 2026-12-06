import XCTest
@testable import Rekindle

final class RKAccessibilityLabelsTests: XCTestCase {
    func testSettingsTabsHaveReadableLabelsAndUniqueStableIdentifiers() {
        XCTAssertEqual(
            RKSettingsTab.allCases.map(\.accessibilityLabel),
            ["实例", "外观", "性能", "显示", "设备", "磁盘", "应用", "文件", "日志", "关于"]
        )

        let identifiers = RKSettingsTab.allCases.map(\.accessibilityIdentifier)
        XCTAssertEqual(
            identifiers,
            [
                "settings.general",
                "settings.appearance",
                "settings.performance",
                "settings.display",
                "settings.device",
                "settings.disk",
                "settings.apps",
                "settings.files",
                "settings.logs",
                "settings.about",
            ]
        )
        XCTAssertEqual(Set(identifiers).count, RKSettingsTab.allCases.count)
    }

    func testAndroidVersionChoicesHaveReadableLabelsAndUniqueStableIdentifiers() {
        XCTAssertEqual(RKAndroidVersion.allCases.map(\.accessibilityLabel), ["Android 9", "Android 11"])
        XCTAssertEqual(
            RKAndroidVersion.allCases.map(\.accessibilityIdentifier),
            ["settings.general.androidVersion.android9", "settings.general.androidVersion.android11"]
        )
        XCTAssertEqual(
            Set(RKAndroidVersion.allCases.map(\.accessibilityIdentifier)).count,
            RKAndroidVersion.allCases.count
        )
    }

    func testGeneralSettingsOwnsVersionConfigurationActions() {
        XCTAssertTrue(RKSettingsTab.general.hasConfigurationActions)
    }
}
