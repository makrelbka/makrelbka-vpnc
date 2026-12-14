# shellcheck shell=bash
# Shared logic for vpnc: mihomo config generation, URI/subscription parsing,
# rules, prompts. OS-specific pieces (service, deps, routing) live in lib/<os>.sh
# and are called through the os_* / *_selected_routing functions defined there.
# Compatible with bash 3.2 (macOS system bash) — no associative arrays.

export PATH="/usr/local/sbin:/usr/local/bin:/opt/homebrew/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

CONFIG_DIR="/etc/mihomo"
CONFIG_FILE="/etc/mihomo/config.yaml"
STATE_FILE="/etc/mihomo/vpnc-state.json"
NFT_DIR="/etc/mihomo/nftables.d"
NFT_FILE="${NFT_DIR}/vpnc-selected-users.nft"
SELECTED_MARK_HEX="0x2023"
SELECTED_MARK_NFT="0x00002023"
SELECTED_ROUTE_TABLE="10023"
SELECTED_RULE_PREF="8990"

RULES_FILE="${CONFIG_DIR}/vpnc-rules.json"
CLASH_UI_DIR="${CONFIG_DIR}/ui"
# Default IP:port suggested for the dashboard/API prompt. Comes from the OS layer
# (OS_DEFAULT_CLASH_BIND: the Wi-Fi hotspot address on Linux, loopback on macOS).
# Overridable via VPNC_CLASH_API_BIND; always confirmable/editable interactively
# when the dashboard is enabled during configure/subscribe.
CLASH_API_BIND="${VPNC_CLASH_API_BIND:-${OS_DEFAULT_CLASH_BIND:-127.0.0.1:9090}}"
# Local path or URL to a rules JSON ({"rules": [...]}) to seed $RULES_FILE from on first
# use. Neither is required — with no seed, rules start out empty and can be built up
# with `rules edit`/`rules toggle`.
RULES_SEED_PATH="${VPNC_RULES_SEED_PATH:-}"
RULES_SEED_URL="${VPNC_RULES_SEED_URL:-}"
# How often mihomo re-downloads the saved subscription itself (proxy-providers `interval`).
SUBSCRIPTION_REFRESH_SEC="${VPNC_SUBSCRIPTION_REFRESH_SEC:-300}"
# mihomo's external controller without the web UI listens on VPNC_CONTROL_BIND (loopback)
# with a random secret kept in the state file; vpnc uses it to reload and refresh.
CONTROL_BIND_DEFAULT="${VPNC_CONTROL_BIND:-127.0.0.1:9099}"
MIHOMO_BIN="/usr/local/bin/mihomo"
PROVIDERS_DIR="${CONFIG_DIR}/providers"
# Engine: mihomo (default) or sing-box (legacy, `configure --advanced`). engine_setup switches
# the paths and the OS service identity; bin/vpnc runs engine_init after loading the OS layer.
ENGINE="mihomo"
PROBE_URL="https://www.gstatic.com/generate_204"
# Torrent-only / whitelist-CDN nodes of the provider, never wanted in the pool (same as clash/gen.py).
SUB_EXCLUDE="Торрент|Белые списки"
# vpnc speed: a big file through the VPN path, and a Russian one fetched on the physical interface.
SPEED_URL_FOREIGN="${VPNC_SPEED_URL_FOREIGN:-https://speed.cloudflare.com/__down?bytes=25000000}"
SPEED_URL_RU="${VPNC_SPEED_URL_RU:-https://mirror.yandex.ru/ubuntu/ls-lR.gz}"
# Address/secret of the controller for tools that run without sudo (CLI, menu-bar icon).
CONTROL_FILE="${CONFIG_DIR}/control.json"

SUDO=""
if [[ "${EUID}" -ne 0 ]]; then
  if ! command -v sudo >/dev/null 2>&1; then
    echo "[ERROR] Run as root or install sudo" >&2
    exit 1
  fi
  SUDO="sudo"
fi

log() {
  echo "[INFO] $*" >&2
}

warn() {
  echo "[WARN] $*" >&2
}

die() {
  echo "[ERROR] $*" >&2
  exit 1
}

run_root() {
  if [[ -n "$SUDO" ]]; then
    "$SUDO" "$@"
  else
    "$@"
  fi
}

detect_os() {
  case "$(uname -s)" in
    Linux) echo "linux" ;;
    Darwin) echo "macos" ;;
    *) die "Unsupported OS: $(uname -s) (supported: Linux, macOS)" ;;
  esac
}

# Kept as a thin alias so call sites stay OS-agnostic; the real work is os_ensure_deps.
ensure_runtime_dependencies() {
  os_ensure_deps
}

ensure_cmd() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "Required command is missing: $c"
  done
}

url_decode() {
  local data="${1//+/ }"
  printf '%b' "${data//%/\\x}"
}

