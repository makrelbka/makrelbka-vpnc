# vpnc for Windows (PowerShell 5.1+). Same commands as the bash version: configure, on/off,
# status, ip, servers, use, primary, mode, rules {import|list|share|apply}, uninstall.
# Engine: mihomo only. Data lives in %USERPROFILE%\.vpnc (override: $env:VPNC_HOME).
# Default is a local proxy on 127.0.0.1:7890 (safe: routes and SSH stay untouched);
# `--tun` / `vpnc on --tun` additionally turns on a TUN adapter with auto-route (needs admin + wintun.dll).
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$Home_ = if ($env:VPNC_HOME) { $env:VPNC_HOME } else { Join-Path $env:USERPROFILE '.vpnc' }
$BinDir = Join-Path $Home_ 'bin'
$Mihomo = Join-Path $BinDir 'mihomo.exe'
$ConfigFile = Join-Path $Home_ 'config.yaml'
$StateFile = Join-Path $Home_ 'state.json'
$RulesFile = Join-Path $Home_ 'rules.json'
$PidFile = Join-Path $Home_ 'mihomo.pid'
$LogFile = Join-Path $Home_ 'mihomo.log'
$MihomoVersion = if ($env:VPNC_MIHOMO_VERSION) { $env:VPNC_MIHOMO_VERSION } else { '1.19.31' }
$Probe = 'https://www.gstatic.com/generate_204'
$SubExclude = 'Торрент|Белые списки'
$ApiBind = '127.0.0.1:9090'
$MixedPort = 7890
$LibDir = @((Join-Path $PSScriptRoot '..\lib'), (Join-Path $PSScriptRoot 'lib'), $PSScriptRoot, (Join-Path $Home_ 'lib')) | Where-Object { Test-Path (Join-Path $_ 'vpnc-rules.ru.json') } | Select-Object -First 1

function Die($m) { Write-Host "vpnc: $m" -ForegroundColor Red; exit 1 }
function Log($m) { Write-Host $m }
function Save-Text($path, $text) {
  New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null
  [IO.File]::WriteAllText($path, $text, (New-Object Text.UTF8Encoding($false)))
}
function Read-Obj($path) { Get-Content -Raw -Encoding UTF8 $path | ConvertFrom-Json }
function ToJson($o) { $o | ConvertTo-Json -Depth 20 -Compress }

# ---------- engine download ----------
function Install-Mihomo {
  if (Test-Path $Mihomo) { return }
  $arch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
  $tag = "v$MihomoVersion"
  $url = "https://github.com/MetaCubeX/mihomo/releases/download/$tag/mihomo-windows-$arch-$tag.zip"
  Log "Downloading mihomo $tag ($arch)..."
  $zip = Join-Path $env:TEMP 'vpnc-mihomo.zip'
  $tmp = Join-Path $env:TEMP 'vpnc-mihomo'
  try { Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $zip } catch { Die "could not download $url ($($_.Exception.Message))" }
  if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
  Expand-Archive -Path $zip -DestinationPath $tmp
  New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
  $exe = Get-ChildItem $tmp -Filter '*.exe' | Select-Object -First 1
  if (-not $exe) { Die 'no mihomo.exe in the archive' }
  Move-Item -Force $exe.FullName $Mihomo
  Remove-Item -Recurse -Force $tmp, $zip
}

# ---------- input -> proxy ----------
function Get-Q($uri) {
  $q = @{}
  foreach ($kv in ($uri.Query.TrimStart('?') -split '&')) {
    if ($kv -match '^([^=]+)=(.*)$') { $q[$Matches[1]] = [Uri]::UnescapeDataString($Matches[2].Replace('+', ' ')) }
  }
  $q
}

