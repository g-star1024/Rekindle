#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
LAUNCHER_DIR="$ROOT_DIR/launcher"
BUILD_DIR="$LAUNCHER_DIR/build"
OUTPUT_DIR="$ROOT_DIR/app/Sources/Rekindle/Resources"
OUTPUT_APK="$OUTPUT_DIR/RekindleLauncher.apk"

SDK_ROOT="/Users/huluobo/Library/Android/sdk"
ANDROID_JAR="$SDK_ROOT/platforms/android-34/android.jar"
BUILD_TOOLS="$SDK_ROOT/build-tools/34.0.0"
AAPT="$BUILD_TOOLS/aapt"
D8="$BUILD_TOOLS/d8"
ZIPALIGN="$BUILD_TOOLS/zipalign"
APKSIGNER="$BUILD_TOOLS/apksigner"
KEYSTORE="/Users/huluobo/.android/debug.keystore"
JAVAC="$(command -v javac)"
JAR="$(dirname "$JAVAC")/jar"

for required_file in "$ANDROID_JAR" "$AAPT" "$D8" "$ZIPALIGN" "$APKSIGNER" "$KEYSTORE" "$JAR"; do
    if [[ ! -f "$required_file" ]]; then
        printf '缺少构建依赖：%s\n' "$required_file" >&2
        exit 1
    fi
done

rm -rf "$BUILD_DIR"
mkdir -p "$BUILD_DIR/classes" "$BUILD_DIR/dex" "$OUTPUT_DIR"

UNSIGNED_APK="$BUILD_DIR/RekindleLauncher-unsigned.apk"
ALIGNED_APK="$BUILD_DIR/RekindleLauncher-aligned.apk"
SIGNED_APK="$BUILD_DIR/RekindleLauncher-signed.apk"
CLASSES_JAR="$BUILD_DIR/classes.jar"

"$AAPT" package -f \
    -M "$LAUNCHER_DIR/AndroidManifest.xml" \
    -I "$ANDROID_JAR" \
    -F "$UNSIGNED_APK"

"$JAVAC" -encoding UTF-8 -source 8 -target 8 \
    -bootclasspath "$ANDROID_JAR" \
    -d "$BUILD_DIR/classes" \
    "$LAUNCHER_DIR/src/cc/rekindle/launcher/MainActivity.java"

"$JAR" cf "$CLASSES_JAR" -C "$BUILD_DIR/classes" .
"$D8" --lib "$ANDROID_JAR" --min-api 23 --output "$BUILD_DIR/dex" "$CLASSES_JAR"
(
    cd "$BUILD_DIR/dex"
    "$AAPT" add "$UNSIGNED_APK" classes.dex
)

"$ZIPALIGN" -f 4 "$UNSIGNED_APK" "$ALIGNED_APK"
"$APKSIGNER" sign \
    --ks "$KEYSTORE" \
    --ks-key-alias androiddebugkey \
    --ks-pass pass:android \
    --key-pass pass:android \
    --out "$SIGNED_APK" \
    "$ALIGNED_APK"

cp "$SIGNED_APK" "$OUTPUT_APK"
"$APKSIGNER" verify --verbose "$OUTPUT_APK"
"$AAPT" dump badging "$OUTPUT_APK"
