# NetWatch - local real-time TCP connection monitor with IP geolocation + app icons
# Serves dashboard at http://127.0.0.1:8642 (run start.bat)

param(
    [int]$Port = 8642,
    [switch]$NoBrowser
)

$ErrorActionPreference = 'Continue'
$Root = $PSScriptRoot
if (-not $Root) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Path }
Add-Type -AssemblyName System.Drawing
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}

# ---- state ----------------------------------------------------------------
$GeoCache   = [hashtable]::Synchronized(@{})   # ip -> {status='ok'|'pending'|'failed', geo, isp, country, at, retryAt}
$GeoQueue   = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
$ProcCache  = @{}    # pid -> {name, desc, path, start, at}
$IconCache  = @{}    # exe path -> png bytes ($null if unavailable)
$RateCache  = [hashtable]::Synchronized(@{})   # base process name -> bytes/sec (I/O counter, approximate; filled by worker)
$ConnCache  = $null
$ConnCacheAt = 0

# DNS cache observation (approximate SNI: map resolved domain -> IP); filled by background worker
$DnsIpMap   = [hashtable]::Synchronized(@{})   # ip -> {domain, at}
$DnsRecent  = [hashtable]::Synchronized(@{})   # domain -> {first, last, ips}
$EnvCacheJson = $null
$EnvCacheAt = 0
$AdapterCacheAt = 0
$AdapterCache = $null
$ListenCacheAt = 0
$ListenCache = $null
$DohIps = @{
    '8.8.8.8' = $true; '8.8.4.4' = $true; '1.1.1.1' = $true; '1.0.0.1' = $true
    '9.9.9.9' = $true; '149.112.112.112' = $true; '208.67.222.222' = $true; '208.67.220.220' = $true
    '94.140.14.14' = $true; '94.140.15.15' = $true
}
$DohDomains = @{
    'dns.google' = $true; 'cloudflare-dns.com' = $true; 'dns.quad9.net' = $true
    'doh.opendns.com' = $true; 'dns.adguard-dns.com' = $true; 'dns.nextdns.io' = $true
    'mozilla.cloudflare-dns.com' = $true
}

# heuristic proxy/VPN client signatures.
# Name regex: matched against process name and (for distinctive clients) description.
# Weak tokens (leaf/naive/outline/netch/verge/gost) are matched against the PROCESS NAME only.
$ProxyNameRegex = '(?<![a-z0-9])(clash|mihomo|v2ray|v2rayn|xray|sing-box|singbox|shadowsocks|sslocal|ss-local|ssr-|trojan|hysteria|wireguard|openvpn|tailscale|proxifier|shadowrocket|juicity|tuic|qv2ray|nekoray|nekobox|flclash|karing|naiveproxy|gost|leaf|naive|outline|netch|verge)(?![a-z0-9])'
$ProxyDescRegex = '(?<![a-z0-9])(wireguard|openvpn|tailscale|v2ray|v2rayn|xray|sing-box|singbox|shadowsocks|hysteria|proxifier|shadowrocket|qv2ray|nekoray|nekobox|flclash|karing|naiveproxy|mihomo|clash for windows|clash verge|v2rayng|trojan)(?![a-z0-9])'
$ProxyLocalPorts = @(1080,1081,2080,7890,7891,7892,7893,7894,7895,8118,8388,9050,10808,10809,20170,20171,9910)

# ---- helpers --------------------------------------------------------------
function Normalize-IP([string]$ip) {
    if ([string]::IsNullOrWhiteSpace($ip)) { return '' }
    $ip = $ip.Trim()
    if ($ip -match '^::ffff:(\d{1,3}(?:\.\d{1,3}){3})$') { return $Matches[1] }
    return $ip
}

function Is-Private([string]$ip) {
    $ip = Normalize-IP $ip
    if (-not $ip) { return $false }
    if ($ip -match '^(127\.|10\.|192\.168\.|169\.254\.)') { return $true }
    if ($ip -match '^172\.(1[6-9]|2[0-9]|3[01])\.') { return $true }
    if ($ip -match '^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.') { return $true }  # CGNAT 100.64/10
    if ($ip -match '^(::1$|fe80:|fc|fd)') { return $true }
    return $false
}

function Get-ProcInfo([int]$p) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $e = $ProcCache[$p]
    if ($e -and ($now - $e.at) -lt 8000) { return $e }

    $info = @{ name = ''; desc = ''; path = ''; start = 0; at = $now }
    $pr = $null
    try { $pr = Get-Process -Id $p -ErrorAction Stop } catch { $pr = $null }
    if ($pr) {
        try { $info.name = [string]$pr.Name } catch {}
        try { $info.desc = [string]$pr.Description } catch {}
        try { $info.path = [string]$pr.Path } catch {}
        try { $info.start = [long]$pr.StartTime.Ticks } catch {}
        try { $pr.Dispose() } catch {}
        $ProcCache[$p] = $info
        return $info
    }
    if ($e) {
        # process already gone: keep last identity briefly (connection snapshot may still list it)
        if (($now - $e.at) -lt 15000) { return $e }
        $ProcCache.Remove($p)
    }
    return $info
}

function Get-IconPng([string]$exePath) {
    if (-not $exePath) { return $null }
    if ($IconCache.ContainsKey($exePath)) { return $IconCache[$exePath] }
    $bytes = $null
    try {
        $ico = [System.Drawing.Icon]::ExtractAssociatedIcon($exePath)
        if ($ico) {
            $bmp = $ico.ToBitmap()
            $ms = New-Object System.IO.MemoryStream
            $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
            $bytes = $ms.ToArray()
            $bmp.Dispose(); $ico.Dispose(); $ms.Dispose()
        }
    } catch { $bytes = $null }
    $IconCache[$exePath] = $bytes
    return $bytes
}

function Get-ConnSnapshot {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($null -ne $ConnCache -and ($now - $script:ConnCacheAt) -lt 350) { return $script:ConnCache }
    $snap = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue)
    $script:ConnCache = $snap
    $script:ConnCacheAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    return $snap
}

function Get-ProxyFlag($pi, [string]$rip, [int]$port) {
    $name = if ($pi -and $pi.name) { ([string]$pi.name).ToLowerInvariant() } else { '' }
    $desc = if ($pi -and $pi.desc) { ([string]$pi.desc).ToLowerInvariant() } else { '' }
    if ($name -and ($name -match $ProxyNameRegex)) { return 1 }
    if ($desc -and ($desc -match $ProxyDescRegex)) { return 1 }
    if ($rip -eq '127.0.0.1' -and ($ProxyLocalPorts -contains $port)) { return 2 }
    return 0
}

