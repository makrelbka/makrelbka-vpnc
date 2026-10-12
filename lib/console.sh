# shellcheck shell=bash
# `vpnc console` — a full-screen text console (works in a terminal and over SSH, on Linux and
# macOS): status, live speed, the server list with pin / priority, mode, VPN on/off, and rules
# import. Same actions as the menu-bar icon; everything it does is also a plain vpnc command.

# Live speed from the engine's /traffic stream: "<down> <up>" in bytes/s (first sample).
console_traffic() {
  local bind secret line
  bind="$(jq -r '.bind' "$CONTROL_FILE" 2>/dev/null)"; secret="$(jq -r '.secret // ""' "$CONTROL_FILE" 2>/dev/null)"
  line="$(curl -s -m 1.5 -H "Authorization: Bearer ${secret}" "http://${bind}/traffic" 2>/dev/null | head -n1)"
  jq -r '"\(.down // 0) \(.up // 0)"' <<<"$line" 2>/dev/null || echo "0 0"
}

console_rate() {
  awk -v b="${1:-0}" 'BEGIN { if (b >= 1048576) printf "%.1f MB/s", b / 1048576; else printf "%.0f KB/s", b / 1024 }'
}

# JSON array [{name, delay}] of the servers: mihomo's provider list, else the PROXY group members.
console_servers() {
  local list
  list="$(api_call GET /providers/proxies/sub 2>/dev/null || true)"
  if [[ -n "$list" ]]; then
    jq -c '[.proxies[] | {name, delay: ((.history // [] | last | .delay) // 0)}]' <<<"$list"
  else
    api_call GET /proxies/PROXY 2>/dev/null | jq -c '[(.all // [])[] | select(. != "AUTO" and . != "DIRECT" and . != "FAILOVER") | {name: ., delay: 0}]'
  fi
}

# console_frame SELECTED TOP ROWS — prints one screen; SERVERS_JSON/MSG are set by the caller.
console_frame() {
  local sel="$1" top="$2" rows="$3" chain mode prio now td down up
  chain="$(active_chain)"
  mode="$(api_call GET /configs 2>/dev/null | jq -r '.mode // "?"')"
  prio="$(primary_name 2>/dev/null || true)"
  now="$(api_call GET /proxies/PROXY 2>/dev/null | jq -r '.now // ""')"
  read -r down up <<<"$(console_traffic)"
  echo "vpnc console   engine: ${ENGINE}   mode: ${mode}   PROXY -> ${now}"
  echo "Path:     ${chain}"
  echo "Speed:    ↓ $(console_rate "$down")   ↑ $(console_rate "$up")"
  echo "Priority: ${prio:-none}"
  echo "──── servers (↑/↓ move · Enter pin · a auto · p priority · 0 no priority) ────"
  jq -r --argjson sel "$sel" --argjson top "$top" --argjson rows "$rows" --arg now "$now" --arg prio "$prio" '
    to_entries | .[$top:($top + $rows)][]
    | "\(if .key == $sel then ">" else " " end) \(.key + 1 | tostring | (" " * (3 - length)) + .). \(.value.name)  \(if .value.delay > 0 then "\(.value.delay) ms" else "" end)\(if .value.name == $now then "  [pinned]" else "" end)\(if .value.name == $prio then "  [priority]" else "" end)"
  ' <<<"$SERVERS_JSON"
  echo "──── m mode · v VPN on/off · r rules import · i ip · q quit ────"
  [[ -z "${MSG:-}" ]] || echo "$MSG"
}

console_ask() { # PROMPT -> sets REPLY after leaving the full screen
  tput rmcup 2>/dev/null; tput cnorm 2>/dev/null
  read -r -p "$1" REPLY || REPLY=""
  tput smcup 2>/dev/null; tput civis 2>/dev/null
}

