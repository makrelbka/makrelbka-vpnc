# shellcheck shell=bash
# Linux layer for vpnc: package managers, systemd service, nftables/ip-rule
# selected-users routing. Implements the os_* interface used by lib/common.sh.

OS_NAME_RELEASE="linux"          # asset name in mihomo releases
OS_DEFAULT_CLASH_BIND="192.168.77.2:9090"   # the Wi-Fi hotspot's own address (wlan0-ap.service)
OS_AUTO_REDIRECT="true"          # mihomo tun auto-redirect is Linux-only (needs nftables)
OS_TUN_INTERFACE="sbtun"

SERVICE_NAME="mihomo"
SERVICE_FILE="/etc/systemd/system/mihomo.service"
GUARD_SERVICE_FILE="/etc/systemd/system/vpnc-guard.service"   # failover guard (lib/guard.sh)
os_default_iface() {
  ip route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}'
}

# Service identity of the engine (mihomo or the legacy sing-box; sing-box keeps the unit name
# old versions of vpnc used, so an old install is found and cleaned up).
os_engine_vars() {
  case "$1" in
    sing-box) SERVICE_NAME="sing-box" ;;
    *) SERVICE_NAME="mihomo" ;;
  esac
  SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
}

os_engine_installed() {
  [[ -f "/etc/systemd/system/$1.service" ]]
}

# Stops and deletes one engine's unit (and the old sing-box subscription timer).
os_engine_cleanup() {
  run_root systemctl disable --now "$1" 2>/dev/null || true
  run_root rm -f "/etc/systemd/system/$1.service"
  run_root rm -rf "/etc/systemd/system/$1.service.d"
  if [[ "$1" == "sing-box" ]]; then
    run_root systemctl disable --now vpnc-subscription.timer 2>/dev/null || true
    run_root rm -f /etc/systemd/system/vpnc-subscription.timer /etc/systemd/system/vpnc-subscription.service
  fi
  run_root systemctl daemon-reload 2>/dev/null || true
}

os_service_file() {
  echo "$SERVICE_FILE"
}

os_selected_users_supported() {
  return 0
}

install_packages() {
  if command -v apt-get >/dev/null 2>&1; then
    run_root apt-get update -y
    run_root apt-get install -y "$@"
  elif command -v dnf >/dev/null 2>&1; then
    run_root dnf install -y "$@"
  elif command -v yum >/dev/null 2>&1; then
    run_root yum install -y "$@"
  elif command -v pacman >/dev/null 2>&1; then
    run_root pacman -Sy --noconfirm "$@"
  elif command -v zypper >/dev/null 2>&1; then
    run_root zypper --non-interactive install "$@"
  elif command -v apk >/dev/null 2>&1; then
    run_root apk add --no-cache "$@"
  else
    die "Unsupported package manager. Install required runtime dependencies manually."
  fi
}

