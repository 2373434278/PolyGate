#!/usr/bin/env bash
# Build a universal (arm64 + x86_64) PolyGate.app, zip archive, and macOS installer package.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="PolyGate"
MIN_MACOS="14.0"
ARM_TRIPLE="arm64-apple-macosx${MIN_MACOS}"
X86_TRIPLE="x86_64-apple-macosx${MIN_MACOS}"

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '==> %s\n' "$*"
}

usage() {
  cat <<EOF
Build a universal PolyGate.app, zip archive, and installer package (.pkg) for macOS 14+.

Usage: $(basename "$0") [options]

Options:
  --version <version>  Override CFBundleShortVersionString (default: Support/Info.plist)
  --build <number>     Override CFBundleVersion (default: Support/Info.plist)
  --output <dir>       Output directory (default: <repo>/dist)
  --skip-build         Reuse existing SwiftPM release builds
  -h, --help           Show this help

Outputs:
  <output>/PolyGate.app
  <output>/PolyGate-<version>-macos-universal.zip
  <output>/PolyGate-<version>-macos-universal.pkg
  <output>/SHA256SUMS.txt

Environment:
  POLYGATE_CODESIGN_IDENTITY  Code signing identity for the app (default: "-", ad-hoc)
  POLYGATE_PKG_SIGN_IDENTITY  Installer signing identity passed to productbuild (default: unsigned)
  POLYGATE_NOTARY_PROFILE     notarytool keychain profile; when set, notarize and staple the app
EOF
}

VERSION=""
BUILD_NUMBER=""
OUTPUT_DIR=""
SKIP_BUILD=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --build)
      [[ $# -ge 2 ]] || die "--build requires a value"
      BUILD_NUMBER="$2"
      shift 2
      ;;
    --output)
      [[ $# -ge 2 ]] || die "--output requires a value"
      OUTPUT_DIR="$2"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=true
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      die "unknown option: $1 (use --help for usage)"
      ;;
  esac
done

[[ "$(uname -s)" == "Darwin" ]] || die "packaging requires macOS (needs lipo, ditto and codesign)"

for tool in swift lipo ditto codesign pkgbuild productbuild shasum plutil; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required command: $tool"
done

CODESIGN_IDENTITY="${POLYGATE_CODESIGN_IDENTITY:--}"
PKG_SIGN_IDENTITY="${POLYGATE_PKG_SIGN_IDENTITY:-}"
NOTARY_PROFILE="${POLYGATE_NOTARY_PROFILE:-}"
if [[ -n "$NOTARY_PROFILE" && "$CODESIGN_IDENTITY" == "-" ]]; then
  die "POLYGATE_NOTARY_PROFILE requires a non-ad-hoc POLYGATE_CODESIGN_IDENTITY."
fi
if [[ -n "$NOTARY_PROFILE" && -z "$PKG_SIGN_IDENTITY" ]]; then
  printf 'Warning: POLYGATE_NOTARY_PROFILE is set but POLYGATE_PKG_SIGN_IDENTITY is empty; the installer package will not be notarized.\n' >&2
fi

PLIST="$ROOT/Support/Info.plist"
[[ -f "$PLIST" ]] || die "missing Info.plist: $PLIST"
LICENSE="$ROOT/LICENSE"
[[ -f "$LICENSE" ]] || die "missing license file: $LICENSE"

DEFAULT_VERSION="$(plutil -extract CFBundleShortVersionString raw "$PLIST")"
DEFAULT_BUILD="$(plutil -extract CFBundleVersion raw "$PLIST")"
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw "$PLIST")"
[[ -n "$BUNDLE_ID" ]] || die "missing CFBundleIdentifier in $PLIST"
printf '%s' "$BUNDLE_ID" | grep -Eq '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$' \
  || die "invalid CFBundleIdentifier: $BUNDLE_ID (expected a reverse-DNS identifier)"
VERSION="${VERSION:-$DEFAULT_VERSION}"
BUILD_NUMBER="${BUILD_NUMBER:-$DEFAULT_BUILD}"
OUTPUT_DIR="${OUTPUT_DIR:-$ROOT/dist}"

printf '%s' "$VERSION" | grep -Eq '^[0-9]+(\.[0-9]+)*([.-][0-9A-Za-z]+)*$' \
  || die "invalid version: $VERSION (expected a numeric version such as 0.1.0)"
printf '%s' "$BUILD_NUMBER" | grep -Eq '^[0-9]+$' \
  || die "invalid build number: $BUILD_NUMBER (expected digits only)"

mkdir -p "$OUTPUT_DIR"
OUTPUT_DIR="$(cd "$OUTPUT_DIR" && pwd)"

cd "$ROOT"

if [[ "$SKIP_BUILD" == true ]]; then
  printf 'Warning: --skip-build reuses existing release binaries without verifying they match the current source revision.\n' >&2
fi

if [[ "$SKIP_BUILD" == false ]]; then
  info "Building release binary for arm64 ($ARM_TRIPLE)"
  swift build -c release --product "$APP_NAME" --triple "$ARM_TRIPLE"

  info "Building release binary for x86_64 ($X86_TRIPLE)"
  swift build -c release --product "$APP_NAME" --triple "$X86_TRIPLE"
fi

ARM_BIN_DIR="$(swift build -c release --triple "$ARM_TRIPLE" --show-bin-path)"
X86_BIN_DIR="$(swift build -c release --triple "$X86_TRIPLE" --show-bin-path)"
ARM_BINARY="$ARM_BIN_DIR/$APP_NAME"
X86_BINARY="$X86_BIN_DIR/$APP_NAME"

[[ -x "$ARM_BINARY" ]] || die "missing arm64 release binary: $ARM_BINARY"
[[ -x "$X86_BINARY" ]] || die "missing x86_64 release binary: $X86_BINARY"

STAGE="$(mktemp -d "${OUTPUT_DIR}/.package-stage.XXXXXX")"
OUTPUT_APP="$OUTPUT_DIR/${APP_NAME}.app"
OLD_APP=""
cleanup() {
  local keep_stage=false
  if [[ -n "$OLD_APP" && ( -e "$OLD_APP" || -L "$OLD_APP" ) && ! -e "$OUTPUT_APP" && ! -L "$OUTPUT_APP" ]]; then
    if ! mv "$OLD_APP" "$OUTPUT_APP" 2>/dev/null; then
      printf 'error: could not restore the previous app; it remains at %s\n' "$OLD_APP" >&2
      keep_stage=true
    fi
  fi
  if [[ "$keep_stage" == false ]]; then
    rm -rf "$STAGE"
  fi
}
trap cleanup EXIT

APP="$STAGE/$APP_NAME.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

info "Creating universal executable"
lipo -create "$ARM_BINARY" "$X86_BINARY" -output "$APP/Contents/MacOS/$APP_NAME"
chmod 755 "$APP/Contents/MacOS/$APP_NAME"

ARCHS="$(lipo -archs "$APP/Contents/MacOS/$APP_NAME")"
case "$ARCHS" in
  *arm64*) ;;
  *) die "universal binary is missing arm64 (found: $ARCHS)" ;;