cmd_console() {
  ensure_cmd jq curl
  [[ -r "$CONTROL_FILE" ]] || die "Not configured (no $CONTROL_FILE): run $(basename "$0") configure"
  SERVERS_JSON="$(console_servers 2>/dev/null || echo '[]')"; MSG=""
  if [[ "${1:-}" == "--once" ]]; then console_frame 0 0 15; return; fi
  [[ -t 0 && -t 1 ]] || die "console needs a terminal (use --once for a single frame)"

  local sel=0 top=0 rows key rest n mode name
  trap 'tput rmcup 2>/dev/null; tput cnorm 2>/dev/null' EXIT
  tput smcup 2>/dev/null; tput civis 2>/dev/null
  while true; do
    n="$(jq 'length' <<<"$SERVERS_JSON")"
    rows=$(( $(tput lines) - 10 )); (( rows < 3 )) && rows=3
    (( sel >= n )) && sel=$(( n > 0 ? n - 1 : 0 ))
    (( sel < top )) && top=$sel
    (( sel >= top + rows )) && top=$(( sel - rows + 1 ))
    tput home; tput ed
    console_frame "$sel" "$top" "$rows"
    key=""; read -rsn1 -t 3 key || { SERVERS_JSON="$(console_servers 2>/dev/null || echo "$SERVERS_JSON")"; continue; }
    if [[ "$key" == $'\e' ]]; then read -rsn2 -t 0.1 rest || true; key="$rest"; fi
    MSG=""
    case "$key" in
      '[A'|k) (( sel > 0 )) && sel=$((sel - 1)) ;;
      '[B'|j) (( sel < n - 1 )) && sel=$((sel + 1)) ;;
      ''|$'\n') name="$(jq -r --argjson i "$sel" '.[$i].name // empty' <<<"$SERVERS_JSON")"
        if [[ -n "$name" ]] && api_call PUT /proxies/PROXY "$(jq -cn --arg n "$name" '{name: $n}')" >/dev/null 2>&1; then MSG="Pinned: $name"; else MSG="Could not pin"; fi ;;
      a) api_call PUT /proxies/PROXY '{"name":"AUTO"}' >/dev/null 2>&1 && MSG="PROXY -> AUTO" || MSG="Could not switch to AUTO" ;;
      m) mode="$(api_call GET /configs | jq -r '.mode')"
         case "$mode" in rule) mode=global ;; global) mode=direct ;; *) mode=rule ;; esac
         api_call PATCH /configs "$(jq -cn --arg m "$mode" '{mode: $m}')" >/dev/null 2>&1 && MSG="Mode: $mode" || MSG="Could not change the mode" ;;
      p|0) name=""; [[ "$key" == p ]] && name="$(jq -r --argjson i "$sel" '.[$i].name // empty' <<<"$SERVERS_JSON")"
        tput rmcup 2>/dev/null; tput cnorm 2>/dev/null
        cmd_primary "${name:-off}" || true; sleep 1
        tput smcup 2>/dev/null; tput civis 2>/dev/null; MSG="Priority: ${name:-none}" ;;
      v) console_ask "Turn the VPN off (stop) or on (start)? [off/on]: "
         tput rmcup 2>/dev/null
         case "$REPLY" in off) os_service_stop || true ;; on) os_service_start || true ;; esac
         sleep 1; tput smcup 2>/dev/null; MSG="done: ${REPLY:-nothing}" ;;
      r) console_ask "Rules: file, URL, vpncr: string or preset (ru), empty = cancel: "
         if [[ -n "$REPLY" ]]; then
           tput rmcup 2>/dev/null
           ( cmd_rules_import "$REPLY" && cmd_rules_apply ) || true
           sleep 1; tput smcup 2>/dev/null; MSG="Rules imported"
         fi ;;
      i) MSG="$(ip_lookup | jq -r '"IP \(.ip)  \(.country) \(.city // "")  \(.org // "")"' 2>/dev/null)" ;;
      q|Q) break ;;
    esac
  done
}