function Get-GeoEntry([string]$ip) {
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $e = $GeoCache[$ip]
    if ($e) {
        if ($e.status -eq 'ok' -and ($now - $e.at) -lt 21600) { return $e }   # ok cached 6h
        if ($e.status -eq 'pending' -and ($now - $e.at) -lt 600) { return $e }
        if ($e.status -eq 'failed' -and $null -ne $e.retryAt -and $now -lt $e.retryAt) { return $e }
    }
    if ($ip -notmatch '^[0-9a-fA-F:.]+$') { return @{ status = 'failed'; retryAt = $now + 3600; at = $now } }
    $GeoCache[$ip] = @{ status = 'pending'; at = $now }
    $GeoQueue.Enqueue($ip)
    return $GeoCache[$ip]
}

# ---- background geo lookup worker (HTTPS, never blocks request handling) ---
$geoWorker = @'
param($cache, $queue)
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 } catch {}
while ($true) {
    $ip = $null
    if (-not $queue.TryDequeue([ref]$ip)) { Start-Sleep -Milliseconds 200; continue }
    if (-not $ip) { continue }
    $existing = $cache[$ip]
    if ($existing -and $existing.status -eq 'ok' -and ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $existing.at) -lt 21600) { continue }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    try {
        $url = 'https://ipwho.is/' + $ip + '?lang=zh-CN&fields=success,country,region,city,connection.isp'
        $r = Invoke-RestMethod -Uri $url -TimeoutSec 10 -ErrorAction Stop
        if ($r -and $r.success) {
            $geo = ("{0} {1} {2}" -f $r.country, $r.region, $r.city).Trim()
            $cache[$ip] = @{ status = 'ok'; geo = $geo; isp = [string]$r.connection.isp; country = [string]$r.country; at = $now }
        } else {
            $cache[$ip] = @{ status = 'failed'; retryAt = $now + 300; at = $now }
        }
    } catch {
        $cache[$ip] = @{ status = 'failed'; retryAt = $now + 30; at = $now }
        Start-Sleep -Milliseconds 500
    }
}
'@
$geoRunspace = [runspacefactory]::CreateRunspace()
$geoRunspace.Open()
$geoPs = [powershell]::Create()
$geoPs.Runspace = $geoRunspace
[void]$geoPs.AddScript($geoWorker).AddArgument($GeoCache).AddArgument($GeoQueue)
$geoHandle = $geoPs.BeginInvoke()

# ---- background traffic-rate worker (perf counters queried off the request path) ----
$rateWorker = @'
param($cache)
while ($true) {
    try {
        $perf = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop
        $new = @{}
        foreach ($p in $perf) {
            $bn = ($p.Name -replace '#\d+$', '')
            if (-not $new.ContainsKey($bn)) { $new[$bn] = @{ up = [long]0; down = [long]0; total = [long]0 } }
            $a = $new[$bn]
            $a.up += [long]$p.IOWriteBytesPersec
            $a.down += [long]$p.IOReadBytesPersec
            $a.total += [long]$p.IODataBytesPersec
        }
        # 逐个键更新（不整体 Clear），避免读线程在清空瞬间取不到值
        foreach ($k in @($cache.Keys)) { if (-not $new.ContainsKey($k)) { $cache.Remove($k) } }
        foreach ($k in $new.Keys) { $cache[$k] = $new[$k] }
    } catch { }
    Start-Sleep -Seconds 2
}
'@
$rateRunspace = [runspacefactory]::CreateRunspace()
$rateRunspace.Open()
$ratePs = [powershell]::Create()
$ratePs.Runspace = $rateRunspace
[void]$ratePs.AddScript($rateWorker).AddArgument($RateCache)
$rateHandle = $ratePs.BeginInvoke()

# ---- background DNS cache worker (approximate SNI: domain -> IP, off request path) ----
$dnsWorker = @'
param($ipMap, $recent)
$prev = @{}
$init = $false
while ($true) {
    try { $entries = @(Get-DnsClientCache -ErrorAction Stop) } catch { Start-Sleep -Milliseconds 1500; continue }
    $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $newPrev = @{}
    foreach ($e in $entries) {
        $t = 0
        try { $t = [int]$e.Type } catch { continue }
        if ($t -ne 1 -and $t -ne 28) { continue }
        $data = ([string]$e.Data).Trim()
        if (-not $data) { continue }
        if ($data -match '^(0\.0\.0\.0|127\.0\.0\.1|::)$') { continue }
        if ($data -notmatch '^[0-9a-fA-F:.]+$') { continue }
        $dom = ([string]$e.Name).Trim().TrimEnd('.').ToLowerInvariant()
        if (-not $dom) { continue }
        $key = "$dom|$data"
        $newPrev[$key] = $true
        $ipMap[$data] = @{ domain = $dom; at = $now }
        $isNew = $init -and (-not $prev.ContainsKey($key))
        $existing = $recent[$dom]
        if ($isNew -or $existing) {
            if (-not $existing) {
                $recent[$dom] = @{ first = $now; last = $now; ips = @($data) }
            } else {
                $existing['last'] = $now
                $ips = @($existing['ips'])
                if ($ips -notcontains $data) { $ips += $data; $existing['ips'] = $ips }
            }
        }
    }
    $init = $true
    $prev = $newPrev
    foreach ($k in @($recent.Keys)) { if (($now - $recent[$k]['last']) -gt 900) { $recent.Remove($k) } }
    foreach ($k in @($ipMap.Keys)) { if (($now - $ipMap[$k]['at']) -gt 1800) { $ipMap.Remove($k) } }
    Start-Sleep -Seconds 2
}
'@
$dnsRunspace = [runspacefactory]::CreateRunspace()
$dnsRunspace.Open()
$dnsPs = [powershell]::Create()
$dnsPs.Runspace = $dnsRunspace
[void]$dnsPs.AddScript($dnsWorker).AddArgument($DnsIpMap).AddArgument($DnsRecent)
$dnsHandle = $dnsPs.BeginInvoke()

function Get-ListenSnapshot {
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($null -ne $ListenCache -and ($nowMs - $script:ListenCacheAt) -lt 20000) { return $ListenCache }
    $snap = @()
    try { $snap = @(Get-NetTCPConnection -State Listen -ErrorAction Stop) } catch { $snap = @() }
    $script:ListenCache = $snap
    $script:ListenCacheAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    return $snap
}