esac
case "$ARCHS" in
  *x86_64*) ;;
  *) die "universal binary is missing x86_64 (found: $ARCHS)" ;;
esac

info "Copying SwiftPM resource bundles"
list_resource_bundles() {
  local dir="$1"
  local bundle
  for bundle in "$dir"/*.bundle; do
    [[ -d "$bundle" ]] || continue
    basename "$bundle"
  done | sort
}
ARM_BUNDLES="$(list_resource_bundles "$ARM_BIN_DIR")"
X86_BUNDLES="$(list_resource_bundles "$X86_BIN_DIR")"
if [[ "$ARM_BUNDLES" != "$X86_BUNDLES" ]]; then
  die "resource bundles differ between arm64 and x86_64 builds (arm64: [${ARM_BUNDLES//$'\n'/, }]; x86_64: [${X86_BUNDLES//$'\n'/, }])"
fi
BUNDLE_COUNT=0
for bundle in "$ARM_BIN_DIR"/*.bundle; do
  [[ -d "$bundle" ]] || continue
  ditto "$bundle" "$APP/Contents/Resources/$(basename "$bundle")"
  BUNDLE_COUNT=$((BUNDLE_COUNT + 1))
done
[[ "$BUNDLE_COUNT" -gt 0 ]] || die "no SwiftPM resource bundles found next to $ARM_BINARY"

cp "$PLIST" "$APP/Contents/Info.plist"
plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$BUILD_NUMBER" "$APP/Contents/Info.plist"

info "Signing app bundle (identity: ${CODESIGN_IDENTITY})"
if [[ "$CODESIGN_IDENTITY" != "-" && -z "$NOTARY_PROFILE" ]]; then
  printf 'Warning: the app is signed with a non-ad-hoc identity; notarization requires POLYGATE_NOTARY_PROFILE.\n' >&2
fi
for nested in "$APP/Contents/Resources"/*.bundle; do
  [[ -e "$nested" ]] || continue
  if [[ "$CODESIGN_IDENTITY" != "-" ]]; then
    codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$nested" >/dev/null
  else
    codesign --force --sign "$CODESIGN_IDENTITY" "$nested" >/dev/null
  fi
done
if [[ "$CODESIGN_IDENTITY" != "-" ]]; then
  codesign --force --options runtime --timestamp --sign "$CODESIGN_IDENTITY" "$APP" >/dev/null
else
  codesign --force --sign "$CODESIGN_IDENTITY" "$APP" >/dev/null
fi
codesign --verify --deep --strict "$APP"

if [[ -n "$NOTARY_PROFILE" ]]; then
  info "Submitting app bundle for notarization"
  command -v xcrun >/dev/null 2>&1 || die "missing required command: xcrun (required for notarization)"
  NOTARY_ZIP="$STAGE/${APP_NAME}-notarize.zip"
  ditto -c -k --sequesterRsrc --keepParent "$APP" "$NOTARY_ZIP"
  NOTARY_LOG="$STAGE/notarytool.log"
  if ! xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$NOTARY_LOG"; then
    die "notarization submission failed."
  fi
  grep -q 'status: Accepted' "$NOTARY_LOG" || die "notarization was not accepted."
  xcrun stapler staple "$APP"
  xcrun stapler validate "$APP"
fi

ZIP_NAME="${APP_NAME}-${VERSION}-macos-universal.zip"
ZIP_PATH="$STAGE/$ZIP_NAME"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"

info "Building installer package"
PKG_NAME="${APP_NAME}-${VERSION}-macos-universal.pkg"
PKG_PATH="$STAGE/$PKG_NAME"
COMPONENT_NAME="${APP_NAME}-component.pkg"
COMPONENT_PKG="$STAGE/$COMPONENT_NAME"

pkgbuild --component "$APP" \
  --install-location "/Applications" \
  --identifier "$BUNDLE_ID" \
  --version "$VERSION" \
  "$COMPONENT_PKG"

PKG_RESOURCES="$STAGE/pkg-resources"
mkdir -p "$PKG_RESOURCES"
cp "$LICENSE" "$PKG_RESOURCES/LICENSE.txt"

cat > "$PKG_RESOURCES/welcome.html" <<EOF
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<style>
body { font-family: -apple-system, "PingFang SC", "Helvetica Neue", sans-serif; font-size: 13px; line-height: 1.6; color: #1d1d1f; margin: 0; }
h1 { font-size: 22px; margin: 0 0 12px; }
h2 { font-size: 14px; margin: 18px 0 6px; color: #555; }
p, li { margin: 6px 0; }
ul { margin: 6px 0 6px 18px; padding: 0; }
.en { color: #4a5568; border-top: 1px solid #d8dee6; margin-top: 16px; padding-top: 12px; }
</style>
</head>
<body>
<h1>安装 ${APP_NAME} ${VERSION}</h1>
<p>此安装程序会将 <strong>${APP_NAME}.app</strong> 安装到 <strong>/Applications</strong>（通用二进制：Apple Silicon 与 Intel）。</p>
<p>PolyGate 是本机 MCP 网关与多 Agent 工作台：外部 MCP 客户端通过受 Bearer Token 保护的 <code>/mcp</code> 入口调用已登记的 ACP Agent，权限审批在桌面端逐次确认。</p>
<h2>安装前</h2>
<ul>
  <li>需要 macOS 14.0 或更高版本。</li>
  <li>至少准备一个本机 ACP Agent（可在应用内「联网资源库」查看安装方式）。</li>
</ul>
<p class="en"><strong>English:</strong> This installer places PolyGate.app in /Applications. It requires macOS 14.0 or later on Apple Silicon or Intel.</p>
</body>
</html>
EOF

cat > "$PKG_RESOURCES/conclusion.html" <<EOF
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<style>
body { font-family: -apple-system, "PingFang SC", "Helvetica Neue", sans-serif; font-size: 13px; line-height: 1.6; color: #1d1d1f; margin: 0; }
h1 { font-size: 22px; margin: 0 0 12px; }
p { margin: 6px 0; }
.en { color: #4a5568; border-top: 1px solid #d8dee6; margin-top: 16px; padding-top: 12px; }
</style>
</head>
<body>
<h1>安装完成</h1>
<p>${APP_NAME} ${VERSION} 已安装到 <strong>/Applications/${APP_NAME}.app</strong>。</p>
<p>首次启动后，在「设置」中查看本机网关（默认 <code>127.0.0.1:7432</code>）与 MCP 配置；在「Agents」中添加或确认 ACP Agent 命令。</p>
<p class="en"><strong>English:</strong> PolyGate ${VERSION} has been installed in /Applications. Launch it to configure the gateway and your local ACP Agents.</p>
</body>
</html>
EOF

DIST_XML="$STAGE/Distribution.xml"
cat > "$DIST_XML" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<installer-gui-script minSpecVersion="2">
    <title>${APP_NAME} ${VERSION}</title>
    <organization>${BUNDLE_ID}</organization>
    <domains enable_anywhere="false" enable_currentUserHome="false" enable_localSystem="true"/>
    <options customize="never" require-scripts="false" hostArchitectures="arm64,x86_64"/>
    <welcome file="welcome.html" mime-type="text/html"/>
    <license file="LICENSE.txt" mime-type="text/plain"/>
    <conclusion file="conclusion.html" mime-type="text/html"/>
    <choices-outline>
        <line choice="default">
            <line choice="${BUNDLE_ID}"/>
        </line>
    </choices-outline>
    <choice id="default"/>
    <choice id="${BUNDLE_ID}" visible="false">
        <pkg-ref id="${BUNDLE_ID}"/>
    </choice>
    <pkg-ref id="${BUNDLE_ID}" version="${VERSION}" onConclusion="none">${COMPONENT_NAME}</pkg-ref>
</installer-gui-script>
EOF

if [[ "$CODESIGN_IDENTITY" != "-" && -z "$PKG_SIGN_IDENTITY" ]]; then
  printf 'Warning: POLYGATE_PKG_SIGN_IDENTITY is not set; the installer package will be unsigned.\n' >&2
fi
PRODUCTBUILD_ARGS=(
  --distribution "$DIST_XML"
  --resources "$PKG_RESOURCES"
  --package-path "$STAGE"
)
if [[ -n "$PKG_SIGN_IDENTITY" ]]; then
  PRODUCTBUILD_ARGS+=(--sign "$PKG_SIGN_IDENTITY")
fi
productbuild "${PRODUCTBUILD_ARGS[@]}" "$PKG_PATH"

if [[ -n "$PKG_SIGN_IDENTITY" && -n "$NOTARY_PROFILE" ]]; then
  info "Submitting installer package for notarization"
  command -v xcrun >/dev/null 2>&1 || die "missing required command: xcrun (required for notarization)"
  NOTARY_PKG_LOG="$STAGE/notarytool-pkg.log"
  if ! xcrun notarytool submit "$PKG_PATH" --keychain-profile "$NOTARY_PROFILE" --wait | tee "$NOTARY_PKG_LOG"; then
    die "installer package notarization submission failed."
  fi
  grep -q 'status: Accepted' "$NOTARY_PKG_LOG" || die "installer package notarization was not accepted."
  xcrun stapler staple "$PKG_PATH"
  xcrun stapler validate "$PKG_PATH"
fi

info "Publishing artifacts to $OUTPUT_DIR"
NEW_OUTPUT_APP="$STAGE/install/${APP_NAME}.app"
mkdir -p "$STAGE/install" "$STAGE/previous"
ditto "$APP" "$NEW_OUTPUT_APP"
OLD_APP="$STAGE/previous/${APP_NAME}.app"
if [[ -e "$OUTPUT_APP" || -L "$OUTPUT_APP" ]]; then
  mv "$OUTPUT_APP" "$OLD_APP"
fi
if ! mv "$NEW_OUTPUT_APP" "$OUTPUT_APP"; then
  if [[ -e "$OLD_APP" || -L "$OLD_APP" ]]; then
    if ! mv "$OLD_APP" "$OUTPUT_APP"; then
      printf 'error: could not restore the previous app; it remains at %s\n' "$OLD_APP" >&2
    fi
    die "could not install ${OUTPUT_APP}."
  fi
  die "could not install ${OUTPUT_APP}."
fi
rm -rf "$OLD_APP"
OLD_APP=""
mv -f "$ZIP_PATH" "$OUTPUT_DIR/$ZIP_NAME"
mv -f "$PKG_PATH" "$OUTPUT_DIR/$PKG_NAME"
(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$ZIP_NAME" "$PKG_NAME" > SHA256SUMS.txt.tmp
  mv -f SHA256SUMS.txt.tmp SHA256SUMS.txt
)

ZIP_DIGEST="$(shasum -a 256 "$OUTPUT_DIR/$ZIP_NAME" | awk '{print $1}')"
PKG_DIGEST="$(shasum -a 256 "$OUTPUT_DIR/$PKG_NAME" | awk '{print $1}')"
printf '\n'
printf '%s %s (build %s) packaged successfully\n' "$APP_NAME" "$VERSION" "$BUILD_NUMBER"
printf '  App:    %s/%s.app\n' "$OUTPUT_DIR" "$APP_NAME"
printf '  Zip:    %s/%s\n' "$OUTPUT_DIR" "$ZIP_NAME"
printf '  Pkg:    %s/%s\n' "$OUTPUT_DIR" "$PKG_NAME"
printf '  Zip SHA256: %s\n' "$ZIP_DIGEST"
printf '  Pkg SHA256: %s\n' "$PKG_DIGEST"
printf '  Archs:  %s\n' "$ARCHS"