function ConvertFrom-VlessUri($s) {
  $u = [Uri]$s
  $q = Get-Q $u
  $net = if ($q.type) { $q.type } else { 'tcp' }
  $p = [ordered]@{ name = 'SERVER'; type = 'vless'; server = $u.Host; port = $u.Port; uuid = $u.UserInfo; udp = $true; network = $net }
  if ($q.flow) { $p.flow = $q.flow }
  if ($q.security -in 'tls', 'reality') {
    $p.tls = $true
    $p.servername = if ($q.sni) { $q.sni } else { $u.Host }
    $p['client-fingerprint'] = if ($q.fp) { $q.fp } else { 'chrome' }
    if ($q.alpn) { $p.alpn = @($q.alpn -split ',') }
  }
  if ($q.security -eq 'reality') { $p['reality-opts'] = [ordered]@{ 'public-key' = $q.pbk; 'short-id' = [string]$q.sid } }
  if ($net -eq 'ws') {
    $ws = [ordered]@{ path = $(if ($q.path) { $q.path } else { '/' }) }
    if ($q.host) { $ws.headers = @{ Host = $q.host } }
    $p['ws-opts'] = $ws
  }
  if ($net -eq 'grpc') { $p['grpc-opts'] = @{ 'grpc-service-name' = [string]$q.serviceName } }
  $p
}

function ConvertFrom-SsUri($s) {
  $body = $s.Substring(5); $body = ($body -split '#')[0]; $body = ($body -split '\?')[0]
  if ($body -notmatch '@') {
    $pad = '=' * ((4 - $body.Length % 4) % 4)
    $body = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($body.Replace('-', '+').Replace('_', '/') + $pad)))
  }
  elseif ($body -match '^([^@:]+)@') {  # base64(method:password)@host:port
    $pre = $Matches[1]; $pad = '=' * ((4 - $pre.Length % 4) % 4)
    try { $dec = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($pre.Replace('-', '+').Replace('_', '/') + $pad))); $body = $dec + $body.Substring($pre.Length) } catch {}
  }
  if ($body -notmatch '^([^:]+):(.+)@([^:@]+):(\d+)$') { Die 'cannot read the ss:// key' }
  [ordered]@{ name = 'SERVER'; type = 'ss'; server = $Matches[3]; port = [int]$Matches[4]; cipher = $Matches[1]; password = [uri]::UnescapeDataString($Matches[2]); udp = $true }
}

function Read-Input {
  $in = (Read-Host 'Paste a subscription URL, a vless:// or ss:// key').Trim()
  if ($in -match '^https?://') { return @{ mode = 'subscription'; url = $in; proxy = $null } }
  if ($in -match '^vless://') { return @{ mode = 'single'; url = ''; proxy = (ConvertFrom-VlessUri $in) } }
  if ($in -match '^ss://') { return @{ mode = 'single'; url = ''; proxy = (ConvertFrom-SsUri $in) } }
  Die 'not recognised: expected https://… subscription, vless:// or ss://'
}

# ---------- state ----------
function Load-State {
  if (-not (Test-Path $StateFile)) { Die 'not configured yet; run: vpnc configure' }
  Read-Obj $StateFile
}
function Save-State($st) { Save-Text $StateFile (ToJson $st) }

