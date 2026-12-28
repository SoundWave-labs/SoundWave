#!/usr/bin/env bash
# Official SoundWave Linux Installer (x86_64)
# Installs / updates SoundWave into /opt/soundwave with desktop icon & `soundwave` command.
# Verifies the Ed25519 signature on version.json against SoundWave's embedded release key
# before trusting any download URL or SHA-256 checksum.
#
# Recommended: install the .deb package from GitHub Releases, or inspect this script first:
#   curl --proto '=https' --tlsv1.2 -fsSL https://raw.githubusercontent.com/SoundWave-labs/SoundWave/main/install-linux.sh -o install-linux.sh
#   sudo bash install-linux.sh

set -euo pipefail

PRIMARY_REPO="${SOUNDWAVE_RELEASE_REPO:-SoundWave-labs/SoundWave}"
FALLBACK_REPO="TriWave-labs/TriWave"
INSTALL_DIR="/opt/soundwave"
BIN_LINK="/usr/local/bin/soundwave"
UNINSTALL_BIN="/usr/local/bin/soundwave-uninstall"
DESKTOP_FILE="/usr/share/applications/app.soundwave.music.soundwave.desktop"
LEGACY_DESKTOP_FILE="/usr/share/applications/soundwave.desktop"
ICON_FILE="/usr/share/icons/hicolor/512x512/apps/triwave.png"
LEGACY_ICON_FILE="/usr/share/icons/hicolor/512x512/apps/soundwave.png"
PIXMAP_ICON_FILE="/usr/share/pixmaps/triwave.png"

# Trusted SoundWave release Ed25519 public key (matches AppUpdateService.manifestPublicKey)
read -r -d '' TRUSTED_PUBKEY_PEM <<'EOF' || true
-----BEGIN PUBLIC KEY-----
MCowBQYDK2VwAyEA+WyZR2dCOOrvr6kOa6o6rtFtOsbhfKMVC52h2HI/RiM=
-----END PUBLIC KEY-----
EOF

if [[ "$(uname -m)" != "x86_64" ]]; then
  echo "ERROR: TriWave Linux currently supports x86_64 systems (detected: $(uname -m))." >&2
  exit 1
fi

for cmd in curl openssl python3 sha256sum tar base64; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    echo "ERROR: Required tool '$cmd' is not installed." >&2
    exit 1
  fi
done

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Please run with sudo:" >&2
  echo "  sudo bash $0" >&2
  exit 1
fi

echo "==> Fetching signed TriWave Linux release manifest..."
umask 077
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

CACHE_BUST="$(date +%s)"
MANIFEST_PATH="${TMP_DIR}/version.json"
SIG_B64_PATH="${TMP_DIR}/version.json.sig"
SIG_BIN_PATH="${TMP_DIR}/version.json.sig.bin"
PUBKEY_PATH="${TMP_DIR}/manifest-pub.pem"

printf '%s\n' "$TRUSTED_PUBKEY_PEM" > "$PUBKEY_PATH"

MANIFEST_MIRRORS=(
  "https://raw.githubusercontent.com/${PRIMARY_REPO}/main/version.json"
  "https://cdn.jsdelivr.net/gh/${PRIMARY_REPO}@main/version.json"
)
ALLOWED_PREFIXES="https://github.com/${PRIMARY_REPO}/releases/download/"
if [[ "$PRIMARY_REPO" == "SoundWave-labs/SoundWave" ]]; then
  MANIFEST_MIRRORS+=(
    "https://raw.githubusercontent.com/${FALLBACK_REPO}/main/version.json"
    "https://cdn.jsdelivr.net/gh/${FALLBACK_REPO}@main/version.json"
  )
  ALLOWED_PREFIXES="${ALLOWED_PREFIXES},https://github.com/${FALLBACK_REPO}/releases/download/"
fi

