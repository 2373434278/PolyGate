#!/usr/bin/env bash
# PolyGate macOS installer for GitHub Releases.
#
# Examples:
#   curl -fsSL https://raw.githubusercontent.com/<owner>/PolyGate/main/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/<owner>/PolyGate/main/install.sh | bash -s -- --version 0.1.0
#   ./install.sh --version latest --install-dir "$HOME/Applications"
set -euo pipefail

APP_NAME="PolyGate"
DEFAULT_REPO="2373434278/PolyGate"
REPO="${POLYGATE_REPO:-$DEFAULT_REPO}"
VERSION="${POLYGATE_VERSION:-latest}"
INSTALL_DIR="${POLYGATE_INSTALL_DIR:-}"
API_BASE="${POLYGATE_API_BASE:-https://api.github.com}"
RELEASE_BASE="${POLYGATE_RELEASE_BASE:-}"
MIN_MACOS_MAJOR=14

die() {
  printf 'PolyGate installer: error: %s\n' "$*" >&2
  exit 1
}

info() {
  printf '==> %s\n' "$*"
}

usage() {
  cat <<'EOF'
Install PolyGate from GitHub Releases on macOS 14+.

Usage:
  curl -fsSL https://raw.githubusercontent.com/<owner>/PolyGate/main/install.sh | bash
  curl -fsSL https://raw.githubusercontent.com/<owner>/PolyGate/main/install.sh | bash -s -- --version 0.1.0
  ./install.sh [options]

Options:
  --version <version|latest>  Release version (0.1.0 or v0.1.0) or latest (default: latest)
  --install-dir <dir>         Destination directory (default: /Applications, fallback ~/Applications)
  --repo <owner/repo>         GitHub repository to download from (default: built-in PolyGate repository)
  -h, --help                  Show this help

Environment:
  POLYGATE_REPO               Same as --repo
  POLYGATE_VERSION            Same as --version
  POLYGATE_INSTALL_DIR        Same as --install-dir
  POLYGATE_RELEASE_BASE       Override release download base (default: https://github.com/<repo>/releases/download)
  POLYGATE_API_BASE           Override GitHub API base (default: https://api.github.com)

The script downloads PolyGate-<version>-macos-universal.zip, verifies SHA256SUMS.txt when
available, verifies the app signature, installs PolyGate.app, and removes the quarantine
attribute. No sudo is required when the destination directory is writable.
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version|-v)
      [[ $# -ge 2 ]] || die "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --install-dir|-d)
      [[ $# -ge 2 ]] || die "--install-dir requires a value"
      INSTALL_DIR="$2"
      shift 2
      ;;
    --repo)
      [[ $# -ge 2 ]] || die "--repo requires a value"
      REPO="$2"
      shift 2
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

[[ "$(uname -s)" == "Darwin" ]] || die "PolyGate is only available on macOS."
printf '%s' "$REPO" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' \
  || die "invalid repository '${REPO}' (expected owner/repo)"

OS_VERSION="$(sw_vers -productVersion 2>/dev/null || true)"
OS_MAJOR="${OS_VERSION%%.*}"
if [[ "$OS_MAJOR" =~ ^[0-9]+$ ]] && (( OS_MAJOR < MIN_MACOS_MAJOR )); then
  die "macOS ${MIN_MACOS_MAJOR}.0 or later is required (found ${OS_VERSION})."
fi

ARCH="$(uname -m)"
case "$ARCH" in
  arm64|x86_64) ;;
  *) die "unsupported CPU architecture: ${ARCH} (PolyGate supports arm64 and x86_64)" ;;
esac

for tool in curl ditto shasum mktemp; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required command: $tool"
done

API_BASE="${API_BASE%/}"
if [[ "$VERSION" == "latest" || "$VERSION" == "LATEST" ]]; then
  info "Resolving the latest PolyGate release from ${REPO}..."
  if ! LATEST_JSON="$(curl -fsSL --connect-timeout 15 --max-time 30 --retry 2 \
    -H 'Accept: application/vnd.github+json' \
    -H 'User-Agent: PolyGate-Installer' \
    "${API_BASE}/repos/${REPO}/releases/latest")"; then
    die "could not query the latest release for ${REPO}. Check that a GitHub Release exists, or pass --version <version>."
  fi
  TAG="$(printf '%s\n' "$LATEST_JSON" \
    | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    | head -n 1)"
  [[ -n "$TAG" ]] || die "could not determine the latest release tag from GitHub API response."
else
  TAG="$VERSION"
  [[ "$TAG" == v* ]] || TAG="v${TAG}"
fi

printf '%s' "$TAG" | grep -Eq '^v[A-Za-z0-9][A-Za-z0-9._+-]*$' \
  || die "invalid release version/tag: ${TAG}"
ASSET_VERSION="${TAG#v}"
ASSET_NAME="${APP_NAME}-${ASSET_VERSION}-macos-universal.zip"

if [[ -z "$RELEASE_BASE" ]]; then
  RELEASE_BASE="https://github.com/${REPO}/releases/download"
fi
RELEASE_BASE="${RELEASE_BASE%/}"
ASSET_URL="${RELEASE_BASE}/${TAG}/${ASSET_NAME}"
CHECKSUMS_URL="${RELEASE_BASE}/${TAG}/SHA256SUMS.txt"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/polygate-install.XXXXXX")"
cleanup() {
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

ZIP_FILE="$TMP_DIR/$ASSET_NAME"
info "Downloading PolyGate ${ASSET_VERSION} (${TAG}) from ${REPO}..."
if ! curl -fL --connect-timeout 20 --max-time 300 --retry 3 --retry-delay 2 \
  -o "$ZIP_FILE" "$ASSET_URL"; then
  die "download failed: ${ASSET_URL}"
fi

if curl -fsSL --connect-timeout 15 --max-time 30 --retry 2 \
  -o "$TMP_DIR/SHA256SUMS.txt" "$CHECKSUMS_URL" 2>/dev/null; then
  ASSET_SUMS="$TMP_DIR/SHA256SUMS.asset.txt"
  awk -v name="$ASSET_NAME" '$2 == name' "$TMP_DIR/SHA256SUMS.txt" > "$ASSET_SUMS"
  if [[ -s "$ASSET_SUMS" ]] && (cd "$TMP_DIR" && shasum -a 256 -c "$ASSET_SUMS" >/dev/null 2>&1); then
    info "SHA-256 checksum verified."
  else
    die "SHA-256 checksum verification failed; aborting installation."
  fi
else
  info "Warning: SHA256SUMS.txt not found for ${TAG}; skipping checksum verification."
fi

UNPACK_DIR="$TMP_DIR/unpack"
mkdir -p "$UNPACK_DIR"
ditto -x -k "$ZIP_FILE" "$UNPACK_DIR" || die "failed to extract ${ASSET_NAME}."

SRC_APP="$UNPACK_DIR/${APP_NAME}.app"
[[ -d "$SRC_APP" ]] || die "archive does not contain ${APP_NAME}.app."
[[ -x "$SRC_APP/Contents/MacOS/${APP_NAME}" ]] || die "archive does not contain an executable ${APP_NAME} binary."

if command -v plutil >/dev/null 2>&1; then
  BUNDLE_VERSION="$(plutil -extract CFBundleShortVersionString raw "$SRC_APP/Contents/Info.plist" 2>/dev/null || true)"
  if [[ -n "$BUNDLE_VERSION" && "$BUNDLE_VERSION" != "$ASSET_VERSION" ]]; then
    die "version mismatch: archive contains ${BUNDLE_VERSION}, expected ${ASSET_VERSION}."
  fi
fi

if command -v codesign >/dev/null 2>&1; then
  if ! codesign --verify --deep --strict "$SRC_APP" >/dev/null 2>&1; then
    die "code signature verification failed for the downloaded app."
  fi
fi

if [[ -z "$INSTALL_DIR" ]]; then
  if [[ -w "/Applications" ]]; then
    INSTALL_DIR="/Applications"
  else
    INSTALL_DIR="${HOME}/Applications"
  fi
fi
mkdir -p "$INSTALL_DIR" || die "could not create installation directory: ${INSTALL_DIR}"
INSTALL_DIR="$(cd "$INSTALL_DIR" && pwd)"
TARGET_APP="$INSTALL_DIR/${APP_NAME}.app"

if [[ -e "$TARGET_APP" || -L "$TARGET_APP" ]]; then
  if command -v pgrep >/dev/null 2>&1 && pgrep -f "$TARGET_APP/Contents/MacOS/${APP_NAME}" >/dev/null 2>&1; then
    die "PolyGate is running from ${TARGET_APP}. Quit PolyGate and run the installer again."
  fi
fi

STAGED_APP="$INSTALL_DIR/.${APP_NAME}.app.installing.$$"
BACKUP_APP="$INSTALL_DIR/.${APP_NAME}.app.previous.$$"
rm -rf "$STAGED_APP" "$BACKUP_APP"
ditto "$SRC_APP" "$STAGED_APP" || die "could not stage app in ${INSTALL_DIR} (check permissions)."

if [[ -e "$TARGET_APP" || -L "$TARGET_APP" ]]; then
  info "Replacing existing ${TARGET_APP}"
  mv "$TARGET_APP" "$BACKUP_APP" || die "could not move existing app aside."
fi
if ! mv "$STAGED_APP" "$TARGET_APP"; then
  if [[ -e "$BACKUP_APP" ]]; then
    mv "$BACKUP_APP" "$TARGET_APP" || true
  fi
  die "could not install ${TARGET_APP}."
fi
rm -rf "$BACKUP_APP"

if command -v xattr >/dev/null 2>&1; then
  xattr -dr com.apple.quarantine "$TARGET_APP" 2>/dev/null || true
fi

printf '\nPolyGate %s installed at %s\n' "$ASSET_VERSION" "$TARGET_APP"
printf 'Launch: open "%s"\n' "$TARGET_APP"
