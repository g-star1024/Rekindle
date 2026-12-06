import XCTest
@testable import Rekindle

final class RKEmulatorSettingsTests: XCTestCase {
    func testLegacyJSONUsesDefaultsForNewFields() throws {
        let json = """
        {
          "cpuCores": 8,
          "memoryMB": 8192,
          "displayWidth": 1280,
          "displayHeight": 720,
          "dpi": 240,
          "frameRate": 30,
          "audioEnabled": true,
          "adbPort": 15555,
          "adbdRootEnabled": true,
          "deviceProfile": "systemDefault"
        }
        """

        let settings = try JSONDecoder().decode(RKEmulatorSettings.self, from: Data(json.utf8))

        XCTAssertEqual(settings.cpuCores, 8)
        XCTAssertEqual(settings.memoryMB, 8192)
        XCTAssertEqual(settings.androidVersion, .android11)
        XCTAssertEqual(settings.appearance, .system)
        XCTAssertEqual(settings.themeColor, .ember)
        XCTAssertEqual(settings.wallpaper, RKWallpaper.aurora.rawValue)
    }

    func testDefaultVersionIsAndroid11() {
        XCTAssertEqual(RKEmulatorSettings.default.androidVersion, .android11)
    }

    func testNormalizationClampsAllNumericBoundaries() {
        var settings = RKEmulatorSettings.default
        settings.cpuCores = 0
        settings.memoryMB = 512
        settings.displayWidth = 320
        settings.displayHeight = 240
        settings.dpi = 80
        settings.frameRate = 1
        settings.adbPort = 80

        let lower = settings.normalized()
        XCTAssertEqual(lower.cpuCores, 1)
        XCTAssertEqual(lower.memoryMB, 1_024)
        XCTAssertEqual(lower.displayWidth, 640)
        XCTAssertEqual(lower.displayHeight, 480)
        XCTAssertEqual(lower.dpi, 120)
        XCTAssertEqual(lower.frameRate, 5)
        XCTAssertEqual(lower.adbPort, 1_024)

        settings.cpuCores = 64
        settings.memoryMB = 131_072
        settings.displayWidth = 8_192
        settings.displayHeight = 8_192
        settings.dpi = 960
        settings.frameRate = 240
        settings.adbPort = 70_000

        let upper = settings.normalized()
        XCTAssertEqual(upper.cpuCores, 32)
        XCTAssertEqual(upper.memoryMB, 65_536)
        XCTAssertEqual(upper.displayWidth, 4_096)
        XCTAssertEqual(upper.displayHeight, 4_096)
        XCTAssertEqual(upper.dpi, 640)
        XCTAssertEqual(upper.frameRate, 120)
        XCTAssertEqual(upper.adbPort, 65_535)
    }

    func testResolutionValidation() {
        XCTAssertNoThrow(try RKEmulatorSettings.default.validate())

        var settings = RKEmulatorSettings.default
        settings.displayHeight = 721
        XCTAssertThrowsError(try settings.validate()) { error in
            guard let settingsError = error as? RKSettingsError else {
                return XCTFail("错误类型应为 RKSettingsError，实际为 \(error)")
            }
            guard case .invalidResolution = settingsError else {
                return XCTFail("错误应为 invalidResolution，实际为 \(settingsError)")
            }
        }
    }

    func testLiveChangesDoNotRequireRestart() {
        let base = RKEmulatorSettings.default
        let changes: [(inout RKEmulatorSettings) -> Void] = [
            { $0.appearance = .dark },
            { $0.themeColor = .ocean },
            { $0.wallpaper = RKWallpaper.graphite.rawValue },
            { $0.frameRate = 60 },
        ]

        for change in changes {
            var modified = base
            change(&modified)
            XCTAssertFalse(modified.hasBootChanges(comparedTo: base))
        }
    }

    func testHardwareChangesRequireRestart() {
        let base = RKEmulatorSettings.default
        let changes: [(inout RKEmulatorSettings) -> Void] = [
            { $0.cpuCores = 8 },
            { $0.memoryMB = 4096 },
            { $0.displayWidth = 1920 },
            { $0.displayHeight = 1080 },
            { $0.dpi = 320 },
            { $0.audioEnabled = false },
            { $0.adbPort = 16555 },
            { $0.adbdRootEnabled = false },
            { $0.deviceProfile = .pixel5 },
        ]

        for change in changes {
            var modified = base
            change(&modified)
            XCTAssertTrue(modified.hasBootChanges(comparedTo: base))
        }
    }

    func testCodableRoundTripPreservesSettings() throws {
        let original = RKEmulatorSettings(
            androidVersion: .android11,
            cpuCores: 6,
            memoryMB: 6144,
            displayWidth: 1920,
            displayHeight: 1080,
            dpi: 320,
            frameRate: 60,
            audioEnabled: false,
            adbPort: 16555,
            adbdRootEnabled: false,
            deviceProfile: .galaxyS21,
            appearance: .dark,
            themeColor: .violet,
            wallpaper: RKWallpaper.customID
        )

        let data = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(RKEmulatorSettings.self, from: data)

        XCTAssertEqual(decoded, original)
        XCTAssertNoThrow(try decoded.validate())
    }
}
