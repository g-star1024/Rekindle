import Foundation

enum RKAndroidVersion: String, Codable, CaseIterable, Identifiable {
    case android9
    case android11

    var id: String { rawValue }
    var displayName: String {
        switch self {
        case .android9: "Android 9"
        case .android11: "Android 11"
        }
    }
    var release: String {
        switch self {
        case .android9: "9"
        case .android11: "11"
        }
    }
    var sdk: String {
        switch self {
        case .android9: "28"
        case .android11: "30"
        }
    }
    var accessibilityLabel: String { displayName }
    var accessibilityIdentifier: String {
        "settings.general.androidVersion.\(rawValue)"
    }
}

struct RKEmulatorSettings: Codable, Equatable {
    var androidVersion: RKAndroidVersion
    var cpuCores: Int
    var memoryMB: Int
    var displayWidth: Int
    var displayHeight: Int
    var dpi: Int
    var frameRate: Int
    var audioEnabled: Bool
    var adbPort: Int
    var adbdRootEnabled: Bool
    var deviceProfile: RKDeviceProfile
    var appearance: RKAppearanceMode
    var themeColor: RKThemeColor
    var wallpaper: String

    private static var bundledDefaultAndroidVersion: RKAndroidVersion {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "RekindleDefaultAndroidVersion") as? String,
              let version = RKAndroidVersion(rawValue: raw) else { return .android11 }
        return version
    }

    private static var bundledDefaultADBPort: Int {
        let value = Bundle.main.object(forInfoDictionaryKey: "RekindleDefaultADBPort")
        let port = (value as? NSNumber)?.intValue ?? Int(value as? String ?? "") ?? 15_555
        return min(65_535, max(1_024, port))
    }

    static let `default` = RKEmulatorSettings(
        androidVersion: bundledDefaultAndroidVersion,
        cpuCores: 4,
        memoryMB: 8192,
        displayWidth: 1280,
        displayHeight: 720,
        dpi: 240,
        frameRate: 30,
        audioEnabled: true,
        adbPort: bundledDefaultADBPort,
        adbdRootEnabled: true,
        deviceProfile: .systemDefault,
        appearance: .system,
        themeColor: .ember,
        wallpaper: RKWallpaper.aurora.rawValue
    )

    init(
        androidVersion: RKAndroidVersion = .android11,
        cpuCores: Int,
        memoryMB: Int,
        displayWidth: Int,
        displayHeight: Int,
        dpi: Int,
        frameRate: Int,
        audioEnabled: Bool,
        adbPort: Int,
        adbdRootEnabled: Bool,
        deviceProfile: RKDeviceProfile,
        appearance: RKAppearanceMode = .system,
        themeColor: RKThemeColor = .ember,
        wallpaper: String = RKWallpaper.aurora.rawValue
    ) {
        self.androidVersion = androidVersion
        self.cpuCores = cpuCores
        self.memoryMB = memoryMB
        self.displayWidth = displayWidth
        self.displayHeight = displayHeight
        self.dpi = dpi
        self.frameRate = frameRate
        self.audioEnabled = audioEnabled
        self.adbPort = adbPort
        self.adbdRootEnabled = adbdRootEnabled
        self.deviceProfile = deviceProfile
        self.appearance = appearance
        self.themeColor = themeColor
        self.wallpaper = wallpaper
    }

    private enum CodingKeys: String, CodingKey {
        case androidVersion
        case cpuCores, memoryMB, displayWidth, displayHeight, dpi, frameRate
        case audioEnabled, adbPort, adbdRootEnabled, deviceProfile
        case appearance, themeColor, wallpaper
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Self.default
        self.init(
            androidVersion: try c.decodeIfPresent(RKAndroidVersion.self, forKey: .androidVersion) ?? d.androidVersion,
            cpuCores: try c.decodeIfPresent(Int.self, forKey: .cpuCores) ?? d.cpuCores,
            memoryMB: try c.decodeIfPresent(Int.self, forKey: .memoryMB) ?? d.memoryMB,
            displayWidth: try c.decodeIfPresent(Int.self, forKey: .displayWidth) ?? d.displayWidth,
            displayHeight: try c.decodeIfPresent(Int.self, forKey: .displayHeight) ?? d.displayHeight,
            dpi: try c.decodeIfPresent(Int.self, forKey: .dpi) ?? d.dpi,
            frameRate: try c.decodeIfPresent(Int.self, forKey: .frameRate) ?? d.frameRate,
            audioEnabled: try c.decodeIfPresent(Bool.self, forKey: .audioEnabled) ?? d.audioEnabled,
            adbPort: try c.decodeIfPresent(Int.self, forKey: .adbPort) ?? d.adbPort,
            adbdRootEnabled: try c.decodeIfPresent(Bool.self, forKey: .adbdRootEnabled) ?? d.adbdRootEnabled,
            deviceProfile: try c.decodeIfPresent(RKDeviceProfile.self, forKey: .deviceProfile) ?? d.deviceProfile,
            appearance: try c.decodeIfPresent(RKAppearanceMode.self, forKey: .appearance) ?? d.appearance,
            themeColor: try c.decodeIfPresent(RKThemeColor.self, forKey: .themeColor) ?? d.themeColor,
            wallpaper: try c.decodeIfPresent(String.self, forKey: .wallpaper) ?? d.wallpaper
        )
        self = normalized()
    }

    func normalized() -> RKEmulatorSettings {
        var copy = self
        // Android 11 is the sole supported runtime. Migrate stale Android 9
        // settings instead of allowing the desktop UI to launch the retired
        // image or reuse its sockets/data.
        copy.androidVersion = .android11
        copy.cpuCores = min(32, max(1, cpuCores))
        copy.memoryMB = min(65_536, max(1_024, memoryMB))
        copy.displayWidth = min(4_096, max(640, displayWidth))
        copy.displayHeight = min(4_096, max(480, displayHeight))
        copy.dpi = min(640, max(120, dpi))
        copy.frameRate = min(120, max(5, frameRate))
        copy.adbPort = min(65_535, max(1_024, adbPort))
        return copy
    }

    func validate() throws {
        guard (displayWidth * displayHeight).isMultiple(of: 1_024) else {
            throw RKSettingsError.invalidResolution
        }
    }

    func hasBootChanges(comparedTo old: RKEmulatorSettings) -> Bool {
        androidVersion != old.androidVersion ||
        cpuCores != old.cpuCores ||
        memoryMB != old.memoryMB ||
        displayWidth != old.displayWidth ||
        displayHeight != old.displayHeight ||
        dpi != old.dpi ||
        audioEnabled != old.audioEnabled ||
        adbPort != old.adbPort ||
        adbdRootEnabled != old.adbdRootEnabled ||
        deviceProfile != old.deviceProfile
    }

    static func load() -> RKEmulatorSettings {
        guard let data = try? Data(contentsOf: RKPaths.settingsFile),
              let saved = try? JSONDecoder().decode(RKEmulatorSettings.self, from: data)
        else { return .default }
        return saved.normalized()
    }

    func save() throws {
        try validate()
        let url = RKPaths.settingsFile
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(normalized()).write(to: url, options: .atomic)
    }
}