os_ensure_deps() {
  local missing_cmds=()
  local cmd

  for cmd in curl jq tar nft ip systemctl journalctl find install mktemp sed grep id base64; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
      missing_cmds+=("$cmd")
    fi
  done

  if (( ${#missing_cmds[@]} == 0 )); then
    return
  fi

  warn "Missing dependencies: ${missing_cmds[*]}"

  if command -v apt-get >/dev/null 2>&1; then
    install_packages curl ca-certificates jq tar nftables iproute2 systemd findutils coreutils grep sed util-linux
  elif command -v dnf >/dev/null 2>&1 || command -v yum >/dev/null 2>&1; then
    install_packages curl ca-certificates jq tar nftables iproute systemd findutils coreutils grep sed util-linux
  elif command -v pacman >/dev/null 2>&1; then
    install_packages curl ca-certificates jq tar nftables iproute2 systemd findutils coreutils grep sed util-linux
  elif command -v zypper >/dev/null 2>&1; then
    install_packages curl ca-certificates jq tar nftables iproute2 systemd findutils coreutils grep sed util-linux
  elif command -v apk >/dev/null 2>&1; then
    install_packages curl ca-certificates jq tar nftables iproute2 findutils coreutils grep sed util-linux
  else
    die "Unsupported package manager. Install dependencies manually: ${missing_cmds[*]}"
  fi
}

os_check_cmds() {
  ensure_cmd systemctl nft ip
}

wait_for_interface() {
  local ifname="$1"
  local timeout="${2:-15}"
  local i

  for i in $(seq 1 "$timeout"); do
    if run_root ip link show "$ifname" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done

  return 1
}

write_service_file() {
  local tmp_unit
  tmp_unit="$(mktemp)"
  cat > "$tmp_unit" <<UNIT_EOF
[Unit]
Description=${SERVICE_NAME}
After=network-online.target wlan0-ap.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=$(engine_bin) $(engine_run_args)
ExecStartPost=/usr/local/bin/vpnc _apply-selected-routing
ExecStopPost=-/usr/local/bin/vpnc _clear-selected-routing
Restart=always
RestartSec=3
LimitNOFILE=1048576
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
UNIT_EOF
  run_root install -m 0644 "$tmp_unit" "$SERVICE_FILE"
  rm -f "$tmp_unit"
  write_guard_service_file
}

write_guard_service_file() {
  local tmp_unit
  tmp_unit="$(mktemp)"
  cat > "$tmp_unit" <<UNIT_EOF
[Unit]
Description=vpnc failover guard
After=${SERVICE_NAME}.service
Wants=${SERVICE_NAME}.service

[Service]
Type=simple
ExecStart=/usr/local/bin/vpnc _guard
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT_EOF
  run_root install -m 0644 "$tmp_unit" "$GUARD_SERVICE_FILE"
  rm -f "$tmp_unit"
}

os_service_write() {
  write_service_file
}

os_service_reload() {
  run_root systemctl daemon-reload
}

os_service_enable() {
  run_root systemctl enable "$SERVICE_NAME"
  run_root systemctl enable vpnc-guard 2>/dev/null || true
}

os_service_disable() {
  run_root systemctl disable "$SERVICE_NAME"
  run_root systemctl disable vpnc-guard 2>/dev/null || true
}

os_service_start() {
  run_root systemctl start "$SERVICE_NAME"
  run_root systemctl start vpnc-guard 2>/dev/null || warn "Could not start vpnc-guard; priority server will not fail over"
}

os_service_stop() {
  run_root systemctl stop vpnc-guard 2>/dev/null || true
  run_root systemctl stop "$SERVICE_NAME"
}

os_service_restart() {
  run_root systemctl restart "$SERVICE_NAME"
  run_root systemctl restart vpnc-guard 2>/dev/null || warn "Could not restart vpnc-guard"
}

os_service_is_active() {
  run_root systemctl is-active --quiet "$SERVICE_NAME"
}

os_service_status() {
  run_root systemctl status "$SERVICE_NAME" --no-pager
}

os_service_logs() {
  run_root journalctl -u "$SERVICE_NAME" -f
}

os_service_remove() {
  run_root systemctl stop vpnc-guard 2>/dev/null || true
  run_root rm -f "$SERVICE_FILE" "$GUARD_SERVICE_FILE"
  run_root rm -rf "/etc/systemd/system/${SERVICE_NAME}.service.d"
}

delete_ip_rule_pref() {
  local pref="$1"
  while run_root ip rule del pref "$pref" 2>/dev/null; do :; done
}

clear_selected_routing() {
  run_root nft delete table inet vpnc 2>/dev/null || true
  delete_ip_rule_pref "$SELECTED_RULE_PREF"
  run_root ip route flush table "$SELECTED_ROUTE_TABLE" 2>/dev/null || true
}

clear_legacy_sing_box_routing() {
  run_root nft delete table inet sing-box 2>/dev/null || true
  delete_ip_rule_pref 9000
  delete_ip_rule_pref 9001
  delete_ip_rule_pref 9002
  delete_ip_rule_pref 9003
  run_root ip route flush table 2022 2>/dev/null || true
}

remove_custom_nft_files() {
  run_root rm -f "$NFT_FILE"
  run_root rmdir "$NFT_DIR" 2>/dev/null || true
}

write_custom_nft_file() {
  local include_uids_json="$1"
  local tmp_nft uid_set

  uid_set="$(jq -r 'map(tostring) | join(", ")' <<<"$include_uids_json")"
  [[ -n "$uid_set" ]] || die "No UIDs provided for selected-users mode"

  tmp_nft="$(mktemp)"
  cat > "$tmp_nft" <<NFT_EOF
table inet vpnc {
  chain output {
    type route hook output priority mangle; policy accept;
    meta mark $SELECTED_MARK_NFT return
    meta skuid { ${uid_set} } meta mark set $SELECTED_MARK_NFT
  }
}
NFT_EOF

  run_root install -d -m 0755 "$NFT_DIR"
  run_root install -m 0644 "$tmp_nft" "$NFT_FILE"
  rm -f "$tmp_nft"
}

apply_selected_routing_from_state() {
  ensure_runtime_dependencies
  ensure_cmd jq nft ip

  if ! run_root test -f "$STATE_FILE"; then
    clear_selected_routing
    return
  fi

  local user_scope include_uids_json
  user_scope="$(run_root jq -r '.user_scope // "all"' "$STATE_FILE")"

  if [[ "$user_scope" != "selected" ]]; then
    clear_selected_routing
    remove_custom_nft_files
    return
  fi

  include_uids_json="$(run_root jq -c '.include_uids // []' "$STATE_FILE")"
  if [[ "$include_uids_json" == "[]" ]]; then
    clear_selected_routing
    die "Selected-users mode requested, but include_uids is empty in $STATE_FILE"
  fi

  wait_for_interface "sbtun" 15 || die "sbtun interface did not appear in time"

  write_custom_nft_file "$include_uids_json"
  clear_selected_routing
  clear_legacy_sing_box_routing
  run_root ip route replace table "$SELECTED_ROUTE_TABLE" 198.18.0.0/30 dev sbtun src 198.18.0.1
  run_root ip route replace table "$SELECTED_ROUTE_TABLE" default via 198.18.0.2 dev sbtun
  run_root ip rule add fwmark "$SELECTED_MARK_HEX" lookup "$SELECTED_ROUTE_TABLE" pref "$SELECTED_RULE_PREF"
  run_root nft -f "$NFT_FILE"
}
