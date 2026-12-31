#!/usr/bin/env bash
# Build a universal (arm64 + x86_64) PolyGate.app and its distributable zip.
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
Build a universal PolyGate.app and zip archive for macOS 14+.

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
  <output>/SHA256SUMS.txt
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

for tool in swift lipo ditto codesign shasum plutil; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required command: $tool"
done

PLIST="$ROOT/Support/Info.plist"
[[ -f "$PLIST" ]] || die "missing Info.plist: $PLIST"

DEFAULT_VERSION="$(plutil -extract CFBundleShortVersionString raw "$PLIST")"
DEFAULT_BUILD="$(plutil -extract CFBundleVersion raw "$PLIST")"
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
cleanup() {
  rm -rf "$STAGE"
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

info "Ad-hoc signing app bundle"
codesign --force --deep --sign - "$APP" >/dev/null
codesign --verify --deep --strict "$APP"

ZIP_NAME="${APP_NAME}-${VERSION}-macos-universal.zip"
ZIP_PATH="$STAGE/$ZIP_NAME"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_PATH"

rm -rf "$OUTPUT_DIR/$APP_NAME.app" "$OUTPUT_DIR/$ZIP_NAME" "$OUTPUT_DIR/SHA256SUMS.txt"
ditto "$APP" "$OUTPUT_DIR/$APP_NAME.app"
mv "$ZIP_PATH" "$OUTPUT_DIR/$ZIP_NAME"
(
  cd "$OUTPUT_DIR"
  shasum -a 256 "$ZIP_NAME" > SHA256SUMS.txt
)

DIGEST="$(shasum -a 256 "$OUTPUT_DIR/$ZIP_NAME" | awk '{print $1}')"
printf '\n'
printf 'PolyGate %s (build %s) packaged successfully\n' "$VERSION" "$BUILD_NUMBER"
printf '  App:    %s/%s.app\n' "$OUTPUT_DIR" "$APP_NAME"
printf '  Zip:    %s/%s\n' "$OUTPUT_DIR" "$ZIP_NAME"
printf '  SHA256: %s\n' "$DIGEST"
printf '  Archs:  %s\n' "$ARCHS"