# uri_q <default> <key>...: value of the first non-empty query key from $URI_QUERY
# (already stripped of '?' and '#fragment'), URL-decoded, else <default>.
uri_q() {
  local def="$1" key pair v
  local -a pairs=()
  shift

  if [[ -n "${URI_QUERY:-}" ]]; then
    IFS='&' read -r -a pairs <<<"$URI_QUERY"
    for key in "$@"; do
      for pair in ${pairs[@]+"${pairs[@]}"}; do
        if [[ "${pair%%=*}" == "$key" && "$pair" == *"="* ]]; then
          v="$(url_decode "${pair#*=}")"
          if [[ -n "$v" ]]; then
            printf '%s' "$v"
            return
          fi
        fi
      done
    done
  fi

  printf '%s' "$def"
}

decode_base64_urlsafe() {
  local data="$1"
  local rem

  data="${data//-/+}"
  data="${data//_/\/}"
  rem=$(( ${#data} % 4 ))
  if [[ $rem -eq 2 ]]; then
    data="${data}=="
  elif [[ $rem -eq 3 ]]; then
    data="${data}="
  elif [[ $rem -eq 1 ]]; then
    die "Invalid base64 payload"
  fi

  printf '%s' "$data" | base64 -d 2>/dev/null || die "Failed to decode base64 payload"
}

build_vless_outbound_from_uri() {
  local uri="$1"
  local mode="${2:-}"

  local no_scheme="${uri#vless://}"
  [[ "$no_scheme" == *"@"* ]] || die "Invalid URI: missing @"

  local uuid="${no_scheme%%@*}"
  local rest="${no_scheme#*@}"
  local host_port query

  if [[ "$rest" == *"?"* ]]; then
    host_port="${rest%%\?*}"
    query="${rest#*\?}"
  else
    host_port="$rest"
    query=""
  fi

  host_port="${host_port%%/*}"
  query="${query%%#*}"

  local server port
  if [[ "$host_port" =~ ^\[([0-9a-fA-F:]+)\]:(.+)$ ]]; then
    server="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
  elif [[ "$host_port" == *":"* ]]; then
    server="${host_port%:*}"
    port="${host_port##*:}"
  else
    die "Invalid URI: missing host:port"
  fi

  [[ -n "$uuid" ]] || die "UUID is missing in URI"
  [[ "$port" =~ ^[0-9]+$ ]] || die "Invalid port in URI: $port"

  URI_QUERY="$query"

  local security sni flow fp pbk sid alpn network ws_path ws_host grpc_service
  security="$(uri_q "" security)"
  sni="$(uri_q "" sni serverName servername)"
  flow="$(uri_q "" flow)"
  fp="$(uri_q chrome fp fingerprint)"
  pbk="$(uri_q "" pbk publicKey)"
  sid="$(uri_q "" sid shortid shortId)"
  alpn="$(uri_q "" alpn)"
  network="$(uri_q tcp type network)"
  ws_path="$(uri_q "" path)"
  ws_host="$(uri_q "" host)"
  grpc_service="$(uri_q "" serviceName service_name)"

  local outbound
  outbound="$(jq -n \
    --arg server "$server" \
    --argjson server_port "$port" \
    --arg uuid "$uuid" \
    --arg flow "$flow" \
    '{
      type: "vless",
      tag: "proxy-out",
      server: $server,
      server_port: $server_port,
      uuid: $uuid
    }
    + (if $flow != "" then {flow: $flow} else {} end)
  ')"

  if [[ "$mode" == "reality" || "$security" == "reality" ]]; then
    [[ -n "$pbk" ]] || die "Reality public key (pbk/publicKey) is missing"

    outbound="$(jq \
      --arg sni "$sni" \
      --arg server "$server" \
      --arg pbk "$pbk" \
      --arg sid "$sid" \
      --arg fp "$fp" \
      --arg alpn "$alpn" '
      . + {
        tls: {
          enabled: true,
          server_name: (if $sni != "" then $sni else $server end),
          utls: {
            enabled: true,
            fingerprint: (if $fp != "" then $fp else "chrome" end)
          },
          reality: {
            enabled: true,
            public_key: $pbk,
            short_id: $sid
          }
        }
      }
      | if $alpn != "" then .tls.alpn = ($alpn | split(",")) else . end
    ' <<<"$outbound")"
  else
    if [[ "$security" == "tls" || -n "$sni" ]]; then
      outbound="$(jq \
        --arg sni "$sni" \
        --arg server "$server" \
        --arg alpn "$alpn" '
        . + {
          tls: {
            enabled: true,
            server_name: (if $sni != "" then $sni else $server end)
          }
        }
        | if $alpn != "" then .tls.alpn = ($alpn | split(",")) else . end
      ' <<<"$outbound")"
    fi
  fi

  if [[ "$network" == "ws" ]]; then
    outbound="$(jq \
      --arg ws_path "${ws_path:-/}" \
      --arg ws_host "$ws_host" '
      . + {
        transport: {
          type: "ws",
          path: $ws_path
        }
      }
      | if $ws_host != "" then .transport.headers = {Host: $ws_host} else . end
    ' <<<"$outbound")"
  elif [[ "$network" == "grpc" ]]; then
    outbound="$(jq \
      --arg service_name "$grpc_service" '
      . + {
        transport: {
          type: "grpc",
          service_name: $service_name
        }
      }
    ' <<<"$outbound")"
  fi

  echo "$outbound" | jq -c .
}

build_shadowsocks_outbound_from_uri() {
  local uri="$1"
  local no_scheme="${uri#ss://}"
  local fragment=""
  local query=""
  local host_port=""
  local userinfo=""
  local decoded=""
  local method=""
  local password=""
  local server=""
  local port=""

  if [[ "$no_scheme" == *"#"* ]]; then
    fragment="${no_scheme#*#}"
    no_scheme="${no_scheme%%#*}"
  fi

  if [[ "$no_scheme" == *"?"* ]]; then
    query="${no_scheme#*\?}"
    no_scheme="${no_scheme%%\?*}"
  fi

  if [[ "$no_scheme" == *"@"* ]]; then
    userinfo="${no_scheme%%@*}"
    host_port="${no_scheme#*@}"
    if [[ "$userinfo" != *:* ]]; then
      userinfo="$(decode_base64_urlsafe "$userinfo")"
    fi
  else
    decoded="$(decode_base64_urlsafe "$no_scheme")"
    [[ "$decoded" == *"@"* ]] || die "Invalid ss:// URI"
    userinfo="${decoded%%@*}"
    host_port="${decoded#*@}"
  fi

  [[ "$userinfo" == *:* ]] || die "Invalid ss:// credentials"
  method="${userinfo%%:*}"
  password="${userinfo#*:}"

  if [[ "$host_port" =~ ^\[([0-9a-fA-F:]+)\]:(.+)$ ]]; then
    server="${BASH_REMATCH[1]}"
    port="${BASH_REMATCH[2]}"
  elif [[ "$host_port" == *":"* ]]; then
    server="${host_port%:*}"
    port="${host_port##*:}"
  else
    die "Invalid ss:// URI: missing host:port"
  fi

  [[ -n "$method" ]] || die "Shadowsocks method is missing"
  [[ -n "$password" ]] || die "Shadowsocks password is missing"
  [[ "$port" =~ ^[0-9]+$ ]] || die "Invalid port in ss:// URI: $port"

  jq -cn \
    --arg server "$server" \
    --argjson server_port "$port" \
    --arg method "$method" \
    --arg password "$password" '
    {
      type: "shadowsocks",
      tag: "proxy-out",
      server: $server,
      server_port: $server_port,
      method: $method,
      password: $password
    }
  '
}

build_outbound_from_uri() {
  local uri="$1"
  local mode="${2:-}"

  case "$uri" in
    vless://*)
      build_vless_outbound_from_uri "$uri" "$mode"
      ;;
    ss://*)
      build_shadowsocks_outbound_from_uri "$uri"
      ;;
    *)
      die "Only vless:// and ss:// URIs are supported"
      ;;
  esac
}

build_outbound_from_xray_json() {
  local json="$1"

  jq -c '
    . as $x
    | .settings.vnext[0] as $v
    | $v.users[0] as $u
    | {
        type: "vless",
        tag: "proxy-out",
        server: $v.address,
        server_port: ($v.port | tonumber),
        uuid: $u.id
      }
    + (if ($u.flow // "") != "" then {flow: $u.flow} else {} end)
    + (
      if (($x.streamSettings.security // "") == "reality") then
        {
          tls: {
            enabled: true,
            server_name: ($x.streamSettings.realitySettings.serverName // $v.address),
            utls: {
              enabled: true,
              fingerprint: ($x.streamSettings.realitySettings.fingerprint // "chrome")
            },
            reality: {
              enabled: true,
              public_key: $x.streamSettings.realitySettings.publicKey,
              short_id: ($x.streamSettings.realitySettings.shortId // "")
            }
          }
        }
      elif (($x.streamSettings.security // "") == "tls") then
        {
          tls: {
            enabled: true,
            server_name: ($x.streamSettings.tlsSettings.serverName // $v.address)
          }
        }
      else
        {}
      end
    )
    + (
      if (($x.streamSettings.network // "tcp") == "ws") then
        (
          {
            transport: {
              type: "ws",
              path: ($x.streamSettings.wsSettings.path // "/")
            }
          }
          | if (($x.streamSettings.wsSettings.headers.Host // "") != "") then
              .transport.headers = {Host: $x.streamSettings.wsSettings.headers.Host}
            else
              .
            end
        )
      elif (($x.streamSettings.network // "tcp") == "grpc") then
        {
          transport: {
            type: "grpc",
            service_name: ($x.streamSettings.grpcSettings.serviceName // "")
          }
        }
      else
        {}
      end
    )
  ' <<<"$json"
}

build_outbound_from_json() {
  local json="$1"
  local mode="$2"
  local outbound=""

  echo "$json" | jq -e . >/dev/null 2>&1 || die "Invalid JSON"

  if echo "$json" | jq -e '.outbounds and (.outbounds | type == "array")' >/dev/null 2>&1; then
    outbound="$(echo "$json" | jq -c '(.outbounds | map(select((.type // .protocol) == "vless")) | .[0]) // empty')"
  fi

  if [[ -z "$outbound" || "$outbound" == "null" ]]; then
    if echo "$json" | jq -e '(.type // .protocol) == "vless"' >/dev/null 2>&1; then
      outbound="$(echo "$json" | jq -c '.')"
    fi
  fi

  if [[ -z "$outbound" || "$outbound" == "null" ]]; then
    if echo "$json" | jq -e '.protocol == "vless" and .settings.vnext[0] and .settings.vnext[0].users[0]' >/dev/null 2>&1; then
      outbound="$(build_outbound_from_xray_json "$json")"
    fi
  fi

  [[ -n "$outbound" && "$outbound" != "null" ]] || die "Could not extract VLESS outbound from JSON"

  outbound="$(echo "$outbound" | jq -c '
    .type = "vless"
    | .tag = "proxy-out"
    | .server_port = (.server_port | tonumber)
  ')"

  echo "$outbound" | jq -e '.server and .server_port and .uuid' >/dev/null 2>&1 \
    || die "Outbound must include server, server_port and uuid"

  if [[ "$mode" == "reality" ]]; then
    echo "$outbound" | jq -e '.tls.reality.enabled == true and (.tls.reality.public_key | length > 0)' >/dev/null 2>&1 \
      || die "Selected VLESS+REALITY, but JSON does not contain tls.reality.public_key"
  fi

  echo "$outbound"
}

select_mode() {
  local choice
  while true; do
    echo >&2
    echo "Select VPN type:" >&2
    echo "  1) VLESS + REALITY" >&2
    echo "  2) VLESS" >&2
    read -r -p "Enter number [1-2] (default: 1): " choice
    choice="${choice:-1}"

    case "$choice" in
      1)
        echo "reality"
        return
        ;;
      2)
        echo "vless"
        return
        ;;
      *)
        echo "Invalid choice" >&2
        ;;
    esac
  done
}

detect_uri_scheme() {
  local uri="$1"
  case "$uri" in
    vless://*) echo "vless" ;;
    ss://*) echo "ss" ;;
    *) echo "unknown" ;;
  esac
}

select_user_scope() {
  local choice

  if ! os_selected_users_supported; then
    echo "all"
    return
  fi

  while true; do
    echo >&2
    echo "Apply VPN for:" >&2
    echo "  1) All users" >&2
    echo "  2) Only selected users" >&2
    echo "     note: implemented via custom nftables UID rules (Linux only)" >&2
    read -r -p "Enter number [1-2] (default: 1): " choice
    choice="${choice:-1}"

    case "$choice" in
      1)
        echo "all"
        return
        ;;
      2)
        echo "selected"
        return
        ;;
      *)
        echo "Invalid choice" >&2
        ;;
    esac
  done
}

read_selected_user_uids() {
  local input user uid
  local -a users=()
  local -a uids=()

  echo
  read -r -p "Enter usernames separated by spaces: " input

  [[ -n "${input//[[:space:]]/}" ]] || die "No usernames provided"

  read -r -a users <<<"$input"

  for user in "${users[@]}"; do
    if ! id "$user" >/dev/null 2>&1; then
      die "User does not exist: $user"
    fi

    uid="$(id -u "$user")"
    uids+=("$uid")
  done

  printf '%s\n' "${uids[@]}" | jq -R 'tonumber' | jq -s .
}

read_json_payload() {
  local payload json_path
  echo >&2
  echo "Paste JSON below, then press Ctrl-D:" >&2
  payload="$(cat)"

  if [[ -z "${payload//[[:space:]]/}" ]]; then
    read -r -p "No JSON pasted. Enter path to JSON file: " json_path
    [[ -f "$json_path" ]] || die "File does not exist: $json_path"
    payload="$(cat "$json_path")"
  fi

  echo "$payload"
}

# detect_input_kind TEXT — what the user pasted: subscription (http/https URL), url (vless:// or
# ss:// key), json (starts with "{"), or unknown.
detect_input_kind() {
  case "$1" in
    http://*|https://*) echo "subscription" ;;
    vless://*|ss://*) echo "url" ;;
    "{"*) echo "json" ;;
    *) echo "unknown" ;;
  esac
}

# Single prompt of the simple wizard: sets INPUT_KIND and INPUT_VALUE. Accepts the value itself
# or a path to a file holding it; a multi-line JSON paste is read to its end.
read_any_input() {
  local line more
  echo >&2
  read -r -p "Paste a subscription URL, a server key (vless:// or ss://) or a JSON config: " line
  line="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"$line")"
  [[ -n "$line" ]] || die "Nothing pasted"
  if [[ -f "$line" ]]; then line="$(cat "$line")"; fi
  while [[ "${line:0:1}" == "{" ]] && ! jq -e . >/dev/null 2>&1 <<<"$line"; do
    IFS= read -r -t 1 more || break
    line="${line}"$'\n'"${more}"
  done
  INPUT_KIND="$(detect_input_kind "$line")"
  INPUT_VALUE="$line"
  [[ "$INPUT_KIND" != "unknown" ]] \
    || die "Not recognized. Expected https://… (subscription), vless://… or ss://… (server key), or a JSON config."
}

select_input_type() {
  local choice
  while true; do
    echo >&2
    echo "Config input format:" >&2
    echo "  1) VPN URL (vless://... or ss://...)" >&2
    echo "  2) JSON config" >&2
    echo "  3) Subscription URL (multiple servers)" >&2
    read -r -p "Enter number [1-3] (default: 1): " choice
    choice="${choice:-1}"

    case "$choice" in
      1)
        echo "url"
        return
        ;;
      2)
        echo "json"
        return
        ;;
      3)
        echo "subscription"
        return
        ;;
      *)
        echo "Invalid choice" >&2
        ;;
    esac
  done
}

read_subscription_url() {
  local url
  echo >&2
  read -r -p "Paste subscription URL: " url
  [[ -n "$url" ]] || die "Subscription URL is required"
  echo "$url"
}

select_dashboard_enabled() {
  local choice
  echo >&2
  read -r -p "Enable web dashboard (Clash-compatible UI)? [y/N]: " choice
  case "$choice" in
    y|Y|yes|Yes|YES)
      echo "true"
      ;;
    *)
      echo "false"
      ;;
  esac
}

is_macos() { [[ "$(uname -s)" == "Darwin" ]]; }

# Home of the user who ran the command, also under sudo.
login_home() {
  local home=""
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    home="$(eval echo "~${SUDO_USER}" 2>/dev/null)"
  fi
  [[ -n "$home" ]] || home="${HOME:-/root}"
  echo "$home"
}

MENUBAR_LABEL="com.makrelbka.vpnc.menubar"

menubar_plist() { echo "$1/Library/LaunchAgents/${MENUBAR_LABEL}.plist"; }
# Outside launchd's login scan; moving the file here keeps the user's icon preference.
menubar_saved_plist() { echo "$1/Library/Application Support/vpnc/${MENUBAR_LABEL}.plist"; }

menubar_is_configured() {
  local home
  home="$(login_home)"
  [[ -f "$(menubar_plist "$home")" || -f "$(menubar_saved_plist "$home")" ]]
}

# macOS wizard step: what controls the VPN. Sets ST_DASH (web panel) and WANT_MENUBAR (icon);
# Enter keeps what is set now (1 on a fresh install).
select_interface() {
  local def=1 choice
  if [[ "$ST_DASH" == "true" ]]; then def=2; menubar_is_configured && def=3; fi
  echo >&2
  echo "What do you want to control the VPN with?" >&2
  echo "  1) menubar        icon in the menu bar: on/off, servers, mode, rules" >&2
  echo "  2) web            web panel in the browser" >&2
  echo "  3) menubar + web  both" >&2
  read -r -p "Choose [1-3] (default: ${def}): " choice
  case "$choice" in 1|2|3) ;; *) choice="$def" ;; esac
  case "$choice" in
    1) ST_DASH="false"; WANT_MENUBAR="true" ;;
    2) ST_DASH="true";  WANT_MENUBAR="false" ;;
    3) ST_DASH="true";  WANT_MENUBAR="true" ;;
  esac
}

# Advanced wizard: macOS asks select_interface instead of the plain dashboard question.
ask_dashboard_advanced() {
  is_macos || ST_DASH="$(select_dashboard_enabled)"
  [[ "$ST_DASH" == "true" ]] && ST_BIND="$(select_clash_api_bind)"
  return 0
}

# Turns the icon on/off as the choice says; it belongs to the user's session, so under sudo it
# runs as the login user. Never fails the wizard.
apply_menubar_choice() {
  is_macos && [[ -n "${WANT_MENUBAR:-}" ]] || return 0
  local act="off"
  [[ "$WANT_MENUBAR" == "true" ]] && act="on"
  if [[ "${EUID}" -ne 0 ]]; then
    ( cmd_menubar "$act" ) || warn "Menu-bar icon not changed (build it: sudo bash ./install.sh --no-configure; needs swiftc)"
  elif [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    sudo -u "$SUDO_USER" /usr/local/bin/vpnc menubar "$act" || warn "Menu-bar icon not changed (run as your user: vpnc menubar $act)"
  else
    warn "Menu-bar icon not changed (run as your user: vpnc menubar $act)"
  fi
}

select_clash_api_bind() {
  local input
  echo >&2
  read -r -p "Dashboard bind address [IP:port] (default: ${CLASH_API_BIND}): " input
  if [[ -n "$input" ]]; then
    echo "$input"
  else
    echo "$CLASH_API_BIND"
  fi
}

# Optional "priority server" step of the wizard (see cmd_primary). Needs the parsed server
# list, so it runs after the subscription is downloaded. Enter = no priority server, or
# keep the current one when reconfiguring; 0 clears it. Sets SUB_PRIMARY.
select_primary_server() {
  local current="$SUB_PRIMARY" tags n=0 tag choice default_label
  tags="$(jq -r '.[]' <<<"$SUBSCRIPTION_TAGS_JSON")"
  echo >&2
  echo "Priority server (optional, advanced: stay on it, fall back to others if it fails, return when it is back):" >&2
  while IFS= read -r tag; do
    n=$((n + 1))
    printf '  %2d) %s\n' "$n" "$tag" >&2
  done <<<"$tags"
  if [[ -n "$current" ]]; then default_label="keep current: ${current}"; else default_label="none"; fi
  read -r -p "Enter number [1-${n}], 0 = none (default: ${default_label}): " choice
  if [[ -z "$choice" ]]; then
    return
  elif [[ "$choice" == "0" ]]; then
    SUB_PRIMARY=""
  elif [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= n )); then
    SUB_PRIMARY="$(sed -n "${choice}p" <<<"$tags")"
  else
    warn "Invalid choice, leaving the priority server as is"
  fi
}