# ---------- rules ----------
function Convert-RulesText($text) {
  $groups = @{ proxy = @{}; direct = @{} }
  $n = 0
  foreach ($raw in ($text -split "`n")) {
    $n++
    $line = ($raw -replace '#.*', '').Trim()
    if ($line -eq '') { continue }
    $dest = 'direct'
    if ($line.StartsWith('+')) { $dest = 'proxy'; $line = $line.Substring(1).Trim() }
    $type = $null; $v = $null
    if ($line -match '^(DOMAIN-SUFFIX|DOMAIN-KEYWORD|DOMAIN|IP-CIDR6?|PROCESS-NAME),([^,]+)(?:,([^,]+))?') {
      $v = $Matches[2]; $t = "$($Matches[3])".ToUpper()
      if ($t -ne '' -and $t -ne 'DIRECT') { $dest = 'proxy' }
      $type = @{ 'DOMAIN-SUFFIX' = 'domain_suffix'; 'DOMAIN-KEYWORD' = 'domain_keyword'; 'DOMAIN' = 'domain'; 'PROCESS-NAME' = 'process_name' }[$Matches[1]]
      if (-not $type) { $type = 'ip_cidr' }
    }
    elseif ($line -match '^process:(.+)') { $type = 'process_name'; $v = $Matches[1] }
    elseif ($line -match '^keyword:(.+)') { $type = 'domain_keyword'; $v = $Matches[1] }
    elseif ($line -match '^port:(\d+)$') { $type = 'port'; $v = [int]$Matches[1] }
    elseif ($line -match '^port:(\d+)-(\d+)$') { $type = 'port_range'; $v = "$($Matches[1]):$($Matches[2])" }
    elseif ($line -match '^port:') { Die "line ${n}: bad port" }
    else {
      if ($line -match '\s') { Die "line ${n}: cannot read: $line" }
      $v = $line -replace '^domain:', '' -replace '^\*\.', '' -replace '^\.', ''
      if ($v -match '^[0-9.]+(/[0-9]+)?$') { $type = 'ip_cidr'; if ($v -notmatch '/') { $v = "$v/32" } }
      elseif ($v -match ':' -and $v -match '/\d+$') { $type = 'ip_cidr' }
      else { $type = 'domain_suffix' }
    }
    if (-not $groups[$dest].ContainsKey($type)) { $groups[$dest][$type] = New-Object Collections.ArrayList }
    if ($groups[$dest][$type] -notcontains $v) { [void]$groups[$dest][$type].Add($v) }
  }
  $rules = @()
  foreach ($d in 'proxy', 'direct') {
    if ($groups[$d].Count -eq 0) { continue }
    $g = [ordered]@{ name = $(if ($d -eq 'proxy') { 'Text: via VPN' } else { 'Text: direct' }); switch = $true; outbound = $d }
    foreach ($k in $groups[$d].Keys) { $g[$k] = @($groups[$d][$k]) }
    $rules += $g
  }
  if ($rules.Count -eq 0) { Die 'no rules found in the text' }
  [ordered]@{ rules = $rules }
}

function Decode-Vpncr($s) {
  $b = ($s -replace '^vpncr:', '' -replace '\s', '').Replace('-', '+').Replace('_', '/')
  $b += '=' * ((4 - $b.Length % 4) % 4)
  try {
    $ms = New-Object IO.MemoryStream (, [Convert]::FromBase64String($b))
    $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionMode]::Decompress)
    (New-Object IO.StreamReader($gz, [Text.Encoding]::UTF8)).ReadToEnd()
  } catch { Die 'not a valid vpncr: string' }
}

function Fetch-Rules($src) {
  if ($src -match '^vpncr:') { return Decode-Vpncr $src }
  if ($src -match '^https?://') { return (Invoke-WebRequest -UseBasicParsing -Uri $src).Content }
  if (Test-Path $src -PathType Leaf) { return Get-Content -Raw -Encoding UTF8 $src }
  if ($src -match '^[a-z0-9_-]+$' -and $LibDir -and (Test-Path (Join-Path $LibDir "vpnc-rules.$src.json"))) {
    return Get-Content -Raw -Encoding UTF8 (Join-Path $LibDir "vpnc-rules.$src.json")
  }
  Die "not a file, URL, vpncr: string or preset name: $src"
}

function Rules-ToObj($content) {
  $t = $content.Trim()
  if ($t -match '^vpncr:' -and ($t -split "`n").Count -le 2) { $t = (Decode-Vpncr $t).Trim() }
  if ($t.StartsWith('{')) {
    try { $o = $t | ConvertFrom-Json } catch { Die 'not valid JSON' }
    if (-not $o.rules) { Die 'JSON must look like {"rules": [...]}' }
    return $o
  }
  Convert-RulesText $t
}

function Import-Rules($src) {
  $obj = Rules-ToObj (Fetch-Rules $src)
  if (Test-Path $RulesFile) { Copy-Item $RulesFile "$RulesFile.bak-$(Get-Date -Format yyyyMMdd-HHmmss)" }
  Save-Text $RulesFile ($obj | ConvertTo-Json -Depth 20)
  Log "Rules imported: $(@($obj.rules).Count) groups"
}

