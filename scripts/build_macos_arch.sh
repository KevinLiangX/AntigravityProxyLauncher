#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT_DIR="$ROOT_DIR/launcher"
PROXY_DIR="$ROOT_DIR/tools/mitm_proxy"
OUTPUT_DIR="$ROOT_DIR/build_output"
APP_NAME="AntigravityProxyLauncher"
VERSION="$(tr -d '[:space:]' < "$PROJECT_DIR/Resources/version.txt")"
ARCH="${1:-}"

case "$ARCH" in
  x86_64)
    GOARCH="amd64"
    ;;
  arm64)
    GOARCH="arm64"
    ;;
  *)
    echo "usage: $0 <x86_64|arm64>" >&2
    exit 2
    ;;
esac

command -v xcodegen >/dev/null 2>&1 || {
  echo "error: xcodegen is required (brew install xcodegen)" >&2
  exit 1
}

APP_BUILD_DIR="$OUTPUT_DIR/$ARCH"
APP_BUNDLE="$APP_BUILD_DIR/${APP_NAME}.app"
APP_BIN="$APP_BUNDLE/Contents/MacOS/$APP_NAME"
INTERMEDIATE_DIR="$OUTPUT_DIR/intermediates/$ARCH"
PROXY_BIN="$INTERMEDIATE_DIR/mitm_proxy"

DMG_NAME="${APP_NAME}_${VERSION}-macos_${ARCH}.dmg"
ZIP_NAME="${APP_NAME}_${VERSION}-macos_${ARCH}.zip"
SUMS_NAME="SHA256SUMS-${ARCH}.txt"

echo "=== Building ${APP_NAME} v${VERSION} for macOS ${ARCH} ==="
echo "Xcode: $(xcodebuild -version | tr '\n' ' ')"
echo "Host: $(uname -m)"

rm -rf "$APP_BUILD_DIR" "$INTERMEDIATE_DIR"
rm -f "$OUTPUT_DIR/$DMG_NAME" "$OUTPUT_DIR/$ZIP_NAME" "$OUTPUT_DIR/$SUMS_NAME"
mkdir -p "$OUTPUT_DIR" "$INTERMEDIATE_DIR"

echo "[1/5] Building Go MITM proxy (${GOARCH})..."
(
  cd "$PROXY_DIR"
  GOOS=darwin GOARCH="$GOARCH" go build -trimpath -o "$PROXY_BIN" .
)
test -f "$PROXY_BIN"


echo "[2/5] Generating launcher Xcode project..."
(
  cd "$PROJECT_DIR"
  xcodegen generate
)
test -d "$PROJECT_DIR/AntigravityProxyLauncher.xcodeproj"

echo "[3/5] Building launcher (${ARCH})..."
xcodebuild \
  -project "$PROJECT_DIR/AntigravityProxyLauncher.xcodeproj" \
  -scheme AntigravityProxyLauncher \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  ARCHS="$ARCH" \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CONFIGURATION_BUILD_DIR="$APP_BUILD_DIR" \
  build

test -d "$APP_BUNDLE"
test -f "$APP_BIN"

echo "[4/5] Bundling and verifying ${ARCH} components..."
mkdir -p "$APP_BUNDLE/Contents/Resources"
cp "$PROXY_BIN" "$APP_BUNDLE/Contents/Resources/mitm_proxy"
if [ -f "$PROXY_DIR/.env" ]; then
  cp "$PROXY_DIR/.env" "$APP_BUNDLE/Contents/Resources/.env"
fi

# 资源在 xcodebuild 签名之后才拷进来，会让密封列表失效（codesign -v 报
# "a sealed resource is missing or invalid"）。拷完重签，否则这个 App 在
# 部分机器上会被判定为"已损坏"。CI 发布链路（sign_and_notarize.sh）会再签一次，
# 但本地/免公证产物必须在这里自洽。
echo "  re-signing bundle (resources changed after xcodebuild)"
codesign --force --deep --sign - "$APP_BUNDLE" >/dev/null 2>&1 || {
  echo "error: ad-hoc 重签名失败" >&2
  exit 1
}

verify_arch() {
  local file="$1"
  local arches
  arches="$(lipo -archs "$file")"
  if [ "$arches" != "$ARCH" ]; then
    echo "error: expected ${ARCH}, got '${arches}': ${file}" >&2
    exit 1
  fi
  echo "  OK: ${file} -> ${arches}"
}

verify_arch "$APP_BIN"
verify_arch "$APP_BUNDLE/Contents/Resources/mitm_proxy"

echo "[5/5] Creating drag-to-install DMG and ZIP..."
bash "$ROOT_DIR/scripts/create_dmg.sh" \
  "$APP_BUNDLE" "$APP_NAME" "$OUTPUT_DIR/$DMG_NAME"

ditto -c -k --keepParent "$APP_BUNDLE" "$OUTPUT_DIR/$ZIP_NAME"

(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > "$SUMS_NAME"
)

echo ""
echo "=== Done ==="
echo "  Architecture: $ARCH"
echo "  DMG: $OUTPUT_DIR/$DMG_NAME"
echo "  ZIP: $OUTPUT_DIR/$ZIP_NAME"
echo "  Checksums: $OUTPUT_DIR/$SUMS_NAME"