# A well-known path the invoking (non-root) user can drop a rules JSON into without
# needing sudo, so "I already put a file there" in select_rules_source has somewhere
# fixed to point at. Resolves the real user's home even when running under sudo.
default_rules_candidate_path() {
  local home
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    home="$(eval echo "~${SUDO_USER}" 2>/dev/null)"
  fi
  [[ -n "${home:-}" ]] || home="${HOME:-/root}"
  echo "${home}/vpnc-rules.json"
}

# Rules prompt of the wizard (never in the unattended refresh): Enter = keep the current rules,
# or the built-in `ru` preset when there are none; otherwise a file, a URL, a vpncr: string
# or a preset name. Formats are detected by content (see cmd_rules_import).
select_rules_source() {
  local src
  echo >&2
  if run_root test -f "$RULES_FILE"; then
    echo "Rules (what bypasses the VPN): $(run_root jq '.rules | length' "$RULES_FILE" 2>/dev/null || echo '?') group(s) set." >&2
    read -r -p "File, URL, vpncr: string or preset name (Enter = keep current): " src
    [[ -z "$src" ]] || cmd_rules_import "$src"
  else
    echo "Rules (what bypasses the VPN):" >&2
    read -r -p "File, URL, vpncr: string or preset name (Enter = built-in 'ru': Russian sites and popular services go direct): " src
    cmd_rules_import "${src:-ru}"
  fi
}

# ---------------------------------------------------------------------------
# Engines (mihomo default; sing-box legacy, see lib/singbox.sh)
# ---------------------------------------------------------------------------

engine_bin() {
  if [[ "$ENGINE" == "sing-box" ]]; then echo "${SINGBOX_BIN:-/usr/local/bin/sing-box}"; else echo "$MIHOMO_BIN"; fi
}

# Arguments the service passes to the engine binary.
engine_run_args() {
  if [[ "$ENGINE" == "sing-box" ]]; then echo "run -D /etc/sing-box -c /etc/sing-box/config.json"
  else echo "-d ${CONFIG_DIR}"; fi
}

engine_setup() {
  ENGINE="$1"
  if [[ "$ENGINE" == "sing-box" ]]; then CONFIG_FILE="/etc/sing-box/config.json"; else CONFIG_FILE="${CONFIG_DIR}/config.yaml"; fi
  os_engine_vars "$ENGINE"
}

# Engine from control.json (readable without sudo); mihomo when unknown.
engine_init() {
  local e=""
  if [[ -r "$CONTROL_FILE" ]]; then e="$(jq -r '.engine // ""' "$CONTROL_FILE" 2>/dev/null || true)"; fi
  [[ "$e" == "sing-box" ]] || e="mihomo"
  engine_setup "$e"
}

build_engine_config() {
  if [[ "$ENGINE" == "sing-box" ]]; then build_singbox_config; else build_mihomo_config; fi
}

require_mihomo() {
  [[ "$ENGINE" != "sing-box" ]] || die "$1 works with the mihomo engine only (current: sing-box, legacy). Switch: $(basename "$0") configure --advanced"
}

select_engine() {
  local choice
  echo >&2
  echo "Engine:" >&2
  echo "  1) mihomo (recommended)" >&2
  echo "  2) sing-box (legacy, backward compatibility: no priority server, no automatic subscription refresh)" >&2
  read -r -p "Enter number [1-2] (default: ${1:-1}): " choice
  case "${choice:-${1:-1}}" in
    2) echo "sing-box" ;;
    *) echo "mihomo" ;;
  esac
}

# Stops and removes the OTHER engine's service, config and binary (after a switch or when an
# old sing-box install is found next to mihomo). Idempotent; state and rules are kept.
engine_cleanup() {
  local other="$1" bin
  os_engine_cleanup "$other"
  if [[ "$other" == "sing-box" ]]; then
    clear_legacy_sing_box_routing
    run_root rm -rf /etc/sing-box
    bin="${SINGBOX_BIN:-/usr/local/bin/sing-box}"
  else
    run_root rm -rf "$PROVIDERS_DIR" "${CONFIG_DIR}/config.yaml" "${CONFIG_DIR}"/config.backup-*.yaml
    bin="$MIHOMO_BIN"
  fi
  run_root rm -f "$bin"
}

# True when the other engine has anything installed (binary, config dir or service file).
engine_leftover() {
  local other="$1"
  if [[ "$other" == "sing-box" ]]; then
    [[ -e "${SINGBOX_BIN:-/usr/local/bin/sing-box}" || -d /etc/sing-box ]] || os_engine_installed sing-box
  else
    [[ -e "$MIHOMO_BIN" ]] || os_engine_installed mihomo
  fi
}

# ---------------------------------------------------------------------------
# State (/etc/mihomo/vpnc-state.json, 0600): everything the config is rebuilt from, so
# `rules apply`, `primary` and `subscribe <url>` can regenerate it without asking again.
# Fields: mode (single|subscription), user_scope, include_uids, dashboard_enabled,
# clash_api_bind, api_secret, url, primary, proxy (single mode: mihomo proxy object).
# ---------------------------------------------------------------------------

# Loads the state file into ST_* globals (defaults when there is no file yet).
load_state() {
  ST_MODE=""; ST_SCOPE="all"; ST_UIDS='[]'; ST_DASH="false"; ST_BIND="$CLASH_API_BIND"
  ST_SECRET=""; ST_URL=""; ST_PRIMARY=""; ST_PROXY="null"; ST_ENGINE="mihomo"; ST_SBOUT="null"
  run_root test -f "$STATE_FILE" || return 0
  local s
  s="$(run_root cat "$STATE_FILE")"
  ST_MODE="$(jq -r '.mode // ""' <<<"$s")"
  ST_SCOPE="$(jq -r '.user_scope // "all"' <<<"$s")"
  ST_UIDS="$(jq -c '.include_uids // []' <<<"$s")"
  ST_DASH="$(jq -r '.dashboard_enabled // false' <<<"$s")"
  ST_BIND="$(jq -r --arg d "$CLASH_API_BIND" '.clash_api_bind // $d' <<<"$s")"
  ST_SECRET="$(jq -r '.api_secret // ""' <<<"$s")"
  ST_URL="$(jq -r '.url // ""' <<<"$s")"
  ST_PRIMARY="$(jq -r '.primary // ""' <<<"$s")"
  ST_PROXY="$(jq -c '.proxy // null' <<<"$s")"
  ST_ENGINE="$(jq -r 'if .engine == "sing-box" then "sing-box" else "mihomo" end' <<<"$s")"
  ST_SBOUT="$(jq -c '.outbound // null' <<<"$s")"
  # Mode was not stored by older installs: a saved subscription URL means subscription.
  if [[ -z "$ST_MODE" ]]; then
    if [[ -n "$ST_URL" ]]; then ST_MODE="subscription"; else ST_MODE="single"; fi
  fi
}

save_state() {
  local tmp
  [[ -n "$ST_SECRET" ]] || ST_SECRET="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  tmp="$(mktemp)"
  jq -n \
    --arg mode "$ST_MODE" --arg user_scope "$ST_SCOPE" --argjson include_uids "$ST_UIDS" \
    --argjson dashboard_enabled "$ST_DASH" --arg clash_api_bind "$ST_BIND" \
    --arg api_secret "$ST_SECRET" --arg url "$ST_URL" --arg primary "$ST_PRIMARY" \
    --argjson proxy "$ST_PROXY" --arg engine "$ST_ENGINE" --argjson outbound "$ST_SBOUT" '
    {mode: $mode, user_scope: $user_scope, include_uids: $include_uids,
     dashboard_enabled: $dashboard_enabled, clash_api_bind: $clash_api_bind,
     api_secret: $api_secret, url: $url, primary: $primary, proxy: $proxy,
     engine: $engine, outbound: $outbound}
  ' > "$tmp"
  run_root install -d -m 0755 "$CONFIG_DIR"
  run_root install -m 0600 "$tmp" "$STATE_FILE"
  rm -f "$tmp"
  write_control_file
}

# Address and secret of mihomo's external controller: the dashboard address without a
# secret when the dashboard is on (it is local, as before), else loopback + random secret.
control_endpoint() {
  if [[ "$ST_DASH" == "true" ]]; then
    CTL_BIND="$ST_BIND"; CTL_SECRET=""
  else
    CTL_BIND="$CONTROL_BIND_DEFAULT"; CTL_SECRET="$ST_SECRET"
  fi
}

# api_call METHOD PATH [JSON_BODY] — talks to the running mihomo. The address and secret come
# from control.json (readable without sudo); without it, from the state file.
api_call() {
  local method="$1" path="$2" body="${3:-}" bind secret
  if [[ -r "$CONTROL_FILE" ]]; then
    bind="$(jq -r '.bind' "$CONTROL_FILE")"; secret="$(jq -r '.secret // ""' "$CONTROL_FILE")"
  else
    load_state
    control_endpoint
    bind="$CTL_BIND"; secret="$CTL_SECRET"
  fi
  if [[ -n "$body" ]]; then
    curl -fsS --max-time 10 -X "$method" -H "Authorization: Bearer ${secret}" \
      -H 'Content-Type: application/json' -d "$body" "http://${bind}${path}"
  else
    curl -fsS --max-time 10 -X "$method" -H "Authorization: Bearer ${secret}" "http://${bind}${path}"
  fi
}

# Writes control.json after every state save (macOS: group admin may read it, so the CLI
# and the menu-bar icon work without sudo; Linux: root only).
write_control_file() {
  local tmp
  control_endpoint
  tmp="$(mktemp)"
  jq -n --arg bind "$CTL_BIND" --arg secret "$CTL_SECRET" --argjson ui "$ST_DASH" --arg engine "$ST_ENGINE" \
    '{bind: $bind, secret: $secret, ui: $ui, engine: $engine}' > "$tmp"
  if [[ -n "${OS_CONTROL_FILE_GROUP:-}" ]]; then
    run_root install -m 0640 -g "$OS_CONTROL_FILE_GROUP" "$tmp" "$CONTROL_FILE"
  else
    run_root install -m 0600 "$tmp" "$CONTROL_FILE"
  fi
  rm -f "$tmp"
}

# ---------------------------------------------------------------------------
# Config generation. mihomo reads JSON as YAML, so the whole config is one jq program.
# ---------------------------------------------------------------------------

