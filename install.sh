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
EXPECTED_TEAM_ID="${POLYGATE_TEAM_ID:-}"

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
  POLYGATE_RELEASE_BASE       Override release download base (must be https://)
  POLYGATE_API_BASE           Override GitHub API base (must be https://)
  POLYGATE_TEAM_ID            Require the app to be signed by this Developer ID Team ID and pass Gatekeeper

The script downloads PolyGate-<version>-macos-universal.zip, requires and verifies
SHA256SUMS.txt and the app code signature, installs PolyGate.app, and never strips the
Gatekeeper quarantine attribute. HTTP URLs and non-HTTPS redirects are rejected. No sudo
is required when the destination directory is writable.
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
[[ "$OS_MAJOR" =~ ^[0-9]+$ ]] \
  || die "could not determine the macOS version (sw_vers returned '${OS_VERSION}')."
(( OS_MAJOR >= MIN_MACOS_MAJOR )) \
  || die "macOS ${MIN_MACOS_MAJOR}.0 or later is required (found ${OS_VERSION})."

ARCH="$(uname -m)"
case "$ARCH" in
  arm64|x86_64) ;;
  *) die "unsupported CPU architecture: ${ARCH} (PolyGate supports arm64 and x86_64)" ;;
esac

for tool in curl ditto shasum mktemp codesign plutil ps awk; do
  command -v "$tool" >/dev/null 2>&1 || die "missing required command: $tool"
done

