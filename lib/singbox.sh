# shellcheck shell=bash
# Legacy engine: sing-box. Kept for backward compatibility only (mihomo is the default engine;
# sing-box is chosen in `configure --advanced` and is downloaded only then). Reduced feature set:
# no priority server, no automatic subscription refresh (`vpnc refresh` re-fetches and restarts),
# and the server-list CLI commands (servers/ping/config) are mihomo-only. Same groups as mihomo
# (PROXY selector, AUTO url-test) so `use`, `mode`, `ip`, `speed` and the panel keep working.

SINGBOX_BIN="/usr/local/bin/sing-box"
SINGBOX_DIR="/etc/sing-box"
SINGBOX_SUB_CACHE="${SINGBOX_DIR}/sub.cache"

singbox_arch() {
  case "$(uname -m)" in
    x86_64|amd64) echo "amd64" ;;
    aarch64|arm64) echo "arm64" ;;
    armv7l) echo "armv7" ;;
    *) die "No sing-box build for architecture: $(uname -m)" ;;
  esac
}

# Downloads the pinned release (SING_BOX_VERSION, default below) when the binary is missing.
install_singbox() {
  [[ -x "$SINGBOX_BIN" ]] && return 0
  ensure_cmd curl tar
  local arch version url tmp bin
  arch="$(singbox_arch)"
  version="${SING_BOX_VERSION:-1.12.20}"
  url="https://github.com/SagerNet/sing-box/releases/download/v${version}/sing-box-${version}-${OS_NAME_RELEASE}-${arch}.tar.gz"
  tmp="$(mktemp -d)"
  log "Downloading sing-box ${version}"
  curl -fsSL "$url" -o "$tmp/sb.tar.gz" || { rm -rf "$tmp"; die "Could not download $url (check SING_BOX_VERSION)"; }
  tar -xzf "$tmp/sb.tar.gz" -C "$tmp"
  bin="$(find "$tmp" -type f -name sing-box | head -n1)"
  [[ -n "$bin" ]] || { rm -rf "$tmp"; die "sing-box binary not found in the archive"; }
  run_root install -d -m 0755 /usr/local/bin
  run_root install -m 0755 "$bin" "$SINGBOX_BIN"
  rm -rf "$tmp"
  log "Installed sing-box to $SINGBOX_BIN"
}

# Subscription text: fresh download, else the cached copy of the last good one.
singbox_subscription_text() {
  local raw text
  if raw="$(curl -fsSL --compressed --max-time 20 "$ST_URL" 2>/dev/null)" \
     && text="$(decode_subscription_text "$raw" 2>/dev/null)" && [[ -n "$text" ]]; then
    run_root install -d -m 0755 "$SINGBOX_DIR"
    printf '%s\n' "$text" | run_root tee "$SINGBOX_SUB_CACHE" >/dev/null
    run_root chmod 0600 "$SINGBOX_SUB_CACHE"
    printf '%s\n' "$text"
  elif run_root test -f "$SINGBOX_SUB_CACHE"; then
    warn "Could not download the subscription, using the saved copy"
    run_root cat "$SINGBOX_SUB_CACHE"
  else
    die "Could not download the subscription: $ST_URL"
  fi
}

