#!/usr/bin/env bash
# vpnc installer (Linux, macOS).
#
# Layout:
#   lib/common.sh   shared logic (config generation, parsers, rules)
#   lib/linux.sh    Linux layer  (apt/dnf/..., systemd, nftables)
#   lib/macos.sh    macOS layer  (brew, launchd)
#   bin/vpnc        manager entry point
#
# Works both from a checkout (./install.sh) and piped from curl; in the latter case
# the files above are downloaded from $VPNC_RAW_BASE (VPNC_REF selects branch/tag).
set -Eeuo pipefail

export PATH="/usr/local/sbin:/usr/local/bin:/opt/homebrew/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

SKIP_BOOTSTRAP=0
if [[ $# -gt 0 ]] && [[ "$1" != "install" ]] && [[ "$1" != "--no-configure" ]]; then
  SKIP_BOOTSTRAP=1
fi

MANAGER_PATH="/usr/local/bin/vpnc"
LEGACY_MANAGER_PATH="/usr/local/bin/makrelbka-vpnc"
LIB_INSTALL_DIR="/usr/local/lib/vpnc"

VPNC_REF="${VPNC_REF:-main}"
VPNC_RAW_BASE="${VPNC_RAW_BASE:-https://raw.githubusercontent.com/makrelbka/makrelbka-vpnc/${VPNC_REF}}"
VPNC_FILES=(lib/common.sh lib/guard.sh lib/singbox.sh lib/linux.sh lib/macos.sh lib/vpnc-rules.ru.json bin/vpnc)
# Optional: the macOS menu-bar icon source; a failed download only skips the icon.
VPNC_OPTIONAL_FILES=(menubar/VpncBar.swift)

SRC_DIR=""
TMP_SRC=""

# Minimal helpers until lib/common.sh (which redefines them) is sourced.
log() {
  echo "[INFO] $*"
}

die() {
  echo "[ERROR] $*" >&2
  exit 1
}

cleanup() {
  [[ -n "$TMP_SRC" ]] && rm -rf "$TMP_SRC"
  return 0
}
trap cleanup EXIT

# Uses the checkout next to this script if there is one, otherwise downloads the files.
stage_sources() {
  local self dir f
  self="${BASH_SOURCE[0]:-$0}"
  dir="$(cd "$(dirname "$self")" 2>/dev/null && pwd || true)"

  if [[ -n "$dir" && -f "$dir/lib/common.sh" && -f "$dir/bin/vpnc" ]]; then
    SRC_DIR="$dir"
    return
  fi

  command -v curl >/dev/null 2>&1 || die "curl is required to download installer files"

  TMP_SRC="$(mktemp -d)"
  mkdir -p "$TMP_SRC/lib" "$TMP_SRC/bin" "$TMP_SRC/menubar"
  for f in "${VPNC_FILES[@]}"; do
    log "Downloading $f"
    curl -fsSL "${VPNC_RAW_BASE}/${f}" -o "$TMP_SRC/$f" \
      || die "Could not download ${VPNC_RAW_BASE}/${f}"
  done
  for f in "${VPNC_OPTIONAL_FILES[@]}"; do
    curl -fsSL "${VPNC_RAW_BASE}/${f}" -o "$TMP_SRC/$f" 2>/dev/null \
      || { log "Optional file $f not available, skipping"; rm -f "$TMP_SRC/$f"; }
  done
  SRC_DIR="$TMP_SRC"
}

ensure_sudo() {
  if [[ -n "$SUDO" ]]; then
    if ! "$SUDO" -n true 2>/dev/null; then
      log "Checking sudo privileges (you may be prompted for password)..."
      "$SUDO" true
    fi
  fi
}

detect_arch() {
  local arch
  arch="$(uname -m)"
  case "$arch" in
    x86_64|amd64)
      echo "amd64"
      ;;
    aarch64|arm64)
      echo "arm64"
      ;;
    armv7l)
      echo "armv7"
      ;;
    armv6l)
      echo "armv6"
      ;;
    i386|i686)
      echo "386"
      ;;
    *)
      die "Unsupported architecture: $arch"
      ;;
  esac
}