enum RKAppearanceMode: String, Codable, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: "跟随系统"
        case .light: "浅色"
        case .dark: "深色"
        }
    }
}

enum RKThemeColor: String, Codable, CaseIterable, Identifiable {
    case ember
    case ocean
    case violet
    case forest
    case rose

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ember: "暖橙"
        case .ocean: "海蓝"
        case .violet: "星紫"
        case .forest: "森绿"
        case .rose: "玫红"
        }
    }
}

enum RKWallpaper: String, CaseIterable, Identifiable {
    static let customID = "custom"

    case aurora
    case horizon
    case bloom
    case graphite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .aurora: "极光"
        case .horizon: "远山"
        case .bloom: "晨曦"
        case .graphite: "石墨"
        }
    }
}

enum RKDeviceProfile: String, Codable, CaseIterable, Identifiable {
    case systemDefault
    case pixel5
    case galaxyS21
    case xiaomi12

    var id: String { rawValue }

    var title: String {
        switch self {
        case .systemDefault: "Android-x86 默认"
        case .pixel5: "Google Pixel 5"
        case .galaxyS21: "Samsung Galaxy S21"
        case .xiaomi12: "小米 12"
        }
    }

    var properties: [String: String] {
        switch self {
        case .systemDefault:
            [
                "ro.product.manufacturer": "QEMU",
                "ro.product.brand": "Android-x86",
                "ro.product.model": "Standard PC (Q35 + ICH9, 2009)",
                "ro.product.device": "x86_64",
                "ro.product.name": "android_x86_64",
            ]
        case .pixel5:
            [
                "ro.product.manufacturer": "Google",
                "ro.product.brand": "google",
                "ro.product.model": "Pixel 5",
                "ro.product.device": "redfin",
                "ro.product.name": "redfin",
            ]
        case .galaxyS21:
            [
                "ro.product.manufacturer": "samsung",
                "ro.product.brand": "samsung",
                "ro.product.model": "SM-G991B",
                "ro.product.device": "o1s",
                "ro.product.name": "o1sxxx",
            ]
        case .xiaomi12:
            [
                "ro.product.manufacturer": "Xiaomi",
                "ro.product.brand": "Xiaomi",
                "ro.product.model": "2201123C",
                "ro.product.device": "cupid",
                "ro.product.name": "cupid",
            ]
        }
    }
}

enum RKSettingsError: LocalizedError {
    case virtualMachineRunning
    case unsupportedAndroidVersion
    case invalidDiskSize
    case invalidResolution
    case invalidWallpaper
    case missingDiskTool(String)
    case processFailed(String)

    var errorDescription: String? {
        switch self {
        case .virtualMachineRunning: "请先停止实例，再执行磁盘操作。"
        case .unsupportedAndroidVersion: "数据盘扩容和恢复出厂仅适用于 Android 9；Android 11 使用独立的五盘 overlay。"
        case .invalidDiskSize: "目标容量必须大于当前数据盘容量。"
        case .invalidResolution: "当前 QEMU/HVF 要求宽 × 高为 1024 的倍数，以保证 framebuffer 按 4096 字节页对齐。请选择预设或调整自定义尺寸。"
        case .invalidWallpaper: "无法读取所选图片，请选择 PNG、JPEG 或其他 macOS 支持的图片格式。"
        case .missingDiskTool(let tool): "缺少 \(tool)，请先安装 e2fsprogs。"
        case .processFailed(let message): message
        }
    }
}