# sb_outbound_to_mihomo — stdin: sing-box outbound (what build_outbound_from_* produce),
# stdout: the same server as a mihomo proxy named SERVER. Only what those parsers emit.
sb_outbound_to_mihomo() {
  jq -c '
    if .type == "vless" then
      ({name: "SERVER", type: "vless", server: .server, port: .server_port, uuid: .uuid,
        udp: true, network: (.transport.type // "tcp")}
       + (if (.flow // "") != "" then {flow: .flow} else {} end)
       + (if .tls.enabled then
            ({tls: true, servername: (.tls.server_name // .server),
              "client-fingerprint": (.tls.utls.fingerprint // "chrome")}
             + (if .tls.alpn then {alpn: .tls.alpn} else {} end)
             + (if .tls.reality.enabled then
                  {"reality-opts": {"public-key": .tls.reality.public_key, "short-id": (.tls.reality.short_id // "")}}
                else {} end))
          else {} end)
       + (if .transport.type == "ws" then
            {"ws-opts": ({path: (.transport.path // "/")}
                         + (if .transport.headers then {headers: .transport.headers} else {} end))}
          else {} end)
       + (if .transport.type == "grpc" then
            {"grpc-opts": {"grpc-service-name": (.transport.service_name // "")}}
          else {} end))
    elif .type == "shadowsocks" then
      {name: "SERVER", type: "ss", server: .server, port: .server_port, cipher: .method, password: .password, udp: true}
    else error("unsupported outbound type: \(.type)") end
  '
}

# JSON array of mihomo rule strings from the rules file (same groups as before: switch,
# `or`, outbound direct/proxy/vpn). "vpn" is the fail-closed group: unlike the
# regular PROXY selector it never contains DIRECT, for services that must never
# expose the physical IP when the tunnel is down.
compile_mihomo_rules() {
  seed_rules_file_if_missing
  run_root jq -c '
    def rtype: {domain: "DOMAIN", domain_suffix: "DOMAIN-SUFFIX", domain_keyword: "DOMAIN-KEYWORD",
                domain_regex: "DOMAIN-REGEX", ip_cidr: "IP-CIDR", port: "DST-PORT", port_range: "DST-PORT",
                process_name: "PROCESS-NAME", network: "NETWORK"};
    def vals($r; $k): [$r[$k][]? | tostring | if $k == "port_range" then gsub(":"; "-") else . end];
    def term($k; $v): (if $k == "ip_cidr" and ($v | contains(":")) then "IP-CIDR6" else rtype[$k] end) + "," + $v;
    def line($k; $v; $t): term($k; $v) + "," + $t + (if $k == "ip_cidr" then ",no-resolve" else "" end);
    [ .rules[] | select(.switch == true) | . as $r
      | (if $r.outbound == "direct" then "DIRECT"
         elif $r.outbound == "vpn" then "VPN"
         else "PROXY" end) as $t
      | [ rtype | keys_unsorted[] | select(($r[.] // []) | length > 0) ] as $ks
      | if ($ks | length) == 0 then empty
        elif ($ks | length) == 1 or $r["or"] != false then
          $ks[] as $k | vals($r; $k)[] as $v | line($k; $v; $t)
        else
          "AND,(" + ([ $ks[] as $k | vals($r; $k) as $vs
            | if ($vs | length) == 1 then "(" + term($k; $vs[0]) + ")"
              else "(OR,(" + ([ $vs[] | "(" + term($k; .) + ")" ] | join(",")) + "))" end
          ] | join(",")) + ")," + $t
        end
    ]
  ' "$RULES_FILE"
}

# Domain patterns of direct groups made only of domain fields: resolved by the system DNS
# (corporate/split-DNS names that public DNS cannot answer) and kept out of fake-ip.
# keyword/regex conditions cannot be expressed as DNS patterns and are skipped.
compile_direct_domains() {
  seed_rules_file_if_missing
  run_root jq -c '
    def conds: ["domain","domain_suffix","domain_keyword","domain_regex","ip_cidr","port","port_range","process_name","package_name","network","protocol"];
    [ .rules[] | select(.switch == true and .outbound == "direct") | . as $r
      | [ conds[] | select(($r[.] // []) | length > 0) ] as $ks
      | select(($ks | length) > 0 and ($ks | all(. as $k | ["domain","domain_suffix","domain_keyword","domain_regex"] | index($k))))
      | ($r.domain // [])[], (($r.domain_suffix // [])[] | "+." + .)
    ] | unique
  ' "$RULES_FILE"
}

# build_mihomo_config — prints the config JSON from ST_* (state globals) and CTL_*.
build_mihomo_config() {
  local rules direct auto_route sub_host=""
  rules="$(compile_mihomo_rules)"
  # The subscription is downloaded by mihomo itself through the same rules. With a priority server
  # PRIMARY starts as REJECT (no members until the download finishes), so without this rule the
  # download is rejected (EOF) and the servers never load: a dead end after every restart.
  if [[ "$ST_MODE" == "subscription" && -n "$ST_URL" ]]; then
    sub_host="${ST_URL#*://}"; sub_host="${sub_host%%[/:?]*}"
  fi
  direct="$(compile_direct_domains)"
  auto_route=false
  [[ "$ST_SCOPE" == "all" ]] && auto_route=true
  control_endpoint

  jq -n \
    --arg mode "$ST_MODE" --arg url "$ST_URL" --arg primary "$ST_PRIMARY" \
    --argjson proxy "$ST_PROXY" --argjson rules "$rules" --argjson direct "$direct" \
    --argjson auto_route "$auto_route" --argjson auto_redirect "${OS_AUTO_REDIRECT:-false}" \
    --arg tun_name "${OS_TUN_INTERFACE:-}" --argjson dashboard "$ST_DASH" --arg sub_host "$sub_host" \
    --arg ctl_bind "$CTL_BIND" --arg ctl_secret "$CTL_SECRET" --arg ui_dir "$CLASH_UI_DIR" \
    --arg probe "$PROBE_URL" --arg exclude "$SUB_EXCLUDE" --argjson refresh "$SUBSCRIPTION_REFRESH_SEC" '
    def esc: gsub("(?<c>[.^$|?*+()\\[\\]{}\\\\])"; "\\" + .c);
    def groups:
      if $mode == "subscription" then
        ([{name: "AUTO", type: "url-test", use: ["sub"], url: $probe, interval: 180, tolerance: 50, lazy: true}]
         + (if $primary != "" then
              # PRIMARY keeps REJECT as its first member: it is the default pick, so traffic fails
              # closed (not DIRECT) until the guard selects the priority server, and an empty
              # group (no node matches) cannot turn into DIRECT. Nothing here is probed: the
              # guard (lib/guard.sh) moves FAILOVER from real traffic, not from pings.
              [{name: "PRIMARY", type: "select", proxies: ["REJECT"], use: ["sub"],
                filter: ("^" + ($primary | esc) + "$")},
               {name: "BACKUP", type: "url-test", use: ["sub"],
                "exclude-filter": ("^" + ($primary | esc) + "$|" + $exclude),
                url: $probe, interval: 300, tolerance: 50, timeout: 8000, lazy: true},
               {name: "FAILOVER", type: "select", proxies: ["PRIMARY", "BACKUP"]}]
            else [] end)
         + [{name: "VPN", type: "select",
             proxies: (if $primary != "" then ["FAILOVER", "AUTO"] else ["AUTO"] end)},
            {name: "PROXY", type: "select", use: ["sub"],
             proxies: ((if $primary != "" then ["FAILOVER", "AUTO"] else ["AUTO"] end) + ["DIRECT"])}])
      else
        [{name: "VPN", type: "select", proxies: ["SERVER"]},
         {name: "PROXY", type: "select", proxies: ["SERVER", "DIRECT"]}]
      end;
    {
      mode: "rule", "log-level": "info", "allow-lan": false, ipv6: false, "unified-delay": true,
      "external-controller": $ctl_bind, secret: $ctl_secret,
      profile: {"store-selected": true},
      tun: ({enable: true, stack: "mixed", "auto-route": $auto_route, "auto-detect-interface": true,
             "strict-route": $auto_route, "dns-hijack": ["any:53"], mtu: 1500}
            + (if $tun_name != "" then {device: $tun_name} else {} end)
            + (if $auto_redirect and $auto_route then {"auto-redirect": true} else {} end)
            + (if $auto_route then {} else {"inet4-address": ["198.18.0.1/30"]} end)),
      dns: ({enable: true, ipv6: false, "enhanced-mode": "fake-ip",
             "default-nameserver": ["1.1.1.1", "8.8.8.8"],
             nameserver: ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"],
             "proxy-server-nameserver": ["https://1.1.1.1/dns-query", "https://8.8.8.8/dns-query"]}
            + (if ($direct | length) > 0 then
                 {"fake-ip-filter": $direct, "nameserver-policy": ($direct | map({(.): "system"}) | add)}
               else {} end)),
      # Apps that connect to a cached/DoH-resolved IP never ask our fake-ip DNS, so the rules see
      # no domain and the traffic falls to MATCH. The sniffer reads the host from TLS/HTTP/QUIC;
      # override-destination:false keeps dialing the IP the app chose (no extra DNS for DIRECT).
      sniffer: {enable: true, "force-dns-mapping": true, "parse-pure-ip": true, "override-destination": false,
                sniff: {HTTP: {ports: [80, "8080-8880"]}, TLS: {ports: [443, 8443]}, QUIC: {ports: [443, 8443]}},
                "skip-domain": ["Mijia Cloud", "+.push.apple.com"]},
      "proxy-groups": groups,
      rules: ((if $sub_host != "" then ["DOMAIN," + $sub_host + ",DIRECT"] else [] end) + $rules + ["MATCH,PROXY"])
    }
    + (if $mode == "subscription" then
        {"proxy-providers": {sub: {type: "http", url: $url, path: "./providers/sub.yaml", interval: $refresh,
           "exclude-filter": $exclude,
           "health-check": {enable: true, url: $probe, interval: 60}}}}
       else {proxies: [$proxy]} end)
    + (if $dashboard then
        {"external-ui": $ui_dir,
         "external-ui-url": "https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip"}
       else {} end)
  '
}

# apply_config [restart] — stdin: config JSON. Validates with mihomo itself, keeps a backup
# of the previous file, installs the new one, then re-reads it in place through the API
# (no restart, so a refresh or a rules change does not cut connections); restarts the
# service when it is not running, the API call fails, or `restart` is passed.
apply_config() {
  local force="${1:-}" tmp errf backup check_ok
  tmp="$(mktemp)"; errf="$(mktemp)"
  cat > "$tmp"
  run_root install -d -m 0755 "$CONFIG_DIR"
  check_ok=0
  if [[ "$ENGINE" == "sing-box" ]]; then
    run_root install -d -m 0755 "$(dirname "$CONFIG_FILE")"
    run_root "$(engine_bin)" check -c "$tmp" >/dev/null 2>"$errf" && check_ok=1
  else
    run_root install -d -m 0700 "$PROVIDERS_DIR"
    run_root "$MIHOMO_BIN" -t -d "$CONFIG_DIR" -f "$tmp" >/dev/null 2>"$errf" && check_ok=1
  fi
  if [[ "$check_ok" != "1" ]]; then
    grep -E 'level=(error|fatal)|error|ERROR|FATAL' "$errf" >&2 || cat "$errf" >&2
    rm -f "$tmp" "$errf"
    die "$ENGINE rejected the generated config"
  fi
  rm -f "$errf"

  if run_root test -f "$CONFIG_FILE"; then
    backup="$(dirname "$CONFIG_FILE")/config.backup-$(date +%Y%m%d-%H%M%S).${CONFIG_FILE##*.}"
    run_root cp "$CONFIG_FILE" "$backup"
    # keep the five newest backups
    run_root sh -c "ls -1t '$(dirname "$CONFIG_FILE")'/config.backup-*.${CONFIG_FILE##*.} 2>/dev/null | tail -n +6 | xargs rm -f"
  fi
  run_root install -m 0600 "$tmp" "$CONFIG_FILE"
  rm -f "$tmp"

  if [[ "$force" != "restart" && "$ENGINE" == "mihomo" ]] && os_service_is_active \
     && api_call PUT "/configs?force=true" "$(jq -cn --arg p "$CONFIG_FILE" '{path: $p, payload: ""}')" >/dev/null 2>&1; then
    log "Config re-read by the running mihomo (no restart)"
    return 0
  fi
  os_service_restart
  sleep 2
}

# rebuild_and_apply [restart] — regenerate the config from the saved state and apply it.
rebuild_and_apply() {
  load_state
  [[ -n "$ST_MODE" ]] && run_root test -f "$STATE_FILE" || die "Configure the VPN first: $(basename "$0") configure or subscribe <url>"
  build_engine_config | apply_config "${1:-}"
}

# Names of the servers in a subscription as a JSON array (what the provider will expose),
# for the priority-server prompt. Same exclusion as the provider's exclude-filter.
subscription_names() {
  local text line name
  text="$(fetch_subscription_url "$1")"
  while IFS= read -r line; do
    line="${line%$'\r'}"
    [[ "$line" == *"#"* ]] || continue
    name="$(url_decode "${line#*#}")"
    [[ -n "$name" ]] || continue
    grep -qE "$SUB_EXCLUDE" <<<"$name" && continue
    printf '%s\n' "$name"
  done <<<"$text" | jq -R . | jq -s .
}

# `configure` — simple wizard (one pasted value is auto-detected, then the rules; everything
# else keeps the saved value or the default). `configure --advanced` asks for the input type,
# user scope, dashboard and the priority server too.
configure_vpn() {
  local other_engine advanced=0 input_type uri json_payload mode="vless" outbound sub_url="" new_engine
  case "${1:-}" in
    --advanced|-a|advanced) advanced=1 ;;
    "") ;;
    *) die "Usage: $(basename "$0") configure [--advanced]" ;;
  esac
  ensure_runtime_dependencies
  ensure_cmd jq curl
  os_check_cmds

  capture_base_ip
  # Engine: kept from the saved state (mihomo on a fresh install); asked only in --advanced.
  load_state
  new_engine="$ST_ENGINE"
  [[ "$advanced" == "1" ]] && new_engine="$(select_engine "$([[ "$ST_ENGINE" == "sing-box" ]] && echo 2 || echo 1)")"
  engine_setup "$new_engine"
  if [[ "$ENGINE" == "sing-box" ]]; then install_singbox; fi
  ensure_cmd "$(engine_bin)"

  if [[ "$advanced" == "1" ]]; then
    input_type="$(select_input_type)"
    case "$input_type" in
      subscription) sub_url="$(read_subscription_url)" ;;
      url) echo; read -r -p "Paste VPN URL: " uri ;;
      *) mode="$(select_mode)"; json_payload="$(read_json_payload)" ;;
    esac
  else
    read_any_input
    input_type="$INPUT_KIND"
    case "$input_type" in
      subscription) sub_url="$INPUT_VALUE" ;;
      url) uri="$INPUT_VALUE" ;;
      *) json_payload="$INPUT_VALUE" ;;
    esac
  fi
  case "$input_type" in
    subscription) ensure_cmd base64 ;;
    url)
      [[ "$(detect_uri_scheme "$uri")" != "unknown" ]] || die "Unsupported URI scheme. Expected vless:// or ss://"
      outbound="$(build_outbound_from_uri "$uri")"
      ;;
    *) outbound="$(build_outbound_from_json "$json_payload" "$mode")" ;;
  esac

  select_rules_source

  ST_ENGINE="$ENGINE"
  # The web panel is the only place for clicking servers/modes until the native console exists,
  # so the simple wizard turns it on (loopback address); --advanced asks.
  # On macOS the menu-bar icon is the interface, so the panel stays off unless chosen (`_ui`).
  [[ "$advanced" == "1" ]] || is_macos || ST_DASH="true"
  WANT_MENUBAR=""
  # macOS: simple and advanced wizards both ask what controls the VPN (menubar / web / both).
  if is_macos; then select_interface; fi
  if [[ "$input_type" == "subscription" ]]; then
    if [[ "$advanced" == "1" ]]; then
      ask_dashboard_advanced
    fi
    if [[ "$ST_URL" != "$sub_url" ]]; then ST_PRIMARY=""; fi
    if [[ "$ENGINE" == "mihomo" ]]; then
      log "Downloading subscription..."
      SUBSCRIPTION_TAGS_JSON="$(subscription_names "$sub_url")"
      [[ "$(jq 'length' <<<"$SUBSCRIPTION_TAGS_JSON")" -gt 0 ]] || die "Could not find any server in the subscription"
      SUB_PRIMARY="$ST_PRIMARY"
      select_primary_server
      ST_PRIMARY="$SUB_PRIMARY"
    fi
    ST_MODE="subscription"; ST_SCOPE="all"; ST_UIDS='[]'; ST_URL="$sub_url"; ST_PROXY="null"
  else
    if [[ "$advanced" == "1" ]]; then
      ST_SCOPE="$(select_user_scope)"
      ST_UIDS='[]'
      [[ "$ST_SCOPE" == "selected" ]] && ST_UIDS="$(read_selected_user_uids)"
      ask_dashboard_advanced
    fi
    ST_MODE="single"; ST_URL=""; ST_PRIMARY=""
    ST_SBOUT="$outbound"
    ST_PROXY="$(sb_outbound_to_mihomo <<<"$outbound")" || die "This server type cannot be converted for mihomo"
  fi
  [[ "$input_type" == "subscription" ]] && ST_SBOUT="null"
  [[ "$ENGINE" == "sing-box" ]] && ST_PRIMARY=""

  # The other engine (a legacy sing-box next to mihomo, or mihomo after a switch) must go
  # before the new one starts: both want the TUN.
  other_engine="mihomo"; [[ "$ENGINE" == "mihomo" ]] && other_engine="sing-box"
  if engine_leftover "$other_engine"; then
    log "Removing the $other_engine engine (service, config, binary)"
    engine_cleanup "$other_engine"
  fi
  engine_setup "$ENGINE"

  save_state
  os_service_write
  if [[ "$ST_SCOPE" == "selected" ]]; then
    clear_selected_routing
    clear_legacy_sing_box_routing
  else
    clear_selected_routing
    remove_custom_nft_files
  fi
  os_service_reload
  os_service_enable >/dev/null
  build_engine_config | apply_config restart
  apply_menubar_choice
  report_result
}

# Public IP seen before the service is (re)started, to tell when the tunnel is really up.
capture_base_ip() {
  BASE_IP="$(curl -fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
}

# Waits (up to ~20 s) until the public IP differs from BASE_IP, i.e. traffic goes through the
# tunnel; prints the last IP seen. Only api.ipify.org is used: it is not a direct-rule site.
wait_tunnel_ip() {
  local i ip=""
  for i in 1 2 3 4 5 6 7 8 9 10; do
    ip="$(curl -fsS --max-time 4 https://api.ipify.org 2>/dev/null || true)"
    if [[ -n "$ip" && "$ip" != "${BASE_IP:-}" ]]; then echo "$ip"; return; fi
    sleep 2
  done
  echo "$ip"
}

print_next_steps() {
  local c
  c="$(basename "$0")"
  cat >&2 <<NEXT_EOF

What next:
  $c ip              where the traffic exits now (country, IP, path)
  $c servers         list servers with delay        $c use <n|auto>   pick one
  $c config          priority server (stay on it, fall back if it fails, return)
  $c mode <rule|global|direct>   what goes through the VPN
  $c rules import <file|url|vpncr:…>   change what bypasses the VPN; $c rules list
  $c speed           download speed;  $c status;  $c help  (all commands)
NEXT_EOF
  if is_macos; then
    cat >&2 <<NEXT_MAC_EOF
  $c menubar on|off  macOS menu-bar icon: VPN on/off, servers, mode, rules, interface (menubar / web / both)
NEXT_MAC_EOF
  fi
}

# Waits (up to ~40 s) until traffic really lands on a server: the priority one when set, any real
# server otherwise. Right after a restart the groups are empty (mihomo shows COMPATIBLE) until the
# subscription is downloaded, so an IP check before that tells nothing. Sets ACTIVE_CHAIN.
wait_active_server() {
  local i chain="" leaf=""
  ACTIVE_CHAIN=""
  [[ "$ENGINE" == "mihomo" ]] || return 0
  for i in $(seq 1 40); do
    chain="$(active_chain 2>/dev/null || true)"; leaf="${chain##* → }"
    if [[ -n "$ST_PRIMARY" ]]; then
      [[ "$leaf" == "$ST_PRIMARY" ]] && break
    else
      case "$leaf" in ""|PROXY|COMPATIBLE|REJECT|DIRECT|AUTO|FAILOVER|PRIMARY|BACKUP) ;; *) break ;; esac
    fi
    sleep 1
  done
  ACTIVE_CHAIN="$chain"
}

report_result() {
  local current_ip
  os_service_is_active || die "$ENGINE failed to start. Run: $(basename "$0") logs"
  log "Waiting for the server (subscription download, priority pick)..."
  wait_active_server
  if [[ -n "$ACTIVE_CHAIN" ]]; then
    log "Traffic goes: ${ACTIVE_CHAIN}"
    if [[ -n "$ST_PRIMARY" && "${ACTIVE_CHAIN##* → }" != "$ST_PRIMARY" ]]; then
      warn "Priority server '${ST_PRIMARY}' is not active yet; the guard moves to it by itself (check: $(basename "$0") servers)"
    fi
  fi
  log "Waiting for the tunnel..."
  current_ip="$(wait_tunnel_ip)"
  if [[ "$ST_MODE" == "subscription" ]]; then
    if [[ "$ENGINE" == "mihomo" ]]; then
      log "Subscription applied. mihomo refreshes it itself every ${SUBSCRIPTION_REFRESH_SEC}s."
    else
      log "Subscription applied (sing-box does not refresh it on its own: $(basename "$0") refresh)."
    fi
  elif [[ "$ST_SCOPE" == "selected" ]]; then
    log "VPN config applied. Selected-users mode uses Linux nftables + ip rule by UID."
  else
    log "VPN config applied. All users mode is active."
  fi
  if [[ "$ST_DASH" == "true" ]]; then
    echo "[INFO] Dashboard: http://${ST_BIND}/ui/ (reachable only from ${ST_BIND%%:*})"
  elif is_macos; then
    echo "[INFO] Web panel is off (add it: $(basename "$0") configure --advanced)"
  else
    echo "[INFO] Dashboard is disabled. Enable it via: $(basename "$0") reconfigure"
  fi
  if is_macos; then
    if menubar_is_running; then
      echo "[INFO] Menu-bar icon: on (the flag in the menu bar: server, ping, IP, speed; VPN off/restart; web panel)"
    else
      echo "[INFO] Menu-bar icon: off (turn on: $(basename "$0") menubar on)"
    fi
  fi
  if [[ -n "$current_ip" && "$current_ip" != "${BASE_IP:-}" ]]; then
    echo "[INFO] Your public IP through the VPN: $current_ip (before: ${BASE_IP:-unknown})"
  elif [[ -n "$current_ip" ]]; then
    echo "[INFO] Public IP: $current_ip (same as before the restart — you were already on the VPN, or the tunnel is not up yet; check: $(basename "$0") ip)"
  else
    echo "[INFO] Could not detect public IP automatically."
  fi
  print_next_steps
}

# ---------------------------------------------------------------------------
# Subscription helpers
# ---------------------------------------------------------------------------

decode_subscription_text() {
  local raw="$1" decoded

  if grep -qE '^(vless|ss|vmess|trojan)://' <<<"$raw"; then
    printf '%s' "$raw"
    return
  fi

  decoded="$(tr -d '[:space:]' <<<"$raw" | base64 -d 2>/dev/null || true)"
  if [[ -n "$decoded" ]] && grep -qE '^(vless|ss|vmess|trojan)://' <<<"$decoded"; then
    printf '%s' "$decoded"
    return
  fi

  die "Subscription format is not recognized (expected plain vless/ss URIs or a base64 blob of them)"
}

fetch_subscription_url() {
  local url="$1" raw
  raw="$(curl -fsSL --compressed --max-time 20 "$url")" || die "Could not download subscription: $url"
  decode_subscription_text "$raw"
}

seed_rules_file_if_missing() {
  run_root test -f "$RULES_FILE" && return

  run_root install -d -m 0755 "$CONFIG_DIR"
  local tmp source_desc
  tmp="$(mktemp)"

  if [[ -n "$RULES_SEED_PATH" ]]; then
    [[ -f "$RULES_SEED_PATH" ]] || die "VPNC_RULES_SEED_PATH is set but file does not exist: $RULES_SEED_PATH"
    cp "$RULES_SEED_PATH" "$tmp"
    source_desc="$RULES_SEED_PATH"
  elif [[ -n "$RULES_SEED_URL" ]]; then
    curl -fsSL --compressed --max-time 20 "$RULES_SEED_URL" -o "$tmp" || die "Could not download rules seed: $RULES_SEED_URL"
    source_desc="$RULES_SEED_URL"
  else
    printf '%s\n' '{"rules": []}' > "$tmp"
    source_desc=""
  fi

  jq -e '.rules and (.rules | type == "array")' "$tmp" >/dev/null 2>&1 \
    || die "Rules seed is not valid JSON of the form {\"rules\": [...]}: ${source_desc:-(built-in empty default)}"

  run_root install -m 0644 "$tmp" "$RULES_FILE"
  rm -f "$tmp"

  if [[ -n "$source_desc" ]]; then
    log "Created rules file from seed ($source_desc): $RULES_FILE"
    warn "process_name/port rules only match traffic that originates on this box itself (mihomo runs on the router, not on client devices) — domain/ip_cidr rules still work normally for hotspot clients."
  else
    log "Created empty rules file: $RULES_FILE (add groups with: $(basename "$0") rules edit, or set VPNC_RULES_SEED_PATH/VPNC_RULES_SEED_URL before first use)"
  fi
}

# `vpnc subscribe [url]` — without a URL: ask mihomo to refresh the saved subscription now
# (it also does it on its own every SUBSCRIPTION_REFRESH_SEC). With a URL: switch to it,
# reusing the saved dashboard choice (asked once when there is no saved state).
subscribe_vpn() {
  ensure_runtime_dependencies
  ensure_cmd jq curl
  os_check_cmds

  local url="${1:-}" dashboard_enabled
  load_state
  ensure_cmd "$(engine_bin)"

  if [[ -z "$url" ]]; then
    [[ "$ST_MODE" == "subscription" && -n "$ST_URL" ]] \
      || die "No saved subscription. Usage: $(basename "$0") subscribe <url>"
    if [[ "$ENGINE" == "sing-box" ]]; then
      build_engine_config | apply_config restart
      log "Subscription re-downloaded, sing-box restarted"
      return 0
    fi
    api_call PUT /providers/proxies/sub >/dev/null \
      || die "Could not reach mihomo's API; is the service running? ($(basename "$0") status)"
    log "Subscription refresh requested (servers are replaced in place, connections stay)"
    return 0
  fi

  capture_base_ip
  if run_root test -f "$STATE_FILE"; then
    [[ "$ST_URL" == "$url" ]] || ST_PRIMARY=""
  else
    WANT_MENUBAR=""
    if is_macos; then
      select_interface
    else
      ST_DASH="$(select_dashboard_enabled)"
    fi
    [[ "$ST_DASH" == "true" ]] && ST_BIND="$(select_clash_api_bind)"
  fi
  ST_MODE="subscription"; ST_SCOPE="all"; ST_UIDS='[]'; ST_URL="$url"; ST_PROXY="null"

  save_state
  os_service_write
  clear_selected_routing
  clear_legacy_sing_box_routing
  remove_custom_nft_files
  os_service_reload
  os_service_enable >/dev/null
  build_engine_config | apply_config
  apply_menubar_choice
  report_result
}

# `vpnc _ui menubar|web|both` — internal, called by the menu-bar icon (no public command).
# The panel is part of the generated config and of the controller address, so a change restarts
# the service; it only runs when the user picks it, never from the failover guard.
cmd_ui_internal() {
  local want="${1:-}"
  case "$want" in menubar) want=false ;; web|both) want=true ;; *) die "Usage: _ui menubar|web|both" ;; esac
  load_state
  run_root test -f "$STATE_FILE" || die "Configure the VPN first: $(basename "$0") configure"
  if [[ "$ST_DASH" == "$want" ]]; then log "Interface already set"; return 0; fi
  ST_DASH="$want"
  save_state
  build_engine_config | apply_config restart
  log "Web panel: $want"
}

# `vpnc primary [name|number|off]` — show / set / clear the priority server (advanced).
# The guard (lib/guard.sh) does the rest: stays on it, drops to the backup group when real
# requests stop getting answers, returns after a hold time and a few good probes.
cmd_primary() {
  local arg="${1:-}" names delays target=""
  require_mihomo "primary"
  ensure_cmd jq curl
  load_state
  [[ "$ST_MODE" == "subscription" && -n "$ST_URL" ]] \
    || die "Priority server needs a subscription: $(basename "$0") subscribe <url>"

  if [[ -z "$arg" ]]; then
    names="$(server_names)"
    echo "Priority server: ${ST_PRIMARY:-(none)}"
    delays="$(server_delays)"
    server_ping_rows "$names" "$delays" "$ST_PRIMARY" false
    echo "Set: $(basename "$0") primary <name|number>   Clear: $(basename "$0") primary off"
    return
  fi

  if [[ "$arg" != "off" ]]; then
    target="$(resolve_server "$arg")"
  fi

  ST_PRIMARY="$target"
  save_state
  build_engine_config | apply_config
  if [[ -n "$target" ]]; then log "Priority server: $target"; else log "Priority server cleared"; fi
}

# ---------------------------------------------------------------------------
# Terminal counterparts of what the web panel does: servers, ping, use, config, mode,
# conns, ip, speed, dashboard. They read/switch through mihomo's API using control.json
# (readable without sudo), so none of them needs a password.
# ---------------------------------------------------------------------------

uri_encode() {
  jq -rn --arg v "$1" '$v | @uri'
}

# JSON array of server names: the live provider list, else the single server, else the
# subscription itself (mihomo not running).
server_names() {
  local n
  if n="$(api_call GET /providers/proxies/sub 2>/dev/null | jq -c '[.proxies[].name]' 2>/dev/null)" && [[ -n "$n" && "$n" != "[]" ]]; then
    echo "$n"; return
  fi
  if api_call GET /proxies/SERVER >/dev/null 2>&1; then
    echo '["SERVER"]'; return
  fi
  load_state
  [[ -n "$ST_URL" ]] || die "mihomo is not reachable and no subscription is saved"
  subscription_names "$ST_URL"
}

# resolve_server NAME|NUMBER -> server name (dies when there is no such server).
resolve_server() {
  local arg="$1" names="${2:-}" target
  [[ -n "$names" ]] || names="$(server_names)"
  if [[ "$arg" =~ ^[0-9]+$ ]]; then
    target="$(jq -r --argjson i "$arg" '.[$i - 1] // empty' <<<"$names")"
    [[ -n "$target" ]] || die "No server number $arg (list: $(basename "$0") servers)"
  else
    jq -e --arg a "$arg" 'index($a)' <<<"$names" >/dev/null || die "No such server: $arg (list: $(basename "$0") servers)"
    target="$arg"
  fi
  printf '%s\n' "$target"
}

# active_chain — "PROXY → FAILOVER → PRIMARY → <server>": where traffic goes right now.
active_chain() {
  local node="PROXY" out="PROXY" i j next
  for i in 1 2 3 4 5; do
    j="$(api_call GET "/proxies/$(uri_encode "$node")" 2>/dev/null)" || break
    next="$(jq -r '.now // empty' <<<"$j")"
    [[ -n "$next" ]] || break
    out="${out} → ${next}"
    node="$next"
  done
  printf '%s\n' "$out"
}

# primary_name — the priority server from the live config ("" when none).
primary_name() {
  api_call GET /proxies/PRIMARY 2>/dev/null | jq -r '(.all // []) - ["REJECT"] | .[0] // ""' 2>/dev/null || true
}

cmd_servers() {
  local list chain active primary
  require_mihomo "servers"
  api_call GET /configs >/dev/null 2>&1 || die "mihomo API is unreachable; is the service running? ($(basename "$0") status)"
  chain="$(active_chain)"; active="${chain##* → }"
  primary="$(primary_name)"
  list="$(api_call GET /providers/proxies/sub 2>/dev/null || true)"
  if [[ -z "$list" ]]; then
    list="$(api_call GET /proxies/SERVER | jq -c '{proxies: [.]}')"
  fi
  echo "Active: ${chain}"
  jq -r --arg a "$active" --arg p "$primary" '
    .proxies | to_entries[]
    | [(.key + 1 | tostring),
       ((if .value.name == $a then "*" else "" end) + (if .value.name == $p then "P" else "" end) | if . == "" then "." else . end),
       ((.value.history // [] | last | .delay // 0) as $d | if $d > 0 then "\($d) ms" else "-" end),
       .value.name] | @tsv' <<<"$list" | column -t -s "$(printf '\t')"
  echo "(* active, P priority, . none; delays are from the last health check — fresh: $(basename "$0") ping)"
}

server_delays() {
  api_call GET "/group/AUTO/delay?url=$(uri_encode "$PROBE_URL")&timeout=5000" 2>/dev/null || echo '{}'
}

server_ping_rows() {
  jq -r --argjson names "$1" --arg primary "$3" --argjson sorted "$4" '
    . as $d | $names | to_entries
    | map({id: (.key + 1), name: .value, ms: ($d[.value] // 0)})
    | if $sorted then sort_by([(.ms <= 0), .ms]) else . end
    | .[] | "\(.id))\t\(if .ms > 0 then "\(.ms) ms" else "timeout" end)\t\(.name)\(if .name == $primary then "  <- priority" else "" end)"
  ' <<<"$2" | column -t -s "$(printf '\t')"
}

cmd_ping() {
  local arg="${1:-}" name out names delay number
  require_mihomo "ping"
  api_call GET /configs >/dev/null 2>&1 || die "mihomo API is unreachable; is the service running? ($(basename "$0") status)"
  names="$(server_names)"
  if [[ -n "$arg" || "$names" == '["SERVER"]' ]]; then
    name="$(resolve_server "${arg:-SERVER}" "$names")"
    number="$(jq -r --arg name "$name" 'index($name) + 1' <<<"$names")"
    # Provider nodes are not top-level proxies: they are probed through the provider.
    if [[ "$name" == "SERVER" ]]; then
      out="$(api_call GET "/proxies/SERVER/delay?url=$(uri_encode "$PROBE_URL")&timeout=5000" 2>/dev/null || true)"
    else
      out="$(api_call GET "/providers/proxies/sub/$(uri_encode "$name")/healthcheck?url=$(uri_encode "$PROBE_URL")&timeout=5000" 2>/dev/null || true)"
    fi
    delay="$(jq -r '.delay // 0' <<<"${out:-null}" 2>/dev/null || echo 0)"
    if (( delay > 0 )); then
      echo "$number) ${delay} ms  $name"
    else
      echo "$number) timeout  $name"; [[ -z "$arg" ]]; return
    fi
    return
  fi
  out="$(server_delays)"
  server_ping_rows "$names" "$out" "" true
}

cmd_use() {
  local arg="${1:-}" names n=0 name choice target now
  api_call GET /configs >/dev/null 2>&1 || die "mihomo API is unreachable; is the service running? ($(basename "$0") status)"
  if [[ -z "$arg" ]]; then
    names="$(server_names)"
    echo "Now: $(active_chain)"
    while IFS= read -r name; do n=$((n + 1)); printf '  %2d) %s\n' "$n" "$name"; done < <(jq -r '.[]' <<<"$names")
    echo "   a) auto (lowest latency)   d) direct"
    read -r -p "Enter number, a or d (Enter = cancel): " choice
    [[ -n "$choice" ]] || return 0
    arg="$choice"
    [[ "$arg" == "a" ]] && arg="auto"
    [[ "$arg" == "d" ]] && arg="direct"
  fi
  case "$arg" in
    auto) target="AUTO" ;;
    failover) target="FAILOVER" ;;
    direct) target="DIRECT" ;;
    *) target="$(resolve_server "$arg")" ;;
  esac
  api_call PUT /proxies/PROXY "$(jq -cn --arg n "$target" '{name: $n}')" >/dev/null \
    || die "Could not select '$target' (is there such a group/server in this config?)"
  now="$(api_call GET /proxies/PROXY | jq -r '.now // empty')"
  [[ "$now" == "$target" ]] || die "Selection did not stick (PROXY -> ${now:-?})"
  log "PROXY -> $target"
}

# `vpnc config [name|number|off]` — the priority server. Without an argument: pick from a list.
cmd_config() {
  local arg="${1:-}"
  require_mihomo "config"
  if [[ -n "$arg" ]]; then
    cmd_primary "$arg"
    return
  fi
  ensure_cmd jq curl
  load_state
  [[ "$ST_MODE" == "subscription" && -n "$ST_URL" ]] \
    || die "Priority server needs a subscription: $(basename "$0") subscribe <url>"
  SUBSCRIPTION_TAGS_JSON="$(server_names)"
  SUB_PRIMARY="$ST_PRIMARY"
  select_primary_server
  if [[ "$SUB_PRIMARY" == "$ST_PRIMARY" ]]; then
    log "Priority server unchanged: ${ST_PRIMARY:-none}"
    return
  fi
  ST_PRIMARY="$SUB_PRIMARY"
  save_state
  build_engine_config | apply_config
  log "Priority server: ${ST_PRIMARY:-none}"
}

cmd_mode() {
  local arg="${1:-}"
  api_call GET /configs >/dev/null 2>&1 || die "mihomo API is unreachable; is the service running? ($(basename "$0") status)"
  if [[ -z "$arg" ]]; then
    echo "Mode: $(api_call GET /configs | jq -r '.mode')"
    return
  fi
  case "$arg" in rule|global|direct) ;; *) die "Usage: $(basename "$0") mode [rule|global|direct]" ;; esac
  api_call PATCH /configs "$(jq -cn --arg m "$arg" '{mode: $m}')" >/dev/null || die "Could not change the mode"
  log "Mode: $arg (until the next restart; the config file keeps 'rule')"
}

cmd_conns() {
  local out
  out="$(api_call GET /connections 2>/dev/null)" || die "mihomo API is unreachable; is the service running? ($(basename "$0") status)"
  jq -r '(.connections // []) as $c | "Active connections: \($c | length)",
    ($c | group_by(.chains[0]) | map({n: .[0].chains[0], c: length}) | sort_by(-.c) | .[0:10][] | "  \(.c)\t\(.n)")' <<<"$out" \
    | column -t -s "$(printf '\t')"
}

# ip_lookup [curl options] — {ip, country, city, org} of the path the request takes. ipinfo.io
# first; it rate-limits shared VPN exit addresses (HTTP 429), so ipwho.is is the fallback.
ip_lookup() {
  local out
  out="$(curl -s -m 8 "$@" https://ipinfo.io/json 2>/dev/null | jq -c 'select(.ip) | {ip, country, city, org}' 2>/dev/null || true)"
  if [[ -z "$out" ]]; then
    out="$(curl -s -m 8 "$@" https://ipwho.is/ 2>/dev/null \
      | jq -c 'select(.success == true) | {ip, country: .country_code, city, org: .connection.isp}' 2>/dev/null || true)"
  fi
  printf '%s' "$out"
}

cmd_ip() {
  local info
  info="$(ip_lookup)"
  [[ -n "$info" ]] || die "Could not look up the public IP (ipinfo.io and ipwho.is unreachable or rate-limited)"
  jq -r '"IP:      \(.ip)", "Country: \(.country)  \(.city // "")", "Network: \(.org // "")"' <<<"$info"
  if api_call GET /configs >/dev/null 2>&1; then
    echo "Via:     $(active_chain)"
  fi
}

# speed_probe LABEL URL [INTERFACE] — one download of at most 10 s; prints the address that
# path exits with, the average speed and the connect/first-byte times.
speed_probe() {
  local label="$1" url="$2" iface="${3:-}" info res code bps connect ttfb
  local -a opt=()
  [[ -z "$iface" ]] || opt=(--interface "$iface")
  info="$(ip_lookup "${opt[@]}" | jq -r '"\(.ip) (\(.country))"' 2>/dev/null || true)"
  res="$(curl -s -o /dev/null -m 10 "${opt[@]}" -w '%{http_code} %{speed_download} %{time_connect} %{time_starttransfer}' "$url" 2>/dev/null || true)"
  read -r code bps connect ttfb <<<"${res:-0 0 0 0}"
  if [[ "${code:-0}" != "200" ]]; then
    printf '%-8s %-26s failed (HTTP %s)\n' "$label" "${info:-?}" "${code:-0}"
    return 1
  fi
  awk -v l="$label" -v ip="${info:-?}" -v b="$bps" -v c="$connect" -v t="$ttfb" \
    'BEGIN { printf "%-8s %-26s %6.1f MB/s (%5.0f Mbit/s)  connect %3.0f ms  first byte %3.0f ms\n", l, ip, b/1048576, b*8/1000000, c*1000, t*1000 }'
}

cmd_speed() {
  local which="${1:-all}" iface rc=0
  case "$which" in all|foreign|ru) ;; *) die "Usage: $(basename "$0") speed [foreign|ru]" ;; esac
  if [[ "$which" != "ru" ]]; then
    speed_probe "foreign" "$SPEED_URL_FOREIGN" || rc=1
  fi
  if [[ "$which" != "foreign" ]]; then
    iface="$(os_default_iface)"
    [[ -n "$iface" ]] || die "Could not determine the physical network interface"
    speed_probe "ru" "$SPEED_URL_RU" "$iface" || rc=1
  fi
  return "$rc"
}

# vpnc update — re-installs the manager from the latest `main` (or $VPNC_REF) with the installer,
# keeping the configuration, then restarts the failover guard and the menu-bar icon on the new code.
cmd_update() {
  local ref="${VPNC_REF:-main}" base inst
  base="${VPNC_RAW_BASE:-https://raw.githubusercontent.com/makrelbka/makrelbka-vpnc/${ref}}"
  ensure_cmd curl
  inst="$(mktemp)"
  log "Downloading the installer (${ref})"
  if ! curl -fsSL "${base}/install.sh" -o "$inst" || ! bash -n "$inst"; then
    rm -f "$inst"; die "Could not fetch a valid installer from ${base}/install.sh"
  fi
  # VPNC_UPDATE: the installer skips the mihomo download when the installed core already matches.
  VPNC_UPDATE=1 VPNC_REF="$ref" VPNC_RAW_BASE="$base" bash "$inst" --no-configure || { rm -f "$inst"; die "Update failed; the previous version is still installed"; }
  rm -f "$inst"
  # The guard is a long-running process of the old code: restart it so the fix takes effect.
  if [[ "$(uname -s)" == "Darwin" ]]; then
    run_root launchctl kickstart -k "system/com.makrelbka.vpnc.guard" 2>/dev/null || warn "Could not restart the guard (vpnc restart)"
  else
    run_root systemctl restart vpnc-guard 2>/dev/null || warn "Could not restart the guard (vpnc restart)"
  fi
  log "Updated. Config and subscription are untouched; check: vpnc status"
}

# User LaunchAgent; these actions never modify the VPN service.
cmd_menubar() {
  local action="${1:-status}" bin plist saved domain target
  is_macos || die "The menu-bar icon is macOS only"
  [[ "${EUID}" -ne 0 ]] || die "Run without sudo: the icon belongs to your user session"
  bin="${VPNC_LIB_DIR:-/usr/local/lib/vpnc}/VpncBar"
  plist="$(menubar_plist "$HOME")"
  saved="$(menubar_saved_plist "$HOME")"
  domain="gui/${EUID}"
  target="${domain}/${MENUBAR_LABEL}"
  case "$action" in
    on)
      [[ -x "$bin" ]] || die "Icon binary not found: $bin (install with: sudo bash ./install.sh --no-configure; needs swiftc from Xcode Command Line Tools)"
      mkdir -p "$(dirname "$plist")" || return 1
      cat > "$plist" <<PLIST_EOF || return 1
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${MENUBAR_LABEL}</string>
  <key>ProgramArguments</key><array><string>${bin}</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
</dict>
</plist>
PLIST_EOF
      rm -f "$saved" || return 1
      _launchd_bootout "$target" || return 1
      launchctl bootstrap "$domain" "$plist" || return 1
      log "Menu-bar icon is on (starts at login)"
      ;;
    off)
      rm -f "$plist" "$saved" || return 1
      _launchd_bootout "$target" || return 1
      log "Menu-bar icon is off"
      ;;
    suspend)
      if [[ -f "$plist" ]]; then
        mkdir -p "$(dirname "$saved")" && mv -f "$plist" "$saved" || return 1
      fi
      _launchd_bootout "$target"
      ;;
    resume)
      if [[ -f "$saved" ]]; then
        mkdir -p "$(dirname "$plist")" && mv -f "$saved" "$plist" || return 1
      fi
      [[ -f "$plist" ]] || return 0
      launchctl print "$target" >/dev/null 2>&1 && return 0
      launchctl print "$domain" >/dev/null 2>&1 || return 0
      launchctl bootstrap "$domain" "$plist"
      ;;
    status)
      if launchctl print "$target" >/dev/null 2>&1; then
        echo "Menu-bar icon: on"
      else
        echo "Menu-bar icon: off ($(basename "$0") menubar on)"
      fi
      ;;
    *) die "Usage: $(basename "$0") menubar [on|off|status]" ;;
  esac
}

