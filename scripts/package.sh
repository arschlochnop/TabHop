#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="TabHop"
BUNDLE_ID="io.tabhop.TabHop"
VERSION="0.1.3"
ARCH="universal"
CONFIGURATION="release"
OUTPUT_DIR="$ROOT_DIR/dist"
SIGN_IDENTITY="${TABHOP_SIGN_IDENTITY:--}"
EXTRA_SWIFT_FLAGS=()

usage() {
    cat <<EOF
用法: $(basename "$0") [选项]

将 TabHop 编译并打包为 macOS .app 应用包。

选项:
  -s, --identity <证书名>      指定代码签名证书（例如 "TabHop Dev"）。
                              默认使用 ad-hoc ("-")，也可通过环境变量 TABHOP_SIGN_IDENTITY 指定。
                              提示：ad-hoc 每次重新构建都会变更签名导致辅助功能权限失效，
                              建议创建本地自签名证书并通过此参数指定。
  -a, --arch <架构>           universal（默认，arm64 + x86_64）| arm64 | x86_64
  -c, --configuration <配置>  release（默认）| debug
  -v, --version <版本号>       应用版本号，默认 0.1.3
  -o, --output <目录>          输出目录，默认 ./dist
  -h, --help                  显示帮助信息
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -s|--identity)
            SIGN_IDENTITY="$2"
            shift 2
            ;;
        -a|--arch)
            ARCH="$2"
            shift 2
            ;;
        -c|--configuration)
            CONFIGURATION="$2"
            shift 2
            ;;
        -v|--version)
            VERSION="$2"
            shift 2
            ;;
        -o|--output)
            OUTPUT_DIR="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "未知参数: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ -n "${TABHOP_SWIFT_DISABLE_SANDBOX:-}" ]]; then
    EXTRA_SWIFT_FLAGS+=(--disable-sandbox)
fi

if [[ "$SIGN_IDENTITY" != "-" ]]; then
    if ! security find-identity -v -p codesigning | grep -Fq "\"$SIGN_IDENTITY\""; then
        echo "错误：在钥匙串中未找到代码签名证书 \"$SIGN_IDENTITY\"。" >&2
        echo "请先参照 README 在“钥匙串访问 → 证书助理 → 创建证书”创建该代码签名证书，" >&2
        echo "或不传 --identity 先使用 ad-hoc 签名进行本地构建。" >&2
        exit 1
    fi
fi

TMP_WORK="$(mktemp -d)"
trap 'rm -rf "$TMP_WORK"' EXIT

build_arch_to() {
    local target_arch="$1"
    local dest_path="$2"
    local scratch_dir="$ROOT_DIR/.build/pkg-$target_arch"

    echo "==> 编译 $APP_NAME ($CONFIGURATION, $target_arch)..."
    swift build \
        --package-path "$ROOT_DIR" \
        --scratch-path "$scratch_dir" \
        -c "$CONFIGURATION" \
        --arch "$target_arch" \
        ${EXTRA_SWIFT_FLAGS[@]+"${EXTRA_SWIFT_FLAGS[@]}"}

    local bin_dir
    bin_dir="$(swift build \
        --package-path "$ROOT_DIR" \
        --scratch-path "$scratch_dir" \
        -c "$CONFIGURATION" \
        --arch "$target_arch" \
        ${EXTRA_SWIFT_FLAGS[@]+"${EXTRA_SWIFT_FLAGS[@]}"} \
        --show-bin-path)"

    local built_bin="$bin_dir/$APP_NAME"
    if [[ ! -x "$built_bin" ]]; then
        echo "错误：未找到编译产物 $built_bin" >&2
        exit 1
    fi
    cp "$built_bin" "$dest_path"
}

mkdir -p "$OUTPUT_DIR"
STAGING_APP="$TMP_WORK/$APP_NAME.app"
FINAL_APP="$OUTPUT_DIR/$APP_NAME.app"
mkdir -p "$STAGING_APP/Contents/MacOS" "$STAGING_APP/Contents/Resources"

case "$ARCH" in
    universal)
        build_arch_to arm64 "$TMP_WORK/$APP_NAME-arm64"
        build_arch_to x86_64 "$TMP_WORK/$APP_NAME-x86_64"
        echo "==> 使用 lipo 合并通用二进制 (arm64 + x86_64)..."
        lipo -create \
            "$TMP_WORK/$APP_NAME-arm64" \
            "$TMP_WORK/$APP_NAME-x86_64" \
            -output "$STAGING_APP/Contents/MacOS/$APP_NAME"
        ;;
    arm64|x86_64)
        build_arch_to "$ARCH" "$STAGING_APP/Contents/MacOS/$APP_NAME"
        ;;
    *)
        echo "不支持的架构: $ARCH（可选：universal, arm64, x86_64）" >&2
        exit 1
        ;;
esac

chmod +x "$STAGING_APP/Contents/MacOS/$APP_NAME"

echo "==> 生成应用图标 AppIcon.icns..."
TMP_ICONSET="$TMP_WORK/TabHop.iconset"
swift "$ROOT_DIR/scripts/generate_icon.swift" "$TMP_ICONSET"
iconutil -c icns "$TMP_ICONSET" -o "$STAGING_APP/Contents/Resources/AppIcon.icns"

echo "==> 写入 Info.plist..."
cat > "$STAGING_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>$APP_NAME</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>LSMinimumSystemVersion</key>
    <string>26.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

echo "==> 对 $APP_NAME.app 签名 (identity: $SIGN_IDENTITY)..."
if [[ "$SIGN_IDENTITY" == "-" ]]; then
    codesign --force --deep --sign - "$STAGING_APP"
    echo "提示：当前为 ad-hoc 签名，重新构建后辅助功能权限会失效。可使用 --identity \"证书名\" 保持权限稳定。"
else
    codesign --force --deep --timestamp=none --sign "$SIGN_IDENTITY" "$STAGING_APP"
fi

echo "==> 校验构建产物..."
lipo -info "$STAGING_APP/Contents/MacOS/$APP_NAME"
codesign --verify --deep --strict "$STAGING_APP"

rm -rf "$FINAL_APP"
mv "$STAGING_APP" "$FINAL_APP"

ZIP_NAME="${APP_NAME}-v${VERSION}-macOS-${ARCH}.zip"
ZIP_PATH="$OUTPUT_DIR/$ZIP_NAME"
SHA_PATH="${ZIP_PATH}.sha256"

echo "==> 生成 Release 压缩包与 SHA-256 校验文件..."
rm -f "$ZIP_PATH" "$SHA_PATH"
ditto -c -k --sequesterRsrc --keepParent "$FINAL_APP" "$ZIP_PATH"
(cd "$OUTPUT_DIR" && shasum -a 256 "$ZIP_NAME" > "$(basename "$SHA_PATH")")

echo "完成: $FINAL_APP"
echo "压缩包: $ZIP_PATH"
echo "校验和: $SHA_PATH ($(cat "$SHA_PATH"))"