function Ensure-Rules { if (-not (Test-Path $RulesFile) -and $LibDir) { Import-Rules 'ru' } }

function Compile-Rules {
  Ensure-Rules
  if (-not (Test-Path $RulesFile)) { return @() }
  $map = [ordered]@{ domain = 'DOMAIN'; domain_suffix = 'DOMAIN-SUFFIX'; domain_keyword = 'DOMAIN-KEYWORD'; domain_regex = 'DOMAIN-REGEX'
    ip_cidr = 'IP-CIDR'; port = 'DST-PORT'; port_range = 'DST-PORT'; process_name = 'PROCESS-NAME'; network = 'NETWORK' }
  $out = New-Object Collections.ArrayList
  foreach ($r in (Read-Obj $RulesFile).rules) {
    if ($r.switch -ne $true) { continue }
    $target = if ($r.outbound -eq 'direct') { 'DIRECT' } else { 'PROXY' }
    $ks = @($map.Keys | Where-Object { $r.$_ -and @($r.$_).Count -gt 0 })
    if ($ks.Count -eq 0) { continue }
    $term = {
      param($k, $v)
      $v = "$v"; if ($k -eq 'port_range') { $v = $v.Replace(':', '-') }
      $t = $map[$k]; if ($k -eq 'ip_cidr' -and $v.Contains(':')) { $t = 'IP-CIDR6' }
      "$t,$v"
    }
    if ($ks.Count -eq 1 -or $r.or -ne $false) {
      foreach ($k in $ks) { foreach ($v in @($r.$k)) { $l = (& $term $k $v) + ",$target"; if ($k -eq 'ip_cidr') { $l += ',no-resolve' }; [void]$out.Add($l) } }
    } else {
      $parts = foreach ($k in $ks) {
        $vs = @($r.$k)
        if ($vs.Count -eq 1) { '(' + (& $term $k $vs[0]) + ')' }
        else { '(OR,(' + ((@($vs | ForEach-Object { '(' + (& $term $k $_) + ')' })) -join ',') + '))' }
      }
      [void]$out.Add('AND,(' + ($parts -join ',') + "),$target")
    }
  }
  $out.ToArray()
}