# mihomo ships one gzipped binary per platform: mihomo-<os>-<arch>-v<version>.gz.
# A pinned version needs no GitHub API call (60 requests/hour per IP without a token).
install_mihomo() {
  local arch version tag asset_url tmp_dir

  arch="$(detect_arch)"
  case "$arch" in
    amd64|arm64|armv7) ;;
    *) die "No mihomo build for architecture: $arch" ;;
  esac
  log "Detected platform: ${OS_NAME_RELEASE}-${arch}"

  version="${MIHOMO_VERSION:-1.19.31}"
  # `vpnc update` reinstalls only the manager when the core is already the pinned version.
  if [[ -n "${VPNC_UPDATE:-}" && "$version" != "latest" ]] \
     && /usr/local/bin/mihomo -v 2>/dev/null | grep -q "v${version}"; then
    log "mihomo v${version} is already installed, skipping the download"
    return 0
  fi
  if [[ "$version" == "latest" ]]; then
    tag="$(curl -fsSL https://api.github.com/repos/MetaCubeX/mihomo/releases/latest | jq -r '.tag_name')" \
      || die "Could not query the GitHub API (rate limit?). Set MIHOMO_VERSION to a fixed version instead."
  else
    tag="v${version}"
  fi
  asset_url="https://github.com/MetaCubeX/mihomo/releases/download/${tag}/mihomo-${OS_NAME_RELEASE}-${arch}-${tag}.gz"

  tmp_dir="$(mktemp -d)"
  log "Downloading mihomo $tag"
  curl -fsSL "$asset_url" -o "$tmp_dir/mihomo.gz" \
    || die "Could not download $asset_url (check MIHOMO_VERSION and your connection)"
  gunzip -f "$tmp_dir/mihomo.gz"

  run_root install -d -m 0755 /usr/local/bin
  run_root install -m 0755 "$tmp_dir/mihomo" /usr/local/bin/mihomo
  rm -rf "$tmp_dir"
  log "Installed mihomo to /usr/local/bin/mihomo"
}

install_manager() {
  local f

  run_root install -d -m 0755 /usr/local/bin "$LIB_INSTALL_DIR"

  for f in common.sh guard.sh singbox.sh linux.sh macos.sh; do
    run_root install -m 0644 "$SRC_DIR/lib/$f" "$LIB_INSTALL_DIR/$f"
  done

  run_root install -m 0755 "$SRC_DIR/bin/vpnc" "$MANAGER_PATH"
  run_root ln -sf "$MANAGER_PATH" "$LEGACY_MANAGER_PATH"

  run_root install -m 0644 "$SRC_DIR/lib/vpnc-rules.ru.json" "$LIB_INSTALL_DIR/vpnc-rules.ru.json"
  run_root rm -f "$LIB_INSTALL_DIR/vpnc-rules.default.json"

  # macOS menu-bar icon: built here when the Command Line Tools (swiftc) are present.
  if [[ "$(uname -s)" == "Darwin" && -f "$SRC_DIR/menubar/VpncBar.swift" ]]; then
    if command -v swiftc >/dev/null 2>&1 \
       && swiftc -O -o "$SRC_DIR/.VpncBar.build" "$SRC_DIR/menubar/VpncBar.swift" -framework Cocoa 2>/dev/null; then
      run_root install -m 0755 "$SRC_DIR/.VpncBar.build" "$LIB_INSTALL_DIR/VpncBar"
      rm -f "$SRC_DIR/.VpncBar.build"
      log "Built the menu-bar icon (enable: vpnc menubar on)"
    else
      log "Skipped the menu-bar icon (needs swiftc from Xcode Command Line Tools)"
    fi
  fi

  log "Installed manager commands: $MANAGER_PATH and $LEGACY_MANAGER_PATH (libs in $LIB_INSTALL_DIR)"
}