VERIFIED_MANIFEST=0
for base_url in "${MANIFEST_MIRRORS[@]}"; do
  rm -f "$MANIFEST_PATH" "$SIG_B64_PATH" "$SIG_BIN_PATH"
  if ! curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 8 --max-time 20 "${base_url}?t=${CACHE_BUST}" -o "$MANIFEST_PATH" 2>/dev/null; then
    continue
  fi
  if ! curl --proto '=https' --tlsv1.2 -fsSL --connect-timeout 8 --max-time 20 "${base_url}.sig?t=${CACHE_BUST}" -o "$SIG_B64_PATH" 2>/dev/null; then
    continue
  fi
  if ! tr -d '[:space:]' < "$SIG_B64_PATH" | base64 -d > "$SIG_BIN_PATH" 2>/dev/null; then
    continue
  fi
  SIG_SIZE="$(wc -c < "$SIG_BIN_PATH" | tr -d '[:space:]')"
  if [[ "$SIG_SIZE" -ne 64 ]]; then
    continue
  fi
  if openssl pkeyutl -verify -rawin -pubin \
      -inkey "$PUBKEY_PATH" \
      -sigfile "$SIG_BIN_PATH" \
      -in "$MANIFEST_PATH" >/dev/null 2>&1; then
    VERIFIED_MANIFEST=1
    echo "    Ed25519 manifest signature verified OK (${base_url})."
    break
  fi
done

if [[ "$VERIFIED_MANIFEST" -ne 1 ]]; then
  echo "ERROR: Could not fetch & verify Ed25519 manifest from any official mirror. Refusing to install." >&2
  exit 1
fi

read -r VERSION_NAME LINUX_URL LINUX_SHA < <(
  python3 - "$MANIFEST_PATH" "$ALLOWED_PREFIXES" <<'PYEOF'
import json, re, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
prefixes = tuple(p for p in sys.argv[2].split(",") if p)
ver = str(data.get("version_name", "")).strip()
lx = data.get("linux", {}).get("x86_64", {})
url = str(lx.get("url", "")).strip()
sha = str(lx.get("sha256", "")).strip().lower()
if not re.fullmatch(r"[0-9A-Za-z._-]+", ver):
    sys.exit("Invalid version_name in manifest")
if not any(url.startswith(p) for p in prefixes):
    sys.exit(f"Refusing untrusted download URL: {url}")
if not re.fullmatch(r"[0-9a-f]{64}", sha):
    sys.exit("Invalid SHA-256 in manifest")
print(ver, url, sha)
PYEOF
)

if [[ -z "$VERSION_NAME" || -z "$LINUX_URL" || -z "$LINUX_SHA" ]]; then
  echo "ERROR: Valid Linux package metadata not found in verified version.json." >&2
  exit 1
fi

echo "==> Downloading TriWave v${VERSION_NAME} for Linux (x86_64)..."
TAR_PATH="${TMP_DIR}/soundwave-linux.tar.gz"
curl --proto '=https' --tlsv1.2 -fL --progress-bar "$LINUX_URL" -o "$TAR_PATH"

echo "==> Verifying SHA-256 integrity..."
ACTUAL_SHA="$(sha256sum "$TAR_PATH" | awk '{print $1}')"
if [[ "${ACTUAL_SHA,,}" != "${LINUX_SHA,,}" ]]; then
  echo "ERROR: SHA-256 verification failed!" >&2
  echo "  Expected: ${LINUX_SHA}" >&2
  echo "  Actual:   ${ACTUAL_SHA}" >&2
  exit 1
fi
echo "    SHA-256 verified OK."

echo "==> Ensuring VidWave video & audio runtime dependencies (libmpv, ALSA, ffmpeg)..."
if command -v apt-get >/dev/null 2>&1; then
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq || true
  apt-get install -y --no-install-recommends libmpv2 libepoxy0 libasound2t64 libgtk-3-0t64 ffmpeg || \
    apt-get install -y --no-install-recommends libmpv2 libepoxy0 libasound2 libgtk-3-0 ffmpeg
  apt-get install -y --no-install-recommends libwebkit2gtk-4.1-0 || true
elif command -v dnf >/dev/null 2>&1; then
  dnf install -y mpv-libs-devel alsa-lib-devel ffmpeg || true
elif command -v pacman >/dev/null 2>&1; then
  pacman -S --noconfirm --needed mpv alsa-lib ffmpeg || true
