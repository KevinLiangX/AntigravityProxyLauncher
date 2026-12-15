#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$(dirname "$0")/../launcher" && pwd)"
OUTPUT_DIR="$(cd "$(dirname "$0")/../build_output" && pwd)"
APP_NAME="AntigravityProxyLauncher"
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION=$(cat "$(dirname "$0")/../launcher/Resources/version.txt" | tr -d '[:space:]')
DERIVED_BASE="$HOME/Library/Developer/Xcode/DerivedData"

echo "=== Building AntigravityProxyLauncher v${VERSION} ==="

# --- Step 0: 同步 Xcode 工程 ---
# launcher/project.yml 是唯一事实来源，*.xcodeproj 被 .gitignore 忽略。
# 新增/删除源文件后必须重新生成：否则 xcodebuild 拿着旧文件列表照样 BUILD SUCCEEDED，
# 却编出一个「成功但内容过期」的包（实测踩过：新源文件没编进去，UI 还是上一版）。
if command -v xcodegen >/dev/null 2>&1; then
  echo "[0/4] xcodegen generate（project.yml → .xcodeproj）"
  (cd "$PROJECT_DIR" && xcodegen generate --quiet)
else
  echo "[0/4] 未安装 xcodegen，沿用现有 .xcodeproj（新增源文件需手动登记到工程）"
fi

# --- Step 1.5: Build Go Proxy ---
echo "[1/4] Building Go MITM Proxy (universal)..."
PROXY_DIR="$PROJECT_DIR/../tools/mitm_proxy"
cd "$PROXY_DIR"
GOOS=darwin GOARCH=arm64 go build -o mitm_proxy_arm64 .
GOOS=darwin GOARCH=amd64 go build -o mitm_proxy_x86_64 .
lipo -create mitm_proxy_arm64 mitm_proxy_x86_64 -output mitm_proxy
rm mitm_proxy_arm64 mitm_proxy_x86_64
echo "  Proxy: $(lipo -info mitm_proxy | head -1)"

# 删除上一次的产物：xcodebuild 只做增量拷贝，**不会**清掉已从 Resources 里删掉的文件。
# 不清理的话，删掉的 dylib / entitlements / oauth json 会一直躺在包里被打进 DMG。
rm -rf "$OUTPUT_DIR/arm64" "$OUTPUT_DIR/x86_64"

# --- Step 2: Build app for arm64 ---
echo "[2/4] Building app for arm64..."
cd "$PROJECT_DIR"
xcodebuild -project AntigravityProxyLauncher.xcodeproj -scheme AntigravityProxyLauncher \
  -configuration Release -arch arm64 \
  MARKETING_VERSION="$VERSION" \
  CONFIGURATION_BUILD_DIR="$OUTPUT_DIR/arm64" \
  build 2>&1 | grep -E "BUILD|error" || true

# --- Step 3: Build app for x86_64 ---
echo "[3/4] Building app for x86_64..."
xcodebuild -project AntigravityProxyLauncher.xcodeproj -scheme AntigravityProxyLauncher \
  -configuration Release -arch x86_64 \
  MARKETING_VERSION="$VERSION" \
  CONFIGURATION_BUILD_DIR="$OUTPUT_DIR/x86_64" \
  build 2>&1 | grep -E "BUILD|error" || true

# --- Step 4: Create universal binary ---
echo "[3.5/4] Creating universal binary..."
UNIVERSAL_APP="$OUTPUT_DIR/${APP_NAME}.app"
rm -rf "$UNIVERSAL_APP"

# Copy arm64 app as base
cp -R "$OUTPUT_DIR/arm64/${APP_NAME}.app" "$UNIVERSAL_APP"

# Merge main executable
ARM64_BIN="$OUTPUT_DIR/arm64/${APP_NAME}.app/Contents/MacOS/${APP_NAME}"
X86_BIN="$OUTPUT_DIR/x86_64/${APP_NAME}.app/Contents/MacOS/${APP_NAME}"
UNIVERSAL_BIN="$UNIVERSAL_APP/Contents/MacOS/${APP_NAME}"

lipo -create "$ARM64_BIN" "$X86_BIN" -output "$UNIVERSAL_BIN"
echo "  App binary: $(lipo -info "$UNIVERSAL_BIN")"

# Merge all nested dylibs (debug.dylib, preview.dylib, etc.)
for dylib in "$UNIVERSAL_APP/Contents/MacOS/"*.dylib; do
    dylib_name=$(basename "$dylib")
    arm64_dylib="$OUTPUT_DIR/arm64/${APP_NAME}.app/Contents/MacOS/$dylib_name"
    x86_dylib="$OUTPUT_DIR/x86_64/${APP_NAME}.app/Contents/MacOS/$dylib_name"
    if [ -f "$arm64_dylib" ] && [ -f "$x86_dylib" ]; then
        lipo -create "$arm64_dylib" "$x86_dylib" -output "$dylib"
        echo "  $dylib_name: universal"
    fi
done

# Update the bundled resources
cp "$PROXY_DIR/mitm_proxy" "$UNIVERSAL_APP/Contents/Resources/mitm_proxy"
cp "$PROXY_DIR/.env" "$UNIVERSAL_APP/Contents/Resources/.env"

# 上面这两行发生在 xcodebuild 签名**之后**，会直接破坏密封资源列表：
# 结果就是 codesign -v 报 "a sealed resource is missing or invalid"，
# 部分 macOS 上双击会变成"应用已损坏"。所以拷完必须重签。
echo "  re-signing bundle (resources changed after xcodebuild)"
codesign --force --deep --sign - "$UNIVERSAL_APP" >/dev/null 2>&1 || {
    echo "error: ad-hoc 重签名失败" >&2
    exit 1
}
codesign --verify --deep --strict "$UNIVERSAL_APP" || {
    echo "error: 重签名后密封校验仍失败" >&2
    exit 1
}

# --- Step 5: Package ---
echo "[4/4] Creating drag-to-install DMG and ZIP..."
DMG_NAME="${APP_NAME}_${VERSION}-macos_x86_64_arm64.dmg"
ZIP_NAME="${APP_NAME}_${VERSION}-macos_x86_64_arm64.zip"

# Remove old packages
rm -f "$OUTPUT_DIR/$DMG_NAME" "$OUTPUT_DIR/$ZIP_NAME"

# Create styled drag-to-install DMG (App + Applications alias)
bash "$SCRIPT_DIR/create_dmg.sh" \
  "$UNIVERSAL_APP" "$APP_NAME" "$OUTPUT_DIR/$DMG_NAME"

# Create ZIP
cd "$OUTPUT_DIR"
ditto -c -k --keepParent "${APP_NAME}.app" "$ZIP_NAME"

echo ""
echo "=== Done ==="
echo "  Universal binary: $(lipo -info "$UNIVERSAL_BIN")"
echo "  DMG: $OUTPUT_DIR/$DMG_NAME ($(du -sh "$OUTPUT_DIR/$DMG_NAME" | cut -f1))"
echo "  ZIP: $OUTPUT_DIR/$ZIP_NAME ($(du -sh "$OUTPUT_DIR/$ZIP_NAME" | cut -f1))"