# ---------- config ----------
function Build-Config($st, [bool]$tun) {
  $rules = [string[]](@(Compile-Rules) + 'MATCH,PROXY')
  $cfg = [ordered]@{
    mode = 'rule'; 'log-level' = 'info'; 'allow-lan' = $false; ipv6 = $false; 'unified-delay' = $true
    'mixed-port' = $MixedPort; 'external-controller' = $ApiBind; secret = [string]$st.secret
    profile = @{ 'store-selected' = $true }
    dns = [ordered]@{ enable = $true; ipv6 = $false; 'enhanced-mode' = 'fake-ip'
      'default-nameserver' = @('1.1.1.1', '8.8.8.8')
      nameserver = @('https://1.1.1.1/dns-query', 'https://8.8.8.8/dns-query')
      'proxy-server-nameserver' = @('https://1.1.1.1/dns-query', 'https://8.8.8.8/dns-query') }
    sniffer = [ordered]@{ enable = $true; 'force-dns-mapping' = $true; 'parse-pure-ip' = $true; 'override-destination' = $false
      sniff = @{ HTTP = @{ ports = @(80, '8080-8880') }; TLS = @{ ports = @(443, 8443) }; QUIC = @{ ports = @(443, 8443) } } }
  }
  if ($tun) {
    $cfg.tun = [ordered]@{ enable = $true; stack = 'mixed'; 'auto-route' = $true; 'auto-detect-interface' = $true; 'strict-route' = $false
      'dns-hijack' = @('any:53'); mtu = 1500
      # keep LAN and the SSH path out of the tunnel so a remote machine does not lock itself out
      'route-exclude-address' = @('10.0.0.0/8', '172.16.0.0/12', '192.168.0.0/16', '169.254.0.0/16') }
  }
  if ($st.mode -eq 'subscription') {
    $cfg['proxy-providers'] = @{ sub = [ordered]@{ type = 'http'; url = $st.url; path = './providers/sub.yaml'; interval = 300
      'exclude-filter' = $SubExclude; 'health-check' = @{ enable = $true; url = $Probe; interval = 60 } } }
    $groups = @([ordered]@{ name = 'AUTO'; type = 'url-test'; use = @('sub'); url = $Probe; interval = 180; tolerance = 50; lazy = $true })
    $first = @('AUTO')
    if ($st.primary) {
      $esc = [regex]::Replace($st.primary, '[.^$|?*+()\[\]{}\\]', { param($m) '\' + $m.Value })
      $groups += [ordered]@{ name = 'PRIMARY'; type = 'select'; use = @('sub'); filter = "^$esc`$" }
      $groups += [ordered]@{ name = 'BACKUP'; type = 'url-test'; use = @('sub'); 'exclude-filter' = "^$esc`$|$SubExclude"; url = $Probe; interval = 300; tolerance = 50; lazy = $true }
      $groups += [ordered]@{ name = 'FAILOVER'; type = 'fallback'; proxies = @('PRIMARY', 'BACKUP'); url = $Probe; interval = 60 }
      $first = @('FAILOVER', 'AUTO')
    }
    $groups += [ordered]@{ name = 'PROXY'; type = 'select'; use = @('sub'); proxies = ($first + 'DIRECT') }
    $cfg['proxy-groups'] = $groups
  } else {
    $cfg.proxies = @($st.proxy)
    $cfg['proxy-groups'] = @([ordered]@{ name = 'PROXY'; type = 'select'; proxies = @('SERVER', 'DIRECT') })
  }
  $cfg.rules = $rules
  $cfg
}

function Write-Config($st, [bool]$tun) {
  $cfg = Build-Config $st $tun
  Save-Text $ConfigFile (ToJson $cfg)
  $o = & $Mihomo -t -d $Home_ -f $ConfigFile 2>&1
  if ($LASTEXITCODE -ne 0) { Die "mihomo rejected the config:`n$o" }
}

# ---------- process / API ----------
function Get-Running {
  if (-not (Test-Path $PidFile)) { return $null }
  Get-Process -Id ([int](Get-Content $PidFile)) -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -like 'mihomo*' }
}

function Api($method, $path, $body) {
  $st = Load-State
  $h = @{ Authorization = "Bearer $($st.secret)" }
  $p = @{ UseBasicParsing = $true; Method = $method; Uri = "http://$ApiBind$path"; Headers = $h; TimeoutSec = 10 }
  if ($body) { $p.Body = (ToJson $body); $p.ContentType = 'application/json' }
  $r = Invoke-WebRequest @p
  if ($r.Content) { $r.Content | ConvertFrom-Json }
}

function Start-Vpn([bool]$tun) {
  if (Get-Running) { Die 'already running (vpnc off, then vpnc on)' }
  $st = Load-State
  Install-Mihomo
  Write-Config $st $tun
  # Win32_Process.Create detaches the engine from this console/SSH session so it survives logout
  $cmd = "`"$Mihomo`" -d `"$Home_`" -f `"$ConfigFile`""
  $r = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = "cmd.exe /c `"$cmd > `"$LogFile`" 2>&1`""; CurrentDirectory = $Home_ }
  if ($r.ReturnValue -ne 0) { Die "could not start (code $($r.ReturnValue))" }
  for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Milliseconds 500
    $p = Get-Process -Name mihomo -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($p) { Save-Text $PidFile "$($p.Id)"; try { Api GET '/version' | Out-Null; Log "VPN is on (local proxy 127.0.0.1:$MixedPort$(if ($tun) { ', TUN' }))"; return } catch {} }
  }
  Die "mihomo did not come up; see $LogFile"
}

function Stop-Vpn {
  $p = Get-Running
  if (-not $p) { Log 'VPN is already off'; return }
  Stop-Process -Id $p.Id -Force
  Remove-Item $PidFile -ErrorAction SilentlyContinue
  Log 'VPN is off'
}