function Get-AdapterInfoSnapshot {
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($null -ne $AdapterCache -and ($nowMs - $script:AdapterCacheAt) -lt 60000) { return $AdapterCache }
    $adapters = New-Object System.Collections.Generic.List[object]
    $upIdx = @{}
    $vpnRx = '(?i)(wireguard|wintun|tap-windows|tap adapter|openvpn|tailscale|zerotier|clash|mihomo|sing-box|singbox|v2ray|softether|anyconnect|fortinet|fortissl|globalprotect|pulse secure|sangfor|easyconnect|sstp|l2tp|pptp|ikev2|ipsec|vpn|tunnel|utun|ppp)'
    foreach ($a in @(Get-NetAdapter -ErrorAction SilentlyContinue)) {
        $text = "$($a.Name) $($a.InterfaceDescription)"
        $hit = ($text -match $vpnRx) -and ($text -notmatch '(?i)(teredo|isatap|6to4|pseudo-interface|kernel debug)')
        $it = 0
        try { $it = [int]$a.InterfaceType } catch {}
        $adapters.Add([ordered]@{ name = [string]$a.Name; desc = [string]$a.InterfaceDescription; ifType = $it; status = [string]$a.Status; suspicious = [bool]$hit })
        if ([string]$a.Status -eq 'Up') { $upIdx[[int]$a.ifIndex] = [string]$a.Name }
    }
    $script:AdapterCache = @{ adapters = $adapters; upIdx = $upIdx }
    $script:AdapterCacheAt = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    return $script:AdapterCache
}

# ---- data builders --------------------------------------------------------
function Get-ConnectionsJson {
    $conns = Get-ConnSnapshot
    $out = New-Object System.Collections.Generic.List[object]
    $seen = @{}

    foreach ($c in $conns) {
        $rip = Normalize-IP ([string]$c.RemoteAddress)
        if (-not $rip -or $rip -eq '0.0.0.0' -or $rip -eq '::') { continue }
        $procId = [int]$c.OwningProcess
        $port = [int]$c.RemotePort
        $key = "$rip|$port|$procId"
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true

        $pi = Get-ProcInfo $procId
        $proxyFlag = Get-ProxyFlag $pi $rip $port
        $private = Is-Private $rip
        $geo = $null; $isp = $null; $gst = $null
        $domain = $null; $doh = $false
        if (-not $private) {
            $e = Get-GeoEntry $rip
            $gst = $e.status
            if ($e.status -eq 'ok') { $geo = $e.geo; $isp = $e.isp }
            $domain = Get-DomainForIp $rip
            $doh = ($port -eq 853) -or (($port -eq 443) -and ($DohIps.ContainsKey($rip) -or ($domain -and $DohDomains.ContainsKey($domain))))
        }
        $out.Add([ordered]@{
            process   = $pi.name
            desc      = $pi.desc
            pid       = $procId
            remote    = $rip
            port      = $port
            state     = [string]$c.State
            proxyFlag = $proxyFlag
            isPrivate = $private
            geo       = $geo
            isp       = $isp
            geoStatus = $gst
            domain    = $domain
            doh       = [bool]$doh
        })
    }
    return ConvertTo-Json -InputObject @{ connections = $out } -Depth 4 -Compress
}

function Get-ProcessAggregates {
    $conns = Get-ConnSnapshot
    $seen = @{}
    $byPid = @{}

    foreach ($c in $conns) {
        $rip = Normalize-IP ([string]$c.RemoteAddress)
        if (-not $rip -or $rip -eq '0.0.0.0' -or $rip -eq '::') { continue }
        $procId = [int]$c.OwningProcess
        $port = [int]$c.RemotePort
        $key = "$rip|$port|$procId"
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true

        $pi = Get-ProcInfo $procId
        if (-not $byPid.ContainsKey($procId)) { $byPid[$procId] = @{ conns = 0; foreign = 0; proxy = 0 } }
        $a = $byPid[$procId]
        $a.conns++
        $flag = Get-ProxyFlag $pi $rip $port
        if ($flag -eq 1) { $a.proxy = 1 }
        elseif ($flag -eq 2 -and $a.proxy -eq 0) { $a.proxy = 2 }
        if (-not (Is-Private $rip)) {
            $e = Get-GeoEntry $rip
            if ($e.status -eq 'ok' -and -not ($e.geo -match '^中国')) { $a.foreign++ }
        }
    }

    # merge per-pid stats by process name
    $byName = @{}
    foreach ($procId in @($byPid.Keys)) {
        $a = $byPid[$procId]
        $pi = Get-ProcInfo $procId
        $nm = if ($pi.name) { $pi.name } else { "pid$procId" }
        if (-not $byName.ContainsKey($nm)) {
            $byName[$nm] = @{ desc = $pi.desc; pid = $procId; conns = 0; foreign = 0; proxy = 0; rate = 0 }
        }
        $m = $byName[$nm]
        $m.conns += $a.conns
        $m.foreign += $a.foreign
        if ($a.proxy -eq 1) { $m.proxy = 1 } elseif ($a.proxy -eq 2 -and $m.proxy -eq 0) { $m.proxy = 2 }
        if (-not $m.desc -and $pi.desc) { $m.desc = $pi.desc }
    }

    $out = New-Object System.Collections.Generic.List[object]
    foreach ($nm in @($byName.Keys)) {
        $m = $byName[$nm]
        $rate = 0
        if ($RateCache.ContainsKey($nm)) {
            $rv = $RateCache[$nm]
            if ($rv -is [hashtable]) { $rate = [long]$rv.total } else { $rate = [long]$rv }
        }
        if ($m.conns -eq 0 -and $rate -eq 0) { continue }
        $out.Add([ordered]@{
            pid = $m.pid; name = $nm; desc = $m.desc
            conns = $m.conns; foreign = $m.foreign; proxy = $m.proxy; rate = $rate
        })
    }
    return ConvertTo-Json -InputObject @{ processes = $out } -Depth 4 -Compress
}