# Sets SUBSCRIPTION_TAGS_JSON / SUBSCRIPTION_PROXIES_JSON from subscription text ($1).
# Same name rules as the mihomo provider: SUB_EXCLUDE nodes are dropped, duplicates get " #N".
build_outbounds_from_subscription() {
  local text="$1" line name base n outbound seen=$'\n'
  local -a tags=() items=()
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ -n "$line" && "$(detect_uri_scheme "$line")" != "unknown" ]] || continue
    if [[ "$line" == *"#"* ]]; then name="$(url_decode "${line#*#}")"; else name=""; fi
    [[ -n "$name" ]] || name="node-$(( ${#items[@]} + 1 ))"
    grep -qE "$SUB_EXCLUDE" <<<"$name" && continue
    base="$name"; n=2
    while [[ "$seen" == *$'\n'"$name"$'\n'* ]]; do name="${base} #${n}"; n=$((n + 1)); done
    seen="${seen}${name}"$'\n'
    outbound="$(build_outbound_from_uri "$line" "" 2>/dev/null)" || { warn "Skipped node (could not parse): $name"; continue; }
    tags+=("$name")
    items+=("$(jq -c --arg tag "$name" '.tag = $tag' <<<"$outbound")")
  done <<<"$text"
  [[ ${#items[@]} -gt 0 ]] || die "Could not parse any server from the subscription"
  SUBSCRIPTION_TAGS_JSON="$(printf '%s\n' "${tags[@]}" | jq -R . | jq -s .)"
  SUBSCRIPTION_PROXIES_JSON="$(printf '%s\n' "${items[@]}" | jq -s .)"
}

# Rules file -> sing-box route rules. "vpn" uses a selector without a direct member.
compile_singbox_rules() {
  seed_rules_file_if_missing
  run_root jq -c '
    def cond_keys: ["domain","domain_suffix","domain_keyword","domain_regex","ip_cidr","port","port_range","process_name","package_name","network","protocol"];
    [ .rules[] | select(.switch == true) | . as $r
      | (if $r.outbound == "direct" then "direct"
         elif $r.outbound == "vpn" then "VPN"
         else "PROXY" end) as $t
      | (cond_keys | map(select($r[.] != null and ($r[.] | length) > 0))) as $keys
      | select(($keys | length) > 0)
      | if ($keys | length) == 1 then { ($keys[0]): $r[$keys[0]], outbound: $t }
        else { type: "logical", mode: (if $r.or == false then "and" else "or" end),
               rules: [ $keys[] as $k | { ($k): $r[$k] } ], outbound: $t } end ]
  ' "$RULES_FILE"
}

# Domain-only direct groups also resolve through the system DNS (corporate/split-DNS names).
compile_singbox_dns_rules() {
  jq -c '
    def domain_keys: ["domain","domain_suffix","domain_keyword","domain_regex"];
    [ .[] | select(.outbound == "direct")
      | select(if .type == "logical" then (.rules | all(keys[0] as $k | (domain_keys | index($k)) != null))
               else (((keys - ["outbound"])[0]) as $k | (domain_keys | index($k)) != null) end)
      | (del(.outbound) + {server: "local"}) ]
  ' <<<"$1"
}

# build_singbox_config — prints the sing-box config from ST_* (state globals).
build_singbox_config() {
  local rules dns_rules auto_route outbounds
  rules="$(compile_singbox_rules)"
  dns_rules="$(compile_singbox_dns_rules "$rules")"
  auto_route=false
  [[ "$ST_SCOPE" == "all" ]] && auto_route=true
  control_endpoint

  if [[ "$ST_MODE" == "subscription" ]]; then
    build_outbounds_from_subscription "$(singbox_subscription_text)"
    outbounds="$(jq -cn --argjson proxies "$SUBSCRIPTION_PROXIES_JSON" --argjson tags "$SUBSCRIPTION_TAGS_JSON" --arg probe "$PROBE_URL" '
      [{type: "selector", tag: "VPN", outbounds: ["AUTO"], default: "AUTO"},
       {type: "selector", tag: "PROXY", outbounds: (["AUTO"] + $tags + ["direct"]), default: "AUTO"},
       {type: "urltest", tag: "AUTO", outbounds: $tags, url: $probe, interval: "3m", tolerance: 50}]
      + $proxies + [{type: "direct", tag: "direct"}]')"
  else
    [[ -n "$ST_SBOUT" && "$ST_SBOUT" != "null" ]] || die "No saved server for sing-box: run configure again"
    outbounds="$(jq -cn --argjson ob "$ST_SBOUT" '
      [{type: "selector", tag: "VPN", outbounds: ["SERVER"], default: "SERVER"},
       {type: "selector", tag: "PROXY", outbounds: ["SERVER", "direct"], default: "SERVER"},
       ($ob | .tag = "SERVER"), {type: "direct", tag: "direct"}]')"
  fi

  jq -n --argjson outbounds "$outbounds" --argjson rules "$rules" --argjson dns_rules "$dns_rules" \
    --argjson auto_route "$auto_route" --argjson auto_redirect "${OS_AUTO_REDIRECT:-false}" \
    --arg tun_name "${OS_TUN_INTERFACE:-}" --argjson dashboard "$ST_DASH" \
    --arg ctl_bind "$CTL_BIND" --arg ctl_secret "$CTL_SECRET" --arg ui_dir "$CLASH_UI_DIR" '
    {
      log: {level: "info"},
      dns: {servers: [{type: "tls", tag: "cloudflare", server: "1.1.1.1"},
                      {type: "tls", tag: "google", server: "8.8.8.8"},
                      {type: "local", tag: "local"}],
            rules: $dns_rules, final: "cloudflare"},
      inbounds: [({type: "tun", tag: "tun-in", address: ["198.18.0.1/30"], auto_route: $auto_route,
                   auto_redirect: ($auto_redirect and $auto_route), strict_route: true, mtu: 1500, stack: "system"}
                  + (if $tun_name != "" then {interface_name: $tun_name} else {} end))],
      outbounds: $outbounds,
      route: {auto_detect_interface: true, default_domain_resolver: "cloudflare",
              rules: ([{action: "sniff"}, {protocol: "dns", action: "hijack-dns"}] + $rules),
              final: "PROXY"},
      experimental: {clash_api: ({external_controller: $ctl_bind, secret: $ctl_secret, default_mode: "rule"}
        + (if $dashboard then {external_ui: $ui_dir,
             external_ui_download_url: "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip",
             external_ui_download_detour: "direct"} else {} end))}
    }'
}