cmd_dashboard() {
  local bind ui
  [[ -r "$CONTROL_FILE" ]] || die "Not configured: $(basename "$0") configure"
  bind="$(jq -r '.bind' "$CONTROL_FILE")"; ui="$(jq -r '.ui // false' "$CONTROL_FILE")"
  [[ "$ui" == "true" ]] || die "Dashboard is disabled (enable via: $(basename "$0") reconfigure)"
  echo "http://${bind}/ui/"
  if command -v open >/dev/null 2>&1; then open "http://${bind}/ui/"; fi
}

cmd_rules_edit() {
  seed_rules_file_if_missing
  local editor="${EDITOR:-nano}"
  local tmp
  tmp="$(mktemp)"
  run_root cat "$RULES_FILE" > "$tmp"
  "$editor" "$tmp"
  jq -e . "$tmp" >/dev/null 2>&1 || die "Invalid JSON, changes were not saved"
  run_root install -m 0644 "$tmp" "$RULES_FILE"
  rm -f "$tmp"
  log "Rules saved. Apply with: $(basename "$0") rules apply"
}

cmd_rules_list() {
  seed_rules_file_if_missing
  run_root jq -r '.rules[] | "  [\(if .switch then "on " else "off" end)] \(.name)"' "$RULES_FILE"
}