# 悬浮小窗专用精简数据：每个程序取 上/下行速率(近似) + 最多 2 个连接(WAN 优先) + 归属简写
function Get-WidgetJson {
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($script:WidgetCacheJson -and ($nowMs - $script:WidgetCacheAt) -lt 400) { return $script:WidgetCacheJson }
    $script:WidgetCacheAt = $nowMs
    $conns = Get-ConnSnapshot
    $seen = @{}
    $byName = @{}

    foreach ($c in $conns) {
        $rip = Normalize-IP ([string]$c.RemoteAddress)
        if (-not $rip -or $rip -eq '0.0.0.0' -or $rip -eq '::') { continue }
        $procId = [int]$c.OwningProcess
        $port = [int]$c.RemotePort
        $key = "$rip|$port|$procId"
        if ($seen.ContainsKey($key)) { continue }
        $seen[$key] = $true

        $pi = Get-ProcInfo $procId
        $nm = if ($pi.name) { [string]$pi.name } else { "pid$procId" }
        if (-not $byName.ContainsKey($nm)) {
            $byName[$nm] = @{ name = $nm; desc = [string]$pi.desc; pid = $procId; proxy = 0; conns = 0; eps = @{} }
        }
        $m = $byName[$nm]
        $m.conns++
        if (-not $m.desc -and $pi.desc) { $m.desc = [string]$pi.desc }
        $flag = Get-ProxyFlag $pi $rip $port
        if ($flag -eq 1) { $m.proxy = 1 } elseif ($flag -eq 2 -and $m.proxy -eq 0) { $m.proxy = 2 }
        if (-not $m.eps.ContainsKey($rip)) {
            $cls = 'loop'; $short = ''
            if ($rip -match '^(127\.|::1$)') { $cls = 'loop' }
            elseif (Is-Private $rip) { $cls = 'lan' }
            else {
                $e = Get-GeoEntry $rip
                if ($e.status -eq 'ok') {
                    $geo = [string]$e.geo
                    $cls = if ($geo -match '^中国') { 'cn' } else { 'fn' }
                    $parts = @($geo -split '\s+' | Where-Object { $_ })
                    if ($parts.Count -ge 2) { $short = $parts[0] + ' ' + $parts[$parts.Count - 1] }
                    elseif ($parts.Count -eq 1) { $short = $parts[0] }
                    if (-not $short) { $short = $geo }
                } else { $cls = 'pending' }
            }
            $m.eps[$rip] = @{ ip = $rip; port = $port; geo = $short; cls = $cls }
        }
    }

    $items = New-Object System.Collections.Generic.List[object]
    foreach ($nm in @($byName.Keys)) {
        $m = $byName[$nm]
        $up = [long]0; $down = [long]0; $total = [long]0
        if ($RateCache.ContainsKey($nm)) {
            $rv = $RateCache[$nm]
            if ($rv -is [hashtable]) { $up = [long]$rv.up; $down = [long]$rv.down; $total = [long]$rv.total }
            else { $total = [long]$rv }
        }
        $epsSorted = @($m.eps.Values | Sort-Object @{ Expression = { switch ($_.cls) { 'fn' { 0 } 'cn' { 1 } 'pending' { 2 } 'lan' { 3 } 'loop' { 4 } default { 5 } } } }, port)
        $show = @($epsSorted | Select-Object -First 2)
        $more = [Math]::Max(0, $epsSorted.Count - $show.Count)
        $epsOut = New-Object System.Collections.Generic.List[object]
        foreach ($ep in $show) { $epsOut.Add([ordered]@{ ip = $ep.ip; port = $ep.port; geo = $ep.geo; cls = $ep.cls }) }
        $items.Add([pscustomobject][ordered]@{
            name = $m.name; desc = $m.desc; pid = $m.pid; up = $up; down = $down; rate = $total
            conns = $m.conns; proxy = $m.proxy; more = $more; eps = $epsOut
        })
    }
    $sorted = @($items | Sort-Object @{ Expression = { $_.rate }; Descending = $true }, @{ Expression = { $_.conns }; Descending = $true } | Select-Object -First 8)
    $json = ConvertTo-Json -InputObject @{ at = $nowMs; items = $sorted } -Depth 5 -Compress
    $script:WidgetCacheJson = $json
    return $json
}

function Get-DomainForIp([string]$ip) {
    $d = $DnsIpMap[$ip]
    if ($d) {
        $now = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        if (($now - $d.at) -lt 1800) { return $d.domain }
    }
    return $null
}

function Mask-ProxyValue([string]$v) {
    if (-not $v) { return '' }
    return ($v -replace '(?i)(//[^/:@]+):[^@/]*@', '$1:***@')
}