API_BASE="${API_BASE%/}"
[[ "$API_BASE" == https://* ]] || die "POLYGATE_API_BASE must use https:// (got '${API_BASE}')."
if [[ "$VERSION" == "latest" || "$VERSION" == "LATEST" ]]; then
  info "Resolving the latest PolyGate release from ${REPO}..."
  if ! LATEST_JSON="$(curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --connect-timeout 15 --max-time 30 --retry 2 \
    -H 'Accept: application/vnd.github+json' \
    -H 'User-Agent: PolyGate-Installer' \
    "${API_BASE}/repos/${REPO}/releases/latest")"; then
    die "could not query the latest release for ${REPO}. Check that a GitHub Release exists, or pass --version <version>."
  fi
  TAG="$(printf '%s' "$LATEST_JSON" | plutil -extract tag_name raw -o - -- - 2>/dev/null || true)"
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
[[ "$RELEASE_BASE" == https://* ]] || die "POLYGATE_RELEASE_BASE must use https:// (got '${RELEASE_BASE}')."
ASSET_URL="${RELEASE_BASE}/${TAG}/${ASSET_NAME}"
CHECKSUMS_URL="${RELEASE_BASE}/${TAG}/SHA256SUMS.txt"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/polygate-install.XXXXXX")"
STAGE_DIR=""
TARGET_APP=""
BACKUP_APP=""
ROLLBACK_FAILED=false
cleanup() {
  if [[ -n "$STAGE_DIR" ]]; then
    if [[ "$ROLLBACK_FAILED" == false && -n "$BACKUP_APP" && ( -e "$BACKUP_APP" || -L "$BACKUP_APP" ) ]]; then
      if [[ ! -e "$TARGET_APP" && ! -L "$TARGET_APP" ]]; then
        if ! mv "$BACKUP_APP" "$TARGET_APP" 2>/dev/null; then
          printf 'PolyGate installer: error: could not restore the previous app; it remains at %s\n' "$BACKUP_APP" >&2
          ROLLBACK_FAILED=true
        fi
      fi
    fi
    if [[ "$ROLLBACK_FAILED" == false ]]; then
      rm -rf "$STAGE_DIR"
    fi
  fi
  if [[ -n "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
on_signal() {
  exit 130
}
trap cleanup EXIT
trap on_signal INT TERM HUP

ZIP_FILE="$TMP_DIR/$ASSET_NAME"
info "Downloading PolyGate ${ASSET_VERSION} (${TAG}) from ${REPO}..."
if ! curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --connect-timeout 20 --max-time 300 --retry 3 --retry-delay 2 \
  -o "$ZIP_FILE" "$ASSET_URL"; then
  die "download failed: ${ASSET_URL}"
fi

if ! curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --connect-timeout 15 --max-time 30 --retry 2 \
  -o "$TMP_DIR/SHA256SUMS.txt" "$CHECKSUMS_URL"; then
  die "could not fetch SHA256SUMS.txt for ${TAG}; refusing to install an unverified download."
fi
ASSET_SUMS="$TMP_DIR/SHA256SUMS.asset.txt"
awk -v name="$ASSET_NAME" '{ n = $2; sub(/^\*/, "", n); if (n == name) print }' \
  "$TMP_DIR/SHA256SUMS.txt" > "$ASSET_SUMS"
[[ -s "$ASSET_SUMS" ]] \
  || die "SHA256SUMS.txt for ${TAG} has no entry for ${ASSET_NAME}; refusing to install an unverified download."
if ! (cd "$TMP_DIR" && shasum -a 256 -c "$ASSET_SUMS" >/dev/null 2>&1); then
  die "SHA-256 checksum verification failed; aborting installation."
fi
info "SHA-256 checksum verified."

UNPACK_DIR="$TMP_DIR/unpack"
mkdir -p "$UNPACK_DIR"
ditto -x -k "$ZIP_FILE" "$UNPACK_DIR" || die "failed to extract ${ASSET_NAME}."

SRC_APP="$UNPACK_DIR/${APP_NAME}.app"
[[ -d "$SRC_APP" ]] || die "archive does not contain ${APP_NAME}.app."
[[ -x "$SRC_APP/Contents/MacOS/${APP_NAME}" ]] || die "archive does not contain an executable ${APP_NAME} binary."

BUNDLE_VERSION="$(plutil -extract CFBundleShortVersionString raw "$SRC_APP/Contents/Info.plist" 2>/dev/null || true)"
[[ -n "$BUNDLE_VERSION" ]] || die "archive app is missing CFBundleShortVersionString."
BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw "$SRC_APP/Contents/Info.plist" 2>/dev/null || true)"
[[ "$BUNDLE_ID" == "dev.polygate.app" ]] \
  || die "unexpected bundle identifier in archive: ${BUNDLE_ID:-none} (expected dev.polygate.app)."
ASSET_BASE_VERSION="${ASSET_VERSION%%[-+]*}"
if [[ "$BUNDLE_VERSION" != "$ASSET_VERSION" && "$BUNDLE_VERSION" != "$ASSET_BASE_VERSION" ]]; then
  die "version mismatch: archive contains ${BUNDLE_VERSION}, expected ${ASSET_VERSION}."
fi

if ! codesign --verify --deep --strict "$SRC_APP" >/dev/null 2>&1; then
  die "code signature verification failed for the downloaded app."
fi
SIGNATURE_DETAILS="$(codesign -dv --verbose=4 "$SRC_APP" 2>&1 || true)"
TEAM_IDENTIFIER="$(printf '%s\n' "$SIGNATURE_DETAILS" | sed -n 's/^TeamIdentifier=//p' | head -n 1)"
if printf '%s\n' "$SIGNATURE_DETAILS" | grep -q '^Signature=adhoc'; then
  SIGNATURE_KIND="adhoc"
else
  SIGNATURE_KIND="signed"
fi

if [[ -n "$EXPECTED_TEAM_ID" ]]; then
  [[ "$TEAM_IDENTIFIER" == "$EXPECTED_TEAM_ID" ]] \
    || die "code signature team mismatch: app is signed by '${TEAM_IDENTIFIER:-none}', expected '${EXPECTED_TEAM_ID}'."
  command -v spctl >/dev/null 2>&1 \
    || die "spctl not found; cannot verify Gatekeeper assessment for the downloaded app."
  spctl --assess --type execute --verbose=4 "$SRC_APP" >/dev/null 2>&1 \
    || die "app failed Gatekeeper assessment (signature is untrusted or the app is not notarized)."
elif [[ "$SIGNATURE_KIND" == "adhoc" ]]; then
  info "Warning: the downloaded app is ad-hoc signed and not notarized; Gatekeeper may require manual approval on first launch."
else
  command -v spctl >/dev/null 2>&1 \
    || die "spctl not found; cannot verify Gatekeeper assessment for the downloaded app."
  spctl --assess --type execute --verbose=4 "$SRC_APP" >/dev/null 2>&1 \
    || die "app failed Gatekeeper assessment (signature is untrusted or the app is not notarized)."
fi

if command -v xattr >/dev/null 2>&1 \
  && [[ -n "$(xattr -p com.apple.quarantine "$SRC_APP" 2>/dev/null || true)" ]]; then
  [[ "$SIGNATURE_KIND" != "adhoc" ]] \
    || die "the downloaded app carries a quarantine attribute and is ad-hoc signed; refusing to strip Gatekeeper quarantine."
  if [[ -z "$EXPECTED_TEAM_ID" ]]; then
    command -v spctl >/dev/null 2>&1 \
      || die "spctl not found; cannot verify Gatekeeper assessment for the quarantined app."
    spctl --assess --type execute --verbose=4 "$SRC_APP" >/dev/null 2>&1 \
      || die "quarantined app failed Gatekeeper assessment (signature is untrusted or the app is not notarized)."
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

APP_EXECUTABLE="$TARGET_APP/Contents/MacOS/${APP_NAME}"
PROCESS_LIST="$(ps -axww -o command= 2>/dev/null)" \
  || die "could not inspect running processes to check whether PolyGate is running."
if printf '%s\n' "$PROCESS_LIST" \
  | awk -v exe="$APP_EXECUTABLE" 'index($0, exe) == 1 && (length($0) == length(exe) || substr($0, length(exe) + 1, 1) == " ") { found = 1 } END { exit(found ? 0 : 1) }'; then
  die "PolyGate is running from ${TARGET_APP}. Quit PolyGate and run the installer again."
fi

STAGE_DIR="$(mktemp -d "${INSTALL_DIR}/.${APP_NAME}-install.XXXXXX")" \
  || die "could not create a staging directory in ${INSTALL_DIR} (check permissions)."
STAGED_APP="$STAGE_DIR/${APP_NAME}.app"
BACKUP_APP="$STAGE_DIR/${APP_NAME}.app.previous"
ditto "$SRC_APP" "$STAGED_APP" || die "could not stage app in ${INSTALL_DIR} (check permissions)."

if [[ -e "$TARGET_APP" || -L "$TARGET_APP" ]]; then
  info "Replacing existing ${TARGET_APP}"
  mv "$TARGET_APP" "$BACKUP_APP" || die "could not move existing app aside."
fi
if ! mv "$STAGED_APP" "$TARGET_APP"; then
  if [[ -e "$BACKUP_APP" || -L "$BACKUP_APP" ]]; then
    if ! mv "$BACKUP_APP" "$TARGET_APP"; then
      ROLLBACK_FAILED=true
      die "could not install ${TARGET_APP} and restoring the previous app failed; previous app kept at ${BACKUP_APP}."
    fi
    die "could not install ${TARGET_APP}; restored the previous installation."
  fi
  die "could not install ${TARGET_APP}."
fi
rm -rf "$STAGE_DIR"
STAGE_DIR=""

printf '\n%s %s installed at %s\n' "$APP_NAME" "$ASSET_VERSION" "$TARGET_APP"
printf 'Launch: open "%s"\n' "$TARGET_APP"