# macOS: lets the installing user run the root-owned manager without a password, so the CLI and
# the menu-bar icon stop asking for it on every action. Only /usr/local/bin/vpnc is covered.
install_sudoers() {
  [[ "$(uname -s)" == "Darwin" ]] || return 0
  local user="${SUDO_USER:-$(id -un)}" tmp
  if [[ "$user" == "root" ]]; then
    log "Skipped the passwordless sudo rule (no login user: run the installer as your user)"
    return 0
  fi
  tmp="$(mktemp)"
  printf '# vpnc: passwordless manager for the user who installed it\n%s ALL=(root) NOPASSWD: %s\n' \
    "$user" "$MANAGER_PATH" >"$tmp"
  if run_root /usr/sbin/visudo -cf "$tmp" >/dev/null; then
    run_root install -m 0440 -o root -g wheel "$tmp" /etc/sudoers.d/vpnc
    log "Passwordless sudo for ${user}: ${MANAGER_PATH} (remove: sudo rm /etc/sudoers.d/vpnc)"
  else
    log "Skipped the passwordless sudo rule (visudo rejected it)"
  fi
  rm -f "$tmp"
}

# macOS: a reinstall restarts the icon on the new binary, but only if it was running; whether the
# icon exists at all (menubar / web / both) is chosen in `vpnc configure`, and a removed icon stays off.
enable_menubar() {
  [[ "$(uname -s)" == "Darwin" && -x "$LIB_INSTALL_DIR/VpncBar" ]] || return 0
  local user="${SUDO_USER:-$(id -un)}" home
  [[ "$user" != "root" ]] || return 0
  home="$(eval echo "~${user}")"
  [[ -f "${home}/Library/LaunchAgents/com.makrelbka.vpnc.menubar.plist" ]] || return 0
  if [[ "$(id -u)" -eq 0 ]]; then
    sudo -u "$user" "$MANAGER_PATH" menubar on || log "Could not restart the menu-bar icon (run: vpnc menubar on)"
  else
    "$MANAGER_PATH" menubar on || log "Could not restart the menu-bar icon (run: vpnc menubar on)"
  fi
}

bootstrap() {
  local no_configure="0"
  if [[ "${1:-}" == "--no-configure" ]]; then
    no_configure="1"
  fi

  stage_sources

  # shellcheck source=lib/common.sh
  source "$SRC_DIR/lib/common.sh"
  VPNC_OS="$(detect_os)"
  # shellcheck source=lib/linux.sh
  source "$SRC_DIR/lib/${VPNC_OS}.sh"

  log "Detected OS: $VPNC_OS"

  ensure_sudo
  os_ensure_deps
  # sing-box is the legacy engine: when this install already runs it, mihomo is not downloaded.
  if [[ "$(jq -r '.engine // ""' /etc/mihomo/control.json 2>/dev/null)" != "sing-box" ]]; then
    install_mihomo
  fi
  install_manager
  install_sudoers
  enable_menubar

  log "Bootstrap completed"
  echo
  echo "Use these commands:"
  echo "  vpnc configure"
  echo "  vpnc status"
  echo "  vpnc start|stop|restart"
  echo
  echo "Compatibility alias:"
  echo "  makrelbka-vpnc configure"
  echo "  makrelbka-vpnc status"
  echo "  makrelbka-vpnc start|stop|restart"
  echo

  if [[ "$no_configure" == "0" ]]; then
    "$MANAGER_PATH" configure
  else
    log "Skipping interactive configure (--no-configure)"
  fi
}

if [[ $SKIP_BOOTSTRAP -eq 1 ]]; then
  if [[ -f "$MANAGER_PATH" ]]; then
    "$MANAGER_PATH" "$@"
  elif [[ -f "$LEGACY_MANAGER_PATH" ]]; then
    "$LEGACY_MANAGER_PATH" "$@"
  else
    echo "[ERROR] Manager not found at $MANAGER_PATH or $LEGACY_MANAGER_PATH" >&2
    exit 1
  fi
else
  bootstrap "$@"
fi