# ---------- commands ----------
function Get-Ip {
  $px = "http://127.0.0.1:$MixedPort"
  foreach ($u in 'https://ipinfo.io/json', 'https://ipwho.is/') {
    try {
      $r = Invoke-WebRequest -UseBasicParsing -Uri $u -Proxy $px -TimeoutSec 15 | Select-Object -ExpandProperty Content | ConvertFrom-Json
      if ($r.ip) { return "$($r.ip)  $($r.city), $($r.country)$(if ($r.country_code) { '' })" }
    } catch {}
  }
  'unknown (no answer through the proxy)'
}

function Server-Names($st) {
  if ($st.mode -ne 'subscription') { return @('SERVER') }
  @((Api GET '/providers/proxies/sub').proxies | ForEach-Object { $_.name })
}

function Resolve-Server($arg, $st) {
  $names = Server-Names $st
  if ($arg -match '^\d+$') {
    if ([int]$arg -lt 1 -or [int]$arg -gt $names.Count) { Die "no server number $arg" }
    return $names[[int]$arg - 1]
  }
  if ($names -notcontains $arg) { Die "no such server: $arg" }
  $arg
}

function Cmd-Configure($a) {
  $adv = ($a -contains '--advanced') -or ($a -contains '-a')
  $tun = $a -contains '--tun'
  New-Item -ItemType Directory -Force -Path $Home_ | Out-Null
  $in = Read-Input
  $st = [ordered]@{ mode = $in.mode; url = $in.url; proxy = $in.proxy; primary = ''; tun = $tun
    secret = (-join ((48..57) + (97..122) | Get-Random -Count 24 | ForEach-Object { [char]$_ })) }
  if ($adv) {
    $r = Read-Host 'Rules: file, URL, vpncr: string or preset (Enter = ru)'
    Import-Rules $(if ($r.Trim()) { $r.Trim() } else { 'ru' })
  } else {
    if (-not (Test-Path $RulesFile)) { $r = Read-Host 'Rules: file, URL, vpncr: string or preset (Enter = ru, Russian sites direct)'; Import-Rules $(if ($r.Trim()) { $r.Trim() } else { 'ru' }) }
  }
  Save-State $st
  Install-Mihomo
  if ($st.mode -eq 'subscription') {
    Write-Config $st $false
    Log 'Checking the subscription (starts the engine briefly)...'
  }
  if (Get-Running) { Stop-Vpn }
  Start-Vpn $tun
  if ($st.mode -eq 'subscription') {
    $names = @(); for ($i = 0; $i -lt 20 -and $names.Count -eq 0; $i++) { Start-Sleep 1; try { $names = @(Server-Names $st) } catch {} }
    if ($names.Count -gt 0) {
      Log "Servers: $($names.Count)"; $i = 0; $names | ForEach-Object { $i++; Log ("  {0,2}  {1}" -f $i, $_) }
      $p = Read-Host 'Priority server: number or name (Enter = automatic)'
      if ($p.Trim()) { $st.primary = Resolve-Server $p.Trim() $st; Save-State $st; Stop-Vpn; Start-Vpn $tun }
    }
  }
  Log "IP via VPN: $(Get-Ip)"
  Log "Use it: set the proxy of an app/system to 127.0.0.1:$MixedPort  |  vpnc status  vpnc servers  vpnc rules list  vpnc off"
}

function Cmd-Status {
  $p = Get-Running
  Log "VPN: $(if ($p) { "on (pid $($p.Id))" } else { 'off' })"
  if (-not (Test-Path $StateFile)) { return }
  $st = Load-State
  Log "Mode: $($st.mode)   Local proxy: 127.0.0.1:$MixedPort   TUN: $($st.tun)"
  if ($p) {
    try { $c = Api GET '/configs'; Log "Routing mode: $($c.mode)" } catch {}
    try { Log "Now: $((Api GET '/proxies/PROXY').now)" } catch {}
  }
}

function Cmd-Servers {
  $st = Load-State
  $now = try { (Api GET '/proxies/PROXY').now } catch { '' }
  $i = 0
  Server-Names $st | ForEach-Object { $i++; Log ("{0} {1,2}  {2}" -f $(if ($_ -eq $now) { '*' } else { ' ' }), $i, $_) }
}