cmd_rules_toggle() {
  local name="${1:-}" state="${2:-}" val tmp
  [[ -n "$name" && ( "$state" == "on" || "$state" == "off" ) ]] \
    || die "Usage: $(basename "$0") rules toggle <name> on|off"

  seed_rules_file_if_missing

  run_root jq -e --arg name "$name" '.rules | any(.name == $name)' "$RULES_FILE" >/dev/null \
    || die "Rule not found: $name (see: $(basename "$0") rules list)"

  [[ "$state" == "on" ]] && val=true || val=false
  tmp="$(mktemp)"
  run_root jq --arg name "$name" --argjson val "$val" '
    (.rules[] | select(.name == $name) | .switch) = $val
  ' "$RULES_FILE" > "$tmp"
  run_root install -m 0644 "$tmp" "$RULES_FILE"
  rm -f "$tmp"
  log "Rule '$name' -> $state. Apply with: $(basename "$0") rules apply"
}

# --- rules sources: file, URL, vpncr: string, preset name; JSON or plain text ---

# Preset file for a name like `ru` (bundled next to the libs), or nothing.
rules_preset_path() {
  local f="${VPNC_LIB_DIR:-/usr/local/lib/vpnc}/vpnc-rules.$1.json"
  [[ "$1" =~ ^[a-z0-9_-]+$ && -f "$f" ]] && echo "$f"
}