function Get-EnvironmentJson {
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    if ($EnvCacheJson -and ($nowMs - $EnvCacheAt) -lt 5000) { return $EnvCacheJson }
    $script:EnvCacheAt = $nowMs

    # --- WinINET (system) proxy ---
    $winEnabled = $false; $winServer = ''; $winOverride = ''; $pacUrl = ''
    $is = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction SilentlyContinue
    if ($is) {
        try { $winEnabled = ([int]$is.ProxyEnable -eq 1) } catch {}
        if ($is.ProxyServer) { $winServer = [string]$is.ProxyServer }
        if ($is.ProxyOverride) { $winOverride = [string]$is.ProxyOverride }
        if ($is.AutoConfigURL) { $pacUrl = [string]$is.AutoConfigURL }
    }

    # --- WinHTTP proxy (binary blob; extract printable strings) ---
    $winhttpText = '直接连接（未配置代理）'
    $connReg = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Internet Settings\Connections' -ErrorAction SilentlyContinue
    if ($connReg -and $connReg.WinHttpSettings) {
        $bytes = [byte[]]$connReg.WinHttpSettings
        $chars = foreach ($b in $bytes) { if ($b -ge 32 -and $b -lt 127) { [char]$b } else { "`0" } }
        $parts = @((-join $chars) -split "`0+" | Where-Object { $_.Length -ge 4 })
        if ($parts.Count -gt 0) {
            $joined = ($parts -join ' ; ')
            if ($joined -match '(?i)^direct$') { $winhttpText = '直接连接（DIRECT）' } else { $winhttpText = $joined }
        }
    }

    # --- environment variables (process + persistent user/machine) ---
    $envList = New-Object System.Collections.Generic.List[object]
    foreach ($e in [Environment]::GetEnvironmentVariables().GetEnumerator()) {
        if ([string]$e.Key -match '(?i)proxy' -and $e.Value) {
            $envList.Add([ordered]@{ source = '当前进程'; name = [string]$e.Key; value = (Mask-ProxyValue ([string]$e.Value)) })
        }
    }
    foreach ($def in @(@{ label = '用户环境变量'; path = 'HKCU:\Environment' }, @{ label = '系统环境变量'; path = 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' })) {
        $item = Get-ItemProperty $def.path -ErrorAction SilentlyContinue
        if ($item) {
            foreach ($prop in $item.PSObject.Properties) {
                if ($prop.Name -match '(?i)proxy' -and $prop.Value) {
                    $envList.Add([ordered]@{ source = $def.label; name = $prop.Name; value = (Mask-ProxyValue ([string]$prop.Value)) })
                }
            }
        }
    }

    # --- browser proxies: Chrome/Edge policies, Firefox prefs ---
    $policies = New-Object System.Collections.Generic.List[object]
    foreach ($bp in @(
        @{ browser = 'Chrome'; roots = @('HKLM:\SOFTWARE\Policies\Google\Chrome', 'HKCU:\SOFTWARE\Policies\Google\Chrome') },
        @{ browser = 'Edge'; roots = @('HKLM:\SOFTWARE\Policies\Microsoft\Edge', 'HKCU:\SOFTWARE\Policies\Microsoft\Edge') }
    )) {
        foreach ($root in $bp.roots) {
            if (-not (Test-Path $root)) { continue }
            $v = Get-ItemProperty $root -ErrorAction SilentlyContinue
            if ($v -and ($v.ProxyMode -or $v.ProxyServer -or $v.ProxyPacUrl)) {
                $policies.Add([ordered]@{
                    browser = $bp.browser; scope = $root.Substring(0, 4)
                    proxyMode = [string]$v.ProxyMode; proxyServer = [string]$v.ProxyServer; pacUrl = [string]$v.ProxyPacUrl
                })
            }
        }
    }

    $ffList = New-Object System.Collections.Generic.List[object]
    $ffDir = Join-Path $env:APPDATA 'Mozilla\Firefox\Profiles'
    if (Test-Path $ffDir) {
        foreach ($prof in @(Get-ChildItem $ffDir -Directory -ErrorAction SilentlyContinue)) {
            $pf = Join-Path $prof.FullName 'prefs.js'
            if (-not (Test-Path $pf)) { continue }
            $prefs = @{ type = ''; http = ''; ssl = ''; socks = ''; pacUrl = '' }
            foreach ($ln in (Get-Content $pf -ErrorAction SilentlyContinue)) {
                if ($ln -match 'user_pref\("network\.proxy\.type",\s*(\d+)\)') { $prefs.type = $Matches[1] }
                elseif ($ln -match 'user_pref\("network\.proxy\.http",\s*"([^"]*)"\)') { $prefs.http = $Matches[1] }
                elseif ($ln -match 'user_pref\("network\.proxy\.ssl",\s*"([^"]*)"\)') { $prefs.ssl = $Matches[1] }
                elseif ($ln -match 'user_pref\("network\.proxy\.socks",\s*"([^"]*)"\)') { $prefs.socks = $Matches[1] }
                elseif ($ln -match 'user_pref\("network\.proxy\.autoconfig_url",\s*"([^"]*)"\)') { $prefs.pacUrl = $Matches[1] }
            }
            $configured = ($prefs.type -and $prefs.type -notin @('0', '5')) -or $prefs.http -or $prefs.ssl -or $prefs.socks -or $prefs.pacUrl
            if ($configured) {
                $ffList.Add([ordered]@{ profile = $prof.Name; type = $prefs.type; http = $prefs.http; ssl = $prefs.ssl; socks = $prefs.socks; pacUrl = $prefs.pacUrl })
            }
        }
    }

    # --- listening ports (all, plus proxy-port matches) ---
    $allListen = @{}
    $proxyListen = New-Object System.Collections.Generic.List[object]
    $seenListenPort = @{}
    $ls = Get-ListenSnapshot
    foreach ($l in $ls) {
        $lp = [int]$l.LocalPort
        if ($lp -le 0) { continue }
        if (-not $allListen.ContainsKey($lp)) {
            $pi = Get-ProcInfo ([int]$l.OwningProcess)
            $allListen[$lp] = @{ pid = [int]$l.OwningProcess; name = $pi.name; desc = $pi.desc }
        }
        if (($ProxyLocalPorts -contains $lp) -and (-not $seenListenPort.ContainsKey($lp))) {
            $seenListenPort[$lp] = $true
            $lo = $allListen[$lp]
            $proxyListen.Add([ordered]@{ port = $lp; address = [string]$l.LocalAddress; pid = $lo.pid; process = $lo.name; desc = $lo.desc })
        }
    }

    # --- running proxy-like processes (only fetch Description for matched ones) ---
    $runProxies = New-Object System.Collections.Generic.List[object]
    $seenProc = @{}
    foreach ($pr in @(Get-Process -ErrorAction SilentlyContinue)) {
        if ($pr.Name -match $ProxyNameRegex) {
            if (-not $seenProc.ContainsKey($pr.Id)) {
                $seenProc[$pr.Id] = $true
                $pdesc = ''
                try { $pdesc = [string]$pr.Description } catch {}
                $runProxies.Add([ordered]@{ pid = $pr.Id; name = $pr.Name; desc = $pdesc })
            }
        }
    }

    # --- adapters / VPN virtual NICs (cached snapshot) ---
    $adSnapshot = Get-AdapterInfoSnapshot
    $adaptersOut = $adSnapshot.adapters
    $upIdx = $adSnapshot.upIdx

    # --- DNS servers on active adapters ---
    $dnsOut = New-Object System.Collections.Generic.List[object]
    $loopbackDns = $false
    $dnsAll = @()
    try { $dnsAll = @(Get-DnsClientServerAddress -ErrorAction SilentlyContinue) } catch { $dnsAll = @() }
    foreach ($d in $dnsAll) {
        $srv = @($d.ServerAddresses)
        if ($srv.Count -eq 0) { continue }
        if (-not $upIdx.ContainsKey([int]$d.InterfaceIndex)) { continue }
        foreach ($s in $srv) {
            if ($s -eq '127.0.0.1' -or $s -eq '::1' -or $s -eq '127.0.0.53') { $loopbackDns = $true }
        }
        $dnsOut.Add([ordered]@{ iface = $upIdx[[int]$d.InterfaceIndex]; family = [int]$d.AddressFamily; servers = @($srv) })
    }

    # --- hosts file ---
    $hostsPath = Join-Path $env:SystemRoot 'System32\drivers\etc\hosts'
    $hostsOut = [ordered]@{ path = $hostsPath; exists = $false; lastWrite = ''; active = 0; customCount = 0; custom = @() }
    if (Test-Path -LiteralPath $hostsPath) {
        $hostsOut['exists'] = $true
        try { $hostsOut['lastWrite'] = (Get-Item -LiteralPath $hostsPath).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss') } catch {}
        $custom = New-Object System.Collections.Generic.List[string]
        $activeCount = 0
        foreach ($ln in (Get-Content -LiteralPath $hostsPath -ErrorAction SilentlyContinue)) {
            $body = ($ln -split '#')[0].Trim()
            if (-not $body) { continue }
            $activeCount++
            $parts = $body -split '\s+'
            if ($parts.Count -ge 2) {
                $hostName = $parts[1]
                $isLocal = (($parts[0] -eq '127.0.0.1' -or $parts[0] -eq '::1') -and $hostName -match '^(?i)localhost(\.localdomain)?$')
                if (-not $isLocal) { $custom.Add($body) }
            }
        }
        $hostsOut['active'] = $activeCount
        $hostsOut['customCount'] = $custom.Count
        $hostsOut['custom'] = @($custom | Select-Object -First 40)
    }

    # --- recent DNS resolutions ---
    $recentRaw = @()
    foreach ($dom in @($DnsRecent.Keys)) {
        $r = $DnsRecent[$dom]
        if (-not $r) { continue }
        $recentRaw += [pscustomobject]@{ domain = $dom; first = [long]$r['first']; last = [long]$r['last']; ips = @($r['ips']) }
    }
    $recentSorted = @($recentRaw | Sort-Object last -Descending | Select-Object -First 40)

    # --- DoH / DoT traffic hints from current connections ---
    $dohHits = New-Object System.Collections.Generic.List[string]
    $seenDoh = @{}
    foreach ($c in (Get-ConnSnapshot)) {
        $rip = Normalize-IP ([string]$c.RemoteAddress)
        if (-not $rip) { continue }
        $port2 = [int]$c.RemotePort
        $dom2 = $null
        if (-not (Is-Private $rip)) { $d0 = $DnsIpMap[$rip]; if ($d0) { $dom2 = $d0.domain } }
        $isDoh = ($port2 -eq 853) -or ($port2 -eq 443 -and (($DohIps.ContainsKey($rip)) -or ($dom2 -and $DohDomains.ContainsKey($dom2))))
        if ($isDoh) {
            $k = "$rip|$port2"
            if (-not $seenDoh.ContainsKey($k)) { $seenDoh[$k] = $true; $dohHits.Add("$rip`:$port2") }
        }
    }

    # --- findings ---
    $findings = New-Object System.Collections.Generic.List[object]
    if ($proxyListen.Count -gt 0) {
        $d = ($proxyListen | ForEach-Object { "$($_.port)（$($_.process) PID $($_.pid)）" }) -join '、'
        $findings.Add([ordered]@{ level = 'warn'; title = '发现本地代理端口正在监听'; detail = "疑似代理端口：$d。其他程序的流量可能正通过它们转发。" })
    }
    if ($runProxies.Count -gt 0) {
        $d = ($runProxies | ForEach-Object { "$($_.name) (PID $($_.pid))" }) -join '、'
        $findings.Add([ordered]@{ level = 'warn'; title = '发现代理/VPN 客户端进程正在运行'; detail = $d })
    }
    if ($winEnabled) {
        $owner = ''
        if ($winServer -match ':(\d{1,5})') {
            $p1 = [int]$Matches[1]
            if ($allListen.ContainsKey($p1)) { $lo = $allListen[$p1]; $owner = "，该端口监听进程：$($lo.name) (PID $($lo.pid))" }
            else { $owner = '，当前没有进程监听该端口' }
        }
        $findings.Add([ordered]@{ level = 'warn'; title = 'Windows 系统代理已开启'; detail = "代理指向：$winServer$owner" })
    } elseif ($winServer) {
        $owner = ''
        if ($winServer -match ':(\d{1,5})') {
            $p1 = [int]$Matches[1]
            if ($allListen.ContainsKey($p1)) { $lo = $allListen[$p1]; $owner = "，该端口正被 $($lo.name) (PID $($lo.pid)) 监听" }
        }
        $findings.Add([ordered]@{ level = 'info'; title = '系统代理已关闭，但残留配置指向代理地址'; detail = "$winServer$owner（常用于 Clash 等代理软件退出后未清理）" })
    }
    if ($pacUrl) {
        $findings.Add([ordered]@{ level = 'warn'; title = '系统自动代理脚本 (PAC) 已配置'; detail = $pacUrl })
    }
    if ($envList.Count -gt 0) {
        $d = ($envList | ForEach-Object { "[$($_.source)] $($_.name)=$($_.value)" }) -join '；'
        $findings.Add([ordered]@{ level = 'info'; title = '发现代理相关环境变量'; detail = $d })
    }
    if ($policies.Count -gt 0) {
        $d = ($policies | ForEach-Object { "$($_.browser)($($_.scope)): mode=$($_.proxyMode) server=$($_.proxyServer) pac=$($_.pacUrl)" }) -join '；'
        $findings.Add([ordered]@{ level = 'warn'; title = '浏览器代理组策略已配置'; detail = $d })
    }
    if ($ffList.Count -gt 0) {
        $d = ($ffList | ForEach-Object { "type=$($_.type) http=$($_.http) ssl=$($_.ssl) socks=$($_.socks) pac=$($_.pacUrl)" }) -join '；'
        $findings.Add([ordered]@{ level = 'warn'; title = 'Firefox 配置了自定义代理'; detail = $d })
    }
    $upVpn = @($adaptersOut | Where-Object { $_.suspicious -and $_.status -eq 'Up' })
    $anyVpn = @($adaptersOut | Where-Object { $_.suspicious })
    if ($upVpn.Count -gt 0) {
        $d = ($upVpn | ForEach-Object { "$($_.name)（$($_.desc)）" }) -join '、'
        $findings.Add([ordered]@{ level = 'warn'; title = '发现已连接的 VPN / 虚拟网卡'; detail = $d })
    } elseif ($anyVpn.Count -gt 0) {
        $d = ($anyVpn | ForEach-Object { "$($_.name)（$($_.desc)，状态 $($_.status)）" }) -join '、'
        $findings.Add([ordered]@{ level = 'info'; title = '存在 VPN / 虚拟网卡（当前未连接）'; detail = $d })
    }
    if ($hostsOut['customCount'] -gt 0) {
        $findings.Add([ordered]@{ level = 'info'; title = "hosts 文件含 $($hostsOut['customCount']) 条自定义映射"; detail = '常见于屏蔽更新/去广告/破解，也可能被恶意软件利用；明细见下方。' })
    }
    if ($loopbackDns) {
        $findings.Add([ordered]@{ level = 'warn'; title = 'DNS 服务器指向本机回环地址'; detail = '可能存在 DNS 代理 / 防污染 / 分流工具（如 Clash、SmartDNS、dnscrypt）。' })
    }
    if ($dohHits.Count -gt 0) {
        $findings.Add([ordered]@{ level = 'info'; title = '发现加密 DNS（DoH/DoT）连接迹象'; detail = ($dohHits -join '、') })
    }
    if (-not ($findings | Where-Object { $_.level -eq 'warn' })) {
        $findings.Add([ordered]@{ level = 'ok'; title = '未发现活跃的系统代理、本地代理端口监听或 VPN 虚拟网卡'; detail = '以下明细仍可能包含残留配置或环境变量，供参考。' })
    }

    $envObj = [ordered]@{
        scannedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
        systemProxy = [ordered]@{
            wininetEnabled  = $winEnabled
            wininetServer   = $winServer
            wininetOverride = $winOverride
            pacUrl          = $pacUrl
            winhttp         = $winhttpText
            env             = $envList
            browserPolicies = $policies
            firefox         = $ffList
            proxyListeners  = $proxyListen
            runningProxies  = $runProxies
        }
        adapters   = $adaptersOut
        dns        = [ordered]@{ servers = $dnsOut; loopback = $loopbackDns }
        hosts      = $hostsOut
        recentDns  = $recentSorted
        dohHits    = $dohHits
        findings   = $findings
    }
    $json = ConvertTo-Json -InputObject $envObj -Depth 6 -Compress
    $script:EnvCacheJson = $json
    return $json
}

# ---- HTTP layer -----------------------------------------------------------
$enc = [System.Text.Encoding]::UTF8

function Send-Response($stream, [int]$code, [string]$reason, [string]$ctype, [byte[]]$body, [bool]$headOnly = $false) {
    if ($null -eq $body) { $body = [byte[]]@() }
    $head = "HTTP/1.1 $code $reason`r`n" +
            "Content-Type: $ctype`r`n" +
            "Content-Length: $($body.Length)`r`n" +
            "Connection: close`r`n" +
            "Cache-Control: no-store`r`n" +
            "X-Content-Type-Options: nosniff`r`n" +
            "X-Frame-Options: DENY`r`n" +
            "Referrer-Policy: no-referrer`r`n" +
            "Content-Security-Policy: default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; connect-src 'self'; base-uri 'none'; frame-ancestors 'none'; form-action 'none'`r`n`r`n"
    $hb = $enc.GetBytes($head)
    $stream.Write($hb, 0, $hb.Length)
    if (-not $headOnly -and $body.Length -gt 0) { $stream.Write($body, 0, $body.Length) }
    $stream.Flush()
}

function Send-Json($stream, [int]$code, [string]$reason, [string]$json, [bool]$headOnly = $false) {
    Send-Response $stream $code $reason 'application/json; charset=utf-8' ($enc.GetBytes($json)) $headOnly
}

function Test-AllowedHost([string]$h) {
    if (-not $h) { return $false }
    $h = $h.Trim().ToLowerInvariant()
    if ($h -notmatch '^(127\.0\.0\.1|localhost|\[::1\])(?::(\d+))?$') { return $false }
    if ($Matches[2] -and [int]$Matches[2] -ne $Port) { return $false }
    return $true
}

function Test-AllowedOrigin([string]$o) {
    if (-not $o) { return $true }
    $o = $o.Trim().ToLowerInvariant()
    return ($o -match ('^http://(127\.0\.0\.1|localhost|\[::1\]):' + $Port + '$'))
}

function Handle-Request($stream, [string]$head) {
    $lines = $head -split "`r`n"
    if ($lines.Count -eq 0 -or -not $lines[0]) { Send-Json $stream 400 'Bad Request' '{"error":"bad request"}'; return }
    $parts = $lines[0].Trim() -split ' '
    if ($parts.Count -lt 2) { Send-Json $stream 400 'Bad Request' '{"error":"bad request"}'; return }
    $method = $parts[0].ToUpperInvariant()
    $target = $parts[1]

    $headers = @{}
    for ($i = 1; $i -lt $lines.Count; $i++) {
        $ln = $lines[$i]
        if (-not $ln) { break }
        $idx = $ln.IndexOf(':')
        if ($idx -gt 0) {
            $hn = $ln.Substring(0, $idx).Trim().ToLowerInvariant()
            $headers[$hn] = $ln.Substring($idx + 1).Trim()
        }
    }

    # security: reject DNS-rebinding / cross-site requests
    $hostH = if ($headers.ContainsKey('host')) { $headers['host'] } else { '' }
    if (-not (Test-AllowedHost $hostH)) { Send-Json $stream 403 'Forbidden' '{"error":"forbidden host"}'; return }
    if ($headers.ContainsKey('origin') -and -not (Test-AllowedOrigin $headers['origin'])) {
        Send-Json $stream 403 'Forbidden' '{"error":"forbidden origin"}'; return
    }
    if ($headers.ContainsKey('sec-fetch-site')) {
        $sfs = $headers['sec-fetch-site'].ToLowerInvariant()
        if ($sfs -ne 'same-origin' -and $sfs -ne 'none') { Send-Json $stream 403 'Forbidden' '{"error":"cross-site blocked"}'; return }
    }

    $script:LastReqMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $q = $target.IndexOf('?')
    $path = if ($q -ge 0) { $target.Substring(0, $q) } else { $target }

    $isShutdown = $false
    if ($method -eq 'POST') {
        # 仅允许带自定义头的同源 POST（/api/shutdown 退出监控；/api/widget/open 打开悬浮小窗）
        $act = if ($headers.ContainsKey('x-netwatch-action')) { $headers['x-netwatch-action'] } else { '' }
        if ($path -eq '/api/shutdown' -and $act -eq 'shutdown') {
            $isShutdown = $true
        } elseif ($path -eq '/api/widget/open' -and $act -eq 'widget') {
            Send-Json $stream 200 'OK' '{"ok":true}' $false
            $wp = Join-Path $Root 'widget.ps1'
            if (Test-Path -LiteralPath $wp -PathType Leaf) {
                try {
                    $wArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$wp`"", '-Port', "$Port")
                    Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList $wArgs -ErrorAction SilentlyContinue
                } catch {}
            }
            return
        } else {
            Send-Json $stream 405 'Method Not Allowed' '{"error":"method not allowed"}'; return
        }
    } elseif ($method -ne 'GET' -and $method -ne 'HEAD') {
        Send-Json $stream 405 'Method Not Allowed' '{"error":"method not allowed"}'; return
    }
    $isHead = ($method -eq 'HEAD')

    if ($isShutdown) {
        Send-Json $stream 200 'OK' '{"ok":true}' $false
        $script:ShutdownRequested = $true
    } elseif ($path -eq '/' -or $path -eq '/index.html') {
        $file = Join-Path $Root 'dashboard.html'
        if (Test-Path -LiteralPath $file -PathType Leaf) {
            $html = [System.IO.File]::ReadAllText($file, $enc)
            Send-Response $stream 200 'OK' 'text/html; charset=utf-8' ($enc.GetBytes($html)) $isHead
        } else {
            Send-Json $stream 404 'Not Found' '{"error":"dashboard.html missing"}' $isHead
        }
    } elseif ($path -eq '/api/connections') {
        Send-Json $stream 200 'OK' (Get-ConnectionsJson) $isHead
    } elseif ($path -eq '/api/processes') {
        Send-Json $stream 200 'OK' (Get-ProcessAggregates) $isHead
    } elseif ($path -eq '/api/widget') {
        Send-Json $stream 200 'OK' (Get-WidgetJson) $isHead
    } elseif ($path -eq '/api/environment') {
        Send-Json $stream 200 'OK' (Get-EnvironmentJson) $isHead
    } elseif ($path -match '^/icon/(\d{1,7})$') {
        $pi = Get-ProcInfo ([int]$Matches[1])
        if ($pi.path) {
            $bytes = Get-IconPng $pi.path
            if ($bytes) { Send-Response $stream 200 'OK' 'image/png' $bytes $isHead }
            else { Send-Json $stream 404 'Not Found' '{"error":"no icon"}' $isHead }
        } else {
            Send-Json $stream 404 'Not Found' '{"error":"no path"}' $isHead
        }
    } elseif ($path -eq '/favicon.ico') {
        Send-Response $stream 204 'No Content' 'image/x-icon' ([byte[]]@()) $isHead
    } else {
        Send-Json $stream 404 'Not Found' '{"error":"not found"}' $isHead
    }
}

# ---- server loop (non-blocking, idle connections never stall others) ------
$listener = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, $Port)
try { $listener.Start(32) } catch {
    Write-Host "Port $Port is already in use - NetWatch may already be running at http://127.0.0.1:$Port"
    exit 1
}
Write-Host "NetWatch running at http://127.0.0.1:$Port"
if (-not $NoBrowser) {
    try { Start-Process "http://127.0.0.1:$Port" } catch {}
}

$script:ShutdownRequested = $false
$script:LastReqMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$idleExitMs = 1800000   # 30 分钟无任何请求自动退出（防止隐藏进程长期驻留）

$clients = New-Object System.Collections.ArrayList
$lastPrune = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$reqTtlMs = 2000
$maxClients = 32
$maxHeaderBytes = 16384

try {
    while (-not $script:ShutdownRequested) {
        $didWork = $false
        $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()

        # accept pending connections without blocking
        try {
            while ($listener.Pending()) {
                $c = $listener.AcceptTcpClient()
                $c.NoDelay = $true
                $c.SendTimeout = 3000
                $c.ReceiveTimeout = 2000
                if ($clients.Count -ge $maxClients) { try { $c.Close() } catch {}; continue }
                [void]$clients.Add(@{
                    client = $c
                    stream = $c.GetStream()
                    sb     = New-Object System.Text.StringBuilder
                    buf    = New-Object byte[] 4096
                    start  = $nowMs
                    bytes  = 0
                })
                $didWork = $true
            }
        } catch { Write-Host "[warn] accept: $($_.Exception.Message)" }

        # service existing clients
        for ($i = $clients.Count - 1; $i -ge 0; $i--) {
            $st = $clients[$i]
            $stream = $st.stream
            $remove = $false
            try {
                while ($stream.DataAvailable) {
                    $n = $stream.Read($st.buf, 0, $st.buf.Length)
                    if ($n -le 0) { $remove = $true; break }
                    $st.bytes += $n
                    if ($st.bytes -gt $maxHeaderBytes) {
                        Send-Json $stream 431 'Request Header Fields Too Large' '{"error":"headers too large"}'
                        $remove = $true; break
                    }
                    [void]$st.sb.Append($enc.GetString($st.buf, 0, $n))
                    if ($st.sb.ToString().Contains("`r`n`r`n")) { break }
                }
                if (-not $remove -and $st.sb.ToString().Contains("`r`n`r`n")) {
                    try { Handle-Request $stream $st.sb.ToString() }
                    catch {
                        Write-Host "[error] request: $($_.Exception.Message)"
                        try { Send-Json $stream 500 'Internal Server Error' '{"error":"internal error"}' } catch {}
                    }
                    $remove = $true
                } elseif (-not $remove) {
                    if (($nowMs - $st.start) -gt $reqTtlMs) {
                        $remove = $true   # idle / slow client dropped; never blocks the loop
                    } elseif (-not $stream.DataAvailable -and $st.client.Client.Poll(0, [System.Net.Sockets.SelectMode]::SelectRead) -and $st.client.Client.Available -eq 0) {
                        $remove = $true   # peer closed
                    }
                }
            } catch { $remove = $true }
            if ($remove) {
                try { $st.client.Close() } catch {}
                $clients.RemoveAt($i)
                $didWork = $true
            }
        }

        # periodic cache pruning (keeps ProcCache/IconCache from growing forever)
        if (($nowMs - $lastPrune) -gt 60000) {
            $lastPrune = $nowMs
            foreach ($k in @($ProcCache.Keys)) {
                $e = $ProcCache[$k]
                if ($e -and ($nowMs - $e.at) -gt 120000) { $ProcCache.Remove($k) }
            }
            if ($IconCache.Count -gt 300) { $IconCache.Clear() }
        }

        if (($nowMs - $script:LastReqMs) -gt $idleExitMs) { break }   # idle auto-exit

        if (-not $didWork) { Start-Sleep -Milliseconds 10 }
    }
} finally {
    try { $listener.Stop() } catch {}
    try { $geoPs.Stop() } catch {}
    try { $ratePs.Stop() } catch {}
    try { $dnsPs.Stop() } catch {}
    foreach ($st in $clients) { try { $st.client.Close() } catch {} }
}