function Cmd-Rules($a) {
  switch ($a[0]) {
    'import' { if (-not $a[1]) { Die 'usage: vpnc rules import <file|url|vpncr:…|preset>' }; Import-Rules (($a[1..($a.Count - 1)]) -join ' '); Rules-Apply }
    'list' { Ensure-Rules; (Read-Obj $RulesFile).rules | ForEach-Object { Log ("{0,-4} {1,-8} {2}" -f $(if ($_.switch) { 'on' } else { 'off' }), $_.outbound, $_.name) } }
    'share' {
      Ensure-Rules
      $ms = New-Object IO.MemoryStream
      $gz = New-Object IO.Compression.GZipStream($ms, [IO.Compression.CompressionLevel]::Optimal, $true)
      $b = [Text.Encoding]::UTF8.GetBytes((Get-Content -Raw -Encoding UTF8 $RulesFile)); $gz.Write($b, 0, $b.Length); $gz.Close()
      Log ('vpncr:' + [Convert]::ToBase64String($ms.ToArray()).Replace('+', '-').Replace('/', '_').TrimEnd('='))
    }
    'apply' { Rules-Apply }
    default { Die 'usage: vpnc rules {import|list|share|apply}' }
  }
}

function Rules-Apply {
  if (-not (Get-Running)) { Log 'Rules saved; they apply on the next `vpnc on`.'; return }
  $st = Load-State
  Write-Config $st ([bool]$st.tun)
  Api PUT '/configs?force=true' @{ path = $ConfigFile } | Out-Null
  Log 'Rules applied'
}

function Cmd-Uninstall {
  Stop-Vpn
  if (Test-Path $Home_) { Remove-Item -Recurse -Force $Home_ }
  Log "Removed $Home_"
}

function Usage {
  @'
vpnc (Windows)
  configure [--advanced|-a] [--tun]  set up: paste a subscription URL / vless:// / ss:// key
  on [--tun] | off                   start / stop (local proxy 127.0.0.1:7890; --tun = system-wide, needs admin + wintun.dll)
  status | ip | servers              state, exit IP, server list (* = in use)
  use <n|name>                       pick a server        primary <n|name|off>  priority server
  mode [rule|global|direct]          routing mode
  rules {import <src>|list|share|apply}   src = file, URL, vpncr: string or preset (ru)
  uninstall                          stop and remove %USERPROFILE%\.vpnc
'@ | Write-Host
}

$cmd = if ($args.Count) { $args[0] } else { 'help' }
$rest = @(if ($args.Count -gt 1) { $args[1..($args.Count - 1)] })
switch ($cmd) {
  { $_ -in 'configure', 'reconfigure' } { Cmd-Configure $rest }
  'on' { Start-Vpn ($rest -contains '--tun') }
  'off' { Stop-Vpn }
  'status' { Cmd-Status }
  'ip' { Log (Get-Ip) }
  { $_ -in 'servers', 'ls' } { Cmd-Servers }
  'use' {
    $st = Load-State; $s = Resolve-Server $rest[0] $st
    Api PUT '/proxies/PROXY' @{ name = $s } | Out-Null; Log "Server: $s"
  }
  'primary' {
    $st = Load-State
    $st.primary = if ($rest[0] -in $null, 'off') { '' } else { Resolve-Server $rest[0] $st }
    Save-State $st; Rules-Apply; Log "Priority: $(if ($st.primary) { $st.primary } else { 'automatic' })"
  }
  'mode' {
    if (-not $rest[0]) { Log "Mode: $((Api GET '/configs').mode)" }
    elseif ($rest[0] -notin 'rule', 'global', 'direct') { Die 'usage: vpnc mode [rule|global|direct]' }
    else { Api PATCH '/configs' @{ mode = $rest[0] } | Out-Null; Log "Mode: $($rest[0])" }
  }
  'rules' { Cmd-Rules $rest }
  'uninstall' { Cmd-Uninstall }
  default { Usage }
}