# vpncr:<gzip+base64url> -> original text.
rules_decode_string() {
  local s="${1#vpncr:}" pad
  s="$(tr -d '[:space:]' <<<"$s" | tr '_-' '/+')"
  pad=$(( (4 - ${#s} % 4) % 4 ))
  while [[ $pad -gt 0 ]]; do s="${s}="; pad=$((pad - 1)); done
  printf '%s' "$s" | base64 -d 2>/dev/null | gunzip 2>/dev/null \
    || die "Not a valid vpncr: string"
}

# rules_fetch SRC — prints the content of a file, URL, vpncr: string or preset name.
rules_fetch() {
  local src="$1" preset
  case "$src" in
    vpncr:*) rules_decode_string "$src" ;;
    http://*|https://*) curl -fsSL --compressed --max-time 20 "$src" || die "Could not download rules: $src" ;;
    *)
      if [[ -f "$src" ]]; then cat "$src"
      elif preset="$(rules_preset_path "$src")"; then cat "$preset"
      else die "Not a file, URL, vpncr: string or preset name: $src"; fi
      ;;
  esac
}

# Plain-text rules -> {"rules": [...]} (stdin -> stdout). One entry per line, # comments;
# no prefix = direct, "+" = through the VPN. Entry kinds: domain (suffix), IP/CIDR,
# process:Name, port:N or port:A-B, keyword:word; Clash lines (DOMAIN-SUFFIX,x[,PROXY]) work too.
# Dies with the line number on a line it cannot read.
rules_text_to_json() {
  local rows
  rows="$(awk '
    function bad(m) { printf "ERR\t%d\t%s\n", NR, m; exit 1 }
    {
      line = $0; sub(/#.*/, "", line); gsub(/^[ \t\r]+|[ \t\r]+$/, "", line)
      if (line == "") next
      dest = "direct"
      if (substr(line, 1, 1) == "+") { dest = "proxy"; line = substr(line, 2); gsub(/^[ \t]+/, "", line) }
      if (line ~ /^(DOMAIN-SUFFIX|DOMAIN-KEYWORD|DOMAIN|IP-CIDR6?|PROCESS-NAME),/) {
        n = split(line, p, ","); v = p[2]; t = toupper(p[3])
        if (t != "" && t != "DIRECT") dest = "proxy"
        k = p[1]
        type = (k == "DOMAIN-SUFFIX") ? "domain_suffix" : (k == "DOMAIN-KEYWORD") ? "domain_keyword" : (k == "DOMAIN") ? "domain" : (k == "PROCESS-NAME") ? "process_name" : "ip_cidr"
      } else if (line ~ /^process:/) { type = "process_name"; v = substr(line, 9) }
      else if (line ~ /^keyword:/) { type = "domain_keyword"; v = substr(line, 9) }
      else if (line ~ /^port:/) {
        v = substr(line, 6)
        if (v ~ /^[0-9]+$/) type = "port"
        else if (v ~ /^[0-9]+-[0-9]+$/) { type = "port_range"; sub(/-/, ":", v) }
        else bad("bad port: " v)
      } else {
        if (line ~ /[ \t]/) bad("cannot read: " line)
        v = line; sub(/^domain:/, "", v); sub(/^\*\./, "", v); sub(/^\./, "", v)
        if (v ~ /^[0-9.]+(\/[0-9]+)?$/) { type = "ip_cidr"; if (v !~ /\//) v = v "/32" }
        else if (v ~ /^[0-9a-fA-F:]+\/[0-9]+$/ && v ~ /:/) type = "ip_cidr"
        else type = "domain_suffix"
      }
      if (v == "") bad("empty value")
      printf "%s\t%s\t%s\n", dest, type, v
    }' <<<"$(cat)")" || true
  if grep -q '^ERR' <<<"$rows"; then
    awk -F'\t' '/^ERR/ { printf "line %s: %s\n", $2, $3 }' <<<"$rows" >&2
    die "Rules text not read; the current rules were not changed"
  fi
  [[ -n "$rows" ]] || die "No rules found in the text"
  jq -Rn '
    [inputs | split("\t") | {d: .[0], t: .[1], v: .[2]}] as $e
    | {rules: [ ("proxy", "direct") as $d | ($e | map(select(.d == $d))) as $x | select(($x | length) > 0)
        | {name: (if $d == "proxy" then "Text: via VPN" else "Text: direct" end), switch: true,
           outbound: (if $d == "proxy" then "proxy" else "direct" end)}
          + ($x | group_by(.t) | map({key: .[0].t, value: (map(if .t == "port" then (.v | tonumber) else .v end) | unique)}) | from_entries) ]}
  ' <<<"$rows"
}

# stdin: JSON ({"rules": [...]}) or text rules -> stdout: validated JSON.
rules_to_json() {
  local content first
  content="$(cat)"
  # a file (or URL) holding just a vpncr: string
  if [[ "$(tr -d '[:space:]' <<<"$content")" == vpncr:* && "$(wc -l <<<"$content" | tr -d ' ')" -le 2 ]]; then
    content="$(rules_decode_string "$(tr -d '[:space:]' <<<"$content")")"
  fi
  first="$(tr -d '[:space:]' <<<"$content" | cut -c1)"
  if [[ "$first" == "{" ]]; then
    jq -e '.rules and (.rules | type == "array")' <<<"$content" >/dev/null 2>&1 \
      || die "Not valid JSON of the form {\"rules\": [...]}"
    printf '%s\n' "$content"
  else
    rules_text_to_json <<<"$content"
  fi
}

# `rules import <file|url|vpncr:…|preset>` — replaces the rules file with validated rules
# (JSON, or plain text converted to JSON), keeping a timestamped backup of the previous one.
cmd_rules_import() {
  local src="${1:-}" tmp count backup
  [[ -n "$src" ]] || die "Usage: $(basename "$0") rules import <file|url|vpncr:string|preset>"
  ensure_cmd jq

  tmp="$(mktemp)"
  rules_fetch "$src" | rules_to_json > "$tmp" || { rm -f "$tmp"; exit 1; }
  count="$(jq '.rules | length' "$tmp")"

  run_root install -d -m 0755 "$CONFIG_DIR"
  if run_root test -f "$RULES_FILE"; then
    backup="${RULES_FILE}.backup-$(date +%Y%m%d-%H%M%S)"
    run_root cp "$RULES_FILE" "$backup"
    log "Previous rules backup: $backup"
  fi

  run_root install -m 0644 "$tmp" "$RULES_FILE"
  rm -f "$tmp"
  log "Imported $count rule group(s) from ${src:0:40}. Apply with: $(basename "$0") rules apply"
}

# `rules share [file]` — prints a short vpncr: string (gzip + base64url) for a rules file
# (JSON or text); without an argument, for the current rules. Import it anywhere with
# `rules import <string>`.
cmd_rules_share() {
  local src="${1:-}"
  if [[ -n "$src" ]]; then
    [[ -f "$src" ]] || die "File does not exist: $src"
    cat "$src"
  else
    seed_rules_file_if_missing
    run_root cat "$RULES_FILE"
  fi | gzip -9c | base64 | tr '+/' '-_' | tr -d '=\n' | sed 's/^/vpncr:/'
  echo
}

cmd_rules_apply() {
  ensure_cmd jq
  rebuild_and_apply
  log "Rules applied"
}

# Add the strict Claude/Anthropic route without replacing a user's other rules.
# It has to be the first group: Mihomo uses the first matching rule.
cmd_rules_protect() {
  local tmp backup rule
  ensure_cmd jq
  seed_rules_file_if_missing

  rule='{"name":"Claude / Anthropic (VPN only)","switch":true,"outbound":"vpn","domain_suffix":["anthropic.com","claude.ai","claude.com"]}'
  if run_root jq -e --argjson rule "$rule" '
       .rules | any(.name == $rule.name) as $found
       | if $found then any(.[]; . == $rule) else false end
     ' "$RULES_FILE" >/dev/null; then
    rebuild_and_apply
    log "Claude / Anthropic VPN-only rule is already enabled"
    return
  fi

  if run_root jq -e --argjson rule "$rule" '.rules | any(.name == $rule.name)' "$RULES_FILE" >/dev/null; then
    die "A rule named 'Claude / Anthropic (VPN only)' already exists but differs; inspect it with: $(basename "$0") rules edit"
  fi

  tmp="$(mktemp)"
  run_root jq --argjson rule "$rule" '.rules = [$rule] + .rules' "$RULES_FILE" > "$tmp"
  backup="${RULES_FILE}.backup-$(date +%Y%m%d-%H%M%S)"
  run_root cp "$RULES_FILE" "$backup"
  run_root install -m 0644 "$tmp" "$RULES_FILE"
  rm -f "$tmp"
  rebuild_and_apply
  log "Enabled VPN-only routing for Claude / Anthropic (backup: $backup)"
}

detect_public_ip() {
  local current_ip
  current_ip=""

  ensure_runtime_dependencies

  if command -v curl >/dev/null 2>&1; then
    current_ip="$(curl -fsSL --max-time 8 https://api.ipify.org 2>/dev/null || true)"
    [[ -n "$current_ip" ]] || current_ip="$(curl -fsSL --max-time 8 https://ifconfig.me 2>/dev/null || true)"
    [[ -n "$current_ip" ]] || current_ip="$(curl -fsSL --max-time 8 https://2ip.ru 2>/dev/null || true)"
  fi

  echo "$current_ip"
}

show_status_summary() {
  local current_ip users
  current_ip="$(detect_public_ip)"
  load_state

  echo
  echo "VPN summary:"
  if [[ -n "$current_ip" ]]; then
    echo "  Public IP: $current_ip"
  else
    echo "  Public IP: unavailable"
  fi
  if ! run_root test -f "$STATE_FILE"; then
    echo "  Mode: not configured ($(basename "$0") configure)"
    return
  fi
  echo "  Engine: mihomo"
  if [[ "$ST_MODE" == "subscription" ]]; then
    echo "  Mode: subscription (refreshed by mihomo every ${SUBSCRIPTION_REFRESH_SEC}s)"
    echo "  Subscription URL: $ST_URL"
    echo "  Priority server: ${ST_PRIMARY:-none} (set: $(basename "$0") primary)"
    show_api_summary
  else
    echo "  Mode: $ST_SCOPE"
    users="$(jq -r 'map(tostring) | join(", ")' <<<"$ST_UIDS")"
    [[ -z "$users" ]] || echo "  Routed UIDs: $users"
  fi
  if [[ "$ST_DASH" == "true" ]]; then
    echo "  Dashboard: http://${ST_BIND}/ui/"
  else
    echo "  Dashboard: disabled (enable via: $(basename "$0") reconfigure)"
  fi
  if is_macos; then
    if menubar_is_running; then echo "  Menu-bar icon: on"; else echo "  Menu-bar icon: off ($(basename "$0") menubar on)"; fi
  fi
}

# Live view from mihomo's API: servers in the pool and what the groups point at now.
show_api_summary() {
  local g now
  echo "  Engine: $ENGINE"
  api_call GET /configs >/dev/null 2>&1 || { echo "  $ENGINE API: unreachable"; return; }
  if [[ "$ENGINE" == "mihomo" ]]; then
    echo "  Servers: $(api_call GET /providers/proxies/sub | jq '.proxies | length')"
  fi
  for g in PROXY FAILOVER PRIMARY BACKUP AUTO; do
    now="$(api_call GET "/proxies/${g}" 2>/dev/null | jq -r '.now // empty' 2>/dev/null)" || continue
    [[ -z "$now" ]] || echo "  ${g} -> ${now}"
  done
}

usage() {
  local cmd
  cmd="$(basename "$0")"
  cat <<HELP_EOF
Usage: ${cmd} <command>

Engine: $ENGINE (mihomo by default; sing-box is the legacy option in configure --advanced). Config: $CONFIG_FILE.

Commands:
  configure [--advanced]   Setup. Paste one thing — a subscription URL, a server key
                     (vless:// or ss://) or a JSON config — the type is detected for you;
                     then the rules (Enter = built-in 'ru' preset, or keep the current).
                     --advanced (-a) also asks the input type, users (Linux), dashboard,
                     the priority server, and the engine (mihomo / sing-box legacy).
  reconfigure        Same as configure
  subscribe [url]    With a URL: switch to that subscription (reuses the saved dashboard
                     choice). Without: refresh the saved subscription right now.
  primary [name|n|off]  Advanced: priority server for a subscription. Shows the list
                     without arguments. See "Priority server" below.
  servers            List servers with delay; * active, P priority
  ping [name|n]      Fresh delay test: one server or all, sorted
  use [name|n|auto|failover|direct]   Pick the server in use (like the panel); no argument = list
  config [name|n|off]  Priority server; no argument = pick from a list ("primary" is the same)
  mode [rule|global|direct]   Routing mode (until the next restart)
  conns              Active connections, per server
  ip                 Current public IP, country, and the path it goes through
  speed [foreign|ru] Download speed through the VPN and directly (Russian address)
  dashboard          Show / open the web panel address
  refresh            Refresh the subscription now (same as: subscribe)
  update             Update vpnc to the latest version from main (config is kept)
  menubar [on|off|status]   macOS menu-bar icon: flag of the server in use, red when down;
                     in its menu: server + ping, IP, speed; VPN off/on, restart, open the web panel
  rules edit         Edit the direct-vs-VPN rules file (\$EDITOR, default nano)
  rules import <file|url|vpncr:…|preset>   Replace the rules. A file/URL is JSON {"rules": [...]}
                     or plain text (one entry per line: domain, IP/CIDR, process:Name,
                     port:N; "+" in front = through the VPN, no prefix = direct, # = comment).
                     Preset: ru (Russian sites and popular services, direct)
  rules share [file] Print a short vpncr: string for a rules file (or the current rules);
                     rules import accepts it
  rules list         Show rule groups and their on/off state
  rules toggle <name> on|off   Flip a rule group without opening the editor
  rules apply        Recompile rules into the mihomo config and re-read it (no restart)
  rules protect      Force Claude / Anthropic through the VPN with no direct fallback
  status             Show service status
  start              Start VPN service
  stop               Stop VPN service
  restart            Restart VPN service
  enable             Enable autostart on boot
  disable            Disable autostart on boot
  uninstall          Completely remove mihomo and all configurations
  logs               Follow mihomo logs
  show-config        Print $CONFIG_FILE
  show-state         Print $STATE_FILE
  help               Show this help

Interface (macOS):
  configure / subscribe ask what controls the VPN: 1) menubar icon, 2) web panel, 3) both.
  Change it later by "${cmd} configure --advanced"; the icon
  alone: "${cmd} menubar on|off". Switching the web panel restarts the VPN for a few seconds.
  stop also closes the menu-bar icon; start/restart brings it back if configured.
  disable also stops the VPN and closes the icon; use enable then start to resume.

Web dashboard:
  metacubexd (server list, ping, manual pick) is off by default and only turns on if you
  answer "yes" to "Enable web dashboard?" during configure/subscribe; you are then asked
  for the bind address (IP:port), VPNC_CLASH_API_BIND / the built-in default is offered.
  It is local and has no secret. Once enabled: http://<bind>/ui/.

Direct-vs-VPN rules:
  \$RULES_FILE ($RULES_FILE) starts from the built-in 'ru' preset. Replace it with
  "rules import <file|url|vpncr:…>"; share your own with "rules share <file>".

Subscription:
  mihomo downloads the subscription itself (proxy-providers) every
  ${SUBSCRIPTION_REFRESH_SEC}s (VPNC_SUBSCRIPTION_REFRESH_SEC before configure/subscribe),
  health-checks every server and updates their definitions in place; there is no
  vpnc timer and nothing restarts. Torrent/whitelist-CDN nodes are filtered out.

Priority server (advanced, subscription mode):
  "${cmd} primary <name|number>" pins one server. A guard service watches real traffic (not
  pings): when requests through it get no answers it moves to the fastest other server,
  and returns after 5 minutes once it answers again. If the server disappears from the subscription, traffic goes to the others.
  "primary off" clears it.
HELP_EOF
}

uninstall_vpn() {
  ensure_runtime_dependencies
  echo "[WARN] This will completely remove mihomo and all its configurations!"
  echo "[WARN] The following will be deleted:"
  echo "  - $MIHOMO_BIN and the sing-box binary and /etc/sing-box (if present)"
  echo "  - /etc/mihomo/"
  echo "  - $(os_service_file)"
  echo "  - /usr/local/bin/vpnc"
  echo "  - /usr/local/bin/makrelbka-vpnc"
  echo "  - /usr/local/lib/vpnc/"
  echo
  read -r -p "Are you absolutely sure? Type 'yes' to continue: " confirmation

  if [[ "$confirmation" != "yes" ]]; then
    echo "Uninstall cancelled."
    return
  fi

  echo "Stopping and disabling mihomo service..."
  os_service_stop 2>/dev/null || true
  os_service_disable 2>/dev/null || true

  echo "Clearing routing runtime rules..."
  clear_selected_routing
  clear_legacy_sing_box_routing

  echo "Removing service file..."
  os_service_remove
  os_service_reload

  echo "Removing engines (mihomo, sing-box)..."
  os_engine_cleanup mihomo
  os_engine_cleanup sing-box
  run_root rm -f "$MIHOMO_BIN" "${SINGBOX_BIN:-/usr/local/bin/sing-box}"
  run_root rm -rf /etc/sing-box

  if run_root test -f "$RULES_FILE"; then
    local user_backup
    user_backup="$(default_rules_candidate_path)"
    if [[ -f "$user_backup" ]]; then
      cp "$user_backup" "${user_backup}.backup-$(date +%Y%m%d-%H%M%S)"
    fi
    run_root cp "$RULES_FILE" "$user_backup"
    if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
      run_root chown "$SUDO_USER" "$user_backup" 2>/dev/null || true
    fi
    echo "Saved your routing rules to $user_backup"
    echo "  (bring it back later with: vpnc rules import $user_backup)"
  fi

  echo "Removing configuration directory..."
  run_root rm -rf /etc/mihomo

  echo "Removing manager script..."
  run_root rm -f /usr/local/bin/vpnc /usr/local/bin/makrelbka-vpnc
  run_root rm -rf /usr/local/lib/vpnc

  echo "[SUCCESS] mihomo has been completely uninstalled."
  echo "You may want to reboot your system to clean up any remaining TUN interfaces."
}
