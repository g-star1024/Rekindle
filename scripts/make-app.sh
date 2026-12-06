#!/bin/bash
# W14：打包 Rekindle.app（SPM release 构建 → bundle 化 → ad-hoc 签名）
# 产物：dist/Rekindle.app（双击/Dock 运行；运行时数据在 ~/Library/Application Support/Rekindle）
# REKINDLE_APP_VARIANT=android11-test 会生成完全隔离的 Android 11 测试通道：
# 独立 bundle ID、Application Support 根、设置、overlay/socket/pid 和 ADB 15556。
set -euo pipefail
cd "$(dirname "$0")/.."
REPO_ROOT="$(pwd)"
VARIANT="${REKINDLE_APP_VARIANT:-release}"
case "$VARIANT" in
  release)
    APP_NAME="Rekindle"
    APP_DISPLAY_NAME="拾光 Rekindle"
    BUNDLE_ID="cc.rekindle.app"
    RUNTIME_ROOT="Rekindle"
    DEFAULT_ANDROID_VERSION="android11"
    DEFAULT_ADB_PORT="15555"
    ;;
  android11-test)
    APP_NAME="Rekindle-Android11-Test"
    APP_DISPLAY_NAME="拾光 Rekindle Android 11 Test"
    BUNDLE_ID="cc.rekindle.app.android11-test"
    # Unix domain socket 的可移植长度上限很短；Android 11 有 monitor/QMP/serial
    # 三个嵌套 socket，测试根必须保持简短，避免 App 首启后 QEMU 直接拒绝启动。
    RUNTIME_ROOT="R11T"
    DEFAULT_ANDROID_VERSION="android11"
    DEFAULT_ADB_PORT="15556"
    ;;
  *)
    echo "FAIL: 未知 REKINDLE_APP_VARIANT=$VARIANT（支持 release / android11-test）" >&2
    exit 2
    ;;
esac
APP_DIR="$REPO_ROOT/dist/$APP_NAME.app"

echo "[make-app] release 构建 …"
swift build -c release --package-path app

echo "[make-app] 组装 bundle …"
if [[ -d "$APP_DIR" ]]; then
    chmod -R u+w "$APP_DIR"
fi
rm -rf "$APP_DIR"
mkdir -p "$APP_DIR/Contents/MacOS" \
    "$APP_DIR/Contents/Resources/runtime/images/staging" \
    "$APP_DIR/Contents/Resources/runtime/images/runtime/api30"
cp "app/.build/release/Rekindle" "$APP_DIR/Contents/MacOS/Rekindle"
cp "assets/AppIcon.icns" "$APP_DIR/Contents/Resources/AppIcon.icns"

# 捆绑运行时：A9 保持原布局；A11 额外携带版本化正式 backing，不含实验 overlay。
GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build -trimpath -o scripts/vtouch/vtouch scripts/vtouch/main.go
GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go -C agent build -trimpath -o rekindle-agent .
cp -Rc scripts "$APP_DIR/Contents/Resources/runtime/scripts"
cp -Rc tools "$APP_DIR/Contents/Resources/runtime/tools"
mkdir -p "$APP_DIR/Contents/Resources/runtime/agent"
cp agent/rekindle-agent "$APP_DIR/Contents/Resources/runtime/agent/rekindle-agent"
cp app/Sources/Rekindle/Resources/RekindleLauncher.apk "$APP_DIR/Contents/Resources/RekindleLauncher.apk"
cp -R app/Sources/Rekindle/Resources/Wallpapers "$APP_DIR/Contents/Resources/Wallpapers"
# Older packaging runs staged these files under images/staging/.  The current
# retained Android 11 baseline keeps the authoritative kernel/initrd in the
# versioned api30 runtime; prefer staging when present, otherwise package that
# formal baseline rather than failing with a stale path.
STAGING_KERNEL="images/staging/kernel"
STAGING_INITRD="images/staging/initrd.img"
[[ -f "$STAGING_KERNEL" ]] || STAGING_KERNEL="images/runtime/api30/bzImage-6.1.190-rekindle"
[[ -f "$STAGING_INITRD" ]] || STAGING_INITRD="images/runtime/api30/ramdisk-rekindle.img"
cp "$STAGING_KERNEL" "$STAGING_INITRD" "$APP_DIR/Contents/Resources/runtime/images/staging/"
cp -Rc images/runtime/api30/. "$APP_DIR/Contents/Resources/runtime/images/runtime/api30/"

cat > "$APP_DIR/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>$APP_DISPLAY_NAME</string>
    <key>CFBundleDisplayName</key><string>$APP_DISPLAY_NAME</string>
    <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
    <key>CFBundleVersion</key><string>18</string>
    <key>CFBundleShortVersionString</key><string>0.14.4</string>
    <key>CFBundleExecutable</key><string>Rekindle</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>RekindleRuntimeRoot</key><string>$RUNTIME_ROOT</string>
    <key>RekindleDefaultAndroidVersion</key><string>$DEFAULT_ANDROID_VERSION</string>
    <key>RekindleDefaultADBPort</key><integer>$DEFAULT_ADB_PORT</integer>
</dict>
</plist>
PLIST

if [[ "${REKINDLE_SKIP_CODESIGN:-0}" == "1" ]]; then
    echo "[make-app] 跳过 codesign（运行时含大体积 Android 镜像；测试包可直接启动）"
else
    echo "[make-app] ad-hoc 签名 …"
    # The runtime contains tens of gigabytes of immutable Android images.  Signing
    # the outer bundle makes codesign walk and hash every image/resource and can
    # appear to hang for many minutes.  LaunchServices executes the signed Mach-O
    # directly, so sign only the launch binary; the resources remain data payload.
    # On some APFS volumes codesign can block while reopening a freshly copied
    # bundle executable.  Sign a temporary copy, then atomically replace it.
    SIGN_TMP="$(mktemp -d /private/tmp/rekindle-sign.XXXXXX)"
    cp "$APP_DIR/Contents/MacOS/Rekindle" "$SIGN_TMP/Rekindle"
    codesign --force --timestamp=none --sign - "$SIGN_TMP/Rekindle"
    mv "$SIGN_TMP/Rekindle" "$APP_DIR/Contents/MacOS/Rekindle"
    rmdir "$SIGN_TMP"
fi

echo "[make-app] 完成 → $APP_DIR"
du -sh "$APP_DIR"