elif command -v zypper >/dev/null 2>&1; then
  zypper --non-interactive install libmpv2 alsa-devel ffmpeg || true
fi

echo "==> Extracting and installing to ${INSTALL_DIR}..."
STAGE_DIR="${TMP_DIR}/stage"
mkdir -p "$STAGE_DIR"
tar --no-same-owner -xzf "$TAR_PATH" -C "$STAGE_DIR"
if [[ ! -f "${STAGE_DIR}/soundwave" ]]; then
  echo "ERROR: Extracted archive does not contain the soundwave executable." >&2
  exit 1
fi
chmod 755 "${STAGE_DIR}/soundwave"
if ! dependencies="$(ldd "${STAGE_DIR}/soundwave" 2>&1)" || grep -q 'not found' <<< "$dependencies"; then
  echo "TriWave runtime libraries are unavailable. Keeping the current installation." >&2
  echo "$dependencies" >&2
  exit 1
fi

umask 022
chmod -R a+rX "$STAGE_DIR"
OLD_DIR="${INSTALL_DIR}.prev.$$"
rm -rf "$OLD_DIR"
if [[ -d "$INSTALL_DIR" ]]; then
  mv "$INSTALL_DIR" "$OLD_DIR"
fi
if mv "$STAGE_DIR" "$INSTALL_DIR"; then
  rm -rf "$OLD_DIR"
else
  if [[ -d "$OLD_DIR" ]]; then
    mv "$OLD_DIR" "$INSTALL_DIR" || true
  fi
  echo "ERROR: Failed to replace ${INSTALL_DIR}." >&2
  exit 1
fi

ln -sf "${INSTALL_DIR}/soundwave" "$BIN_LINK"

mkdir -p "$(dirname "$ICON_FILE")" "$(dirname "$PIXMAP_ICON_FILE")"
SRC_ICON=""
if [[ -f "${INSTALL_DIR}/triwave.png" ]]; then
  SRC_ICON="${INSTALL_DIR}/triwave.png"
elif [[ -f "${INSTALL_DIR}/soundwave.png" ]]; then
  SRC_ICON="${INSTALL_DIR}/soundwave.png"
fi
if [[ -n "$SRC_ICON" ]]; then
  cp "$SRC_ICON" "$ICON_FILE"
  cp "$SRC_ICON" "$LEGACY_ICON_FILE"
  cp "$SRC_ICON" "$PIXMAP_ICON_FILE"
fi

rm -f "$LEGACY_DESKTOP_FILE"
cat > "$DESKTOP_FILE" <<EOF
[Desktop Entry]
Name=TriWave
GenericName=TriWave
Comment=TriWave — Music, Videos, Movies & Series
Exec=${BIN_LINK}
Icon=triwave
Terminal=false
Type=Application
Categories=AudioVideo;Audio;Music;Video;Player;
StartupWMClass=app.soundwave.music.soundwave
EOF

cat > "$UNINSTALL_BIN" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  echo "Run with sudo: sudo soundwave-uninstall" >&2
  exit 1
fi
rm -rf /opt/soundwave /usr/local/bin/soundwave /usr/share/applications/app.soundwave.music.soundwave.desktop /usr/share/applications/soundwave.desktop /usr/share/icons/hicolor/512x512/apps/triwave.png /usr/share/icons/hicolor/512x512/apps/soundwave.png /usr/share/pixmaps/triwave.png /usr/local/bin/soundwave-uninstall
if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -f -t /usr/share/icons/hicolor >/dev/null 2>&1 || true
fi
echo "TriWave uninstalled cleanly (your personal music & library files in ~/Music/SoundWave were preserved)."
EOF
chmod 755 "$UNINSTALL_BIN"

if command -v update-desktop-database >/dev/null 2>&1; then
  update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
fi
if command -v gtk-update-icon-cache >/dev/null 2>&1; then
  gtk-update-icon-cache -f -t /usr/share/icons/hicolor >/dev/null 2>&1 || true
fi

echo ""
echo "✅ TriWave v${VERSION_NAME} installed successfully!"
echo "   Launch from your App Menu or run: soundwave"
echo "   To uninstall later: sudo soundwave-uninstall"
