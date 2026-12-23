# NetWatch 启动器（自身以隐藏方式运行）：
# 1) 若后台服务未运行，则以无窗口方式启动 NetWatch.ps1
# 2) 等待端口就绪
# 3) 用 Edge / Chrome 的“应用模式”打开单一独立窗口（无地址栏、无标签页）
$ErrorActionPreference = 'SilentlyContinue'
$ProgressPreference = 'SilentlyContinue'
$dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$url = 'http://127.0.0.1:8642/'

function Test-Up {
    try {
        $r = Invoke-WebRequest -Uri $url -UseBasicParsing -TimeoutSec 2
        return ($r.StatusCode -eq 200)
    } catch { return $false }
}

function Show-Err([string]$msg) {
    try {
        $ws = New-Object -ComObject WScript.Shell
        [void]$ws.Popup($msg, 0, 'NetWatch', 16)
    } catch {}
}

if (-not (Test-Up)) {
    $ps1 = Join-Path $dir 'NetWatch.ps1'
    if (-not (Test-Path -LiteralPath $ps1 -PathType Leaf)) { Show-Err "找不到 NetWatch.ps1：`n$ps1"; exit 1 }
    Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ErrorAction SilentlyContinue -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$ps1`"", '-NoBrowser'
    )
    for ($i = 0; $i -lt 80; $i++) {
        Start-Sleep -Milliseconds 250
        if (Test-Up) { break }
    }
}

if (-not (Test-Up)) {
    Show-Err "NetWatch 后台服务启动失败（端口 8642 无响应）。`n请检查是否有安全软件拦截了 PowerShell 脚本。"
    exit 1
}

function Find-App([string]$regPath, [string[]]$paths) {
    $list = @()
    try {
        if (Test-Path -LiteralPath $regPath) {
            $v = (Get-ItemProperty -LiteralPath $regPath).'(default)'
            if ($v) { $list += ($v.Trim('"')) }
        }
    } catch {}
    $list += $paths
    foreach ($p in $list) {
        if ($p -and (Test-Path -LiteralPath $p -PathType Leaf)) { return $p }
    }
    return $null
}

# 独立配置目录：确保是纯净的独立应用窗口，不受浏览器已有窗口/配置影响
$profDir = Join-Path $env:LOCALAPPDATA 'NetWatch\browser-profile'
$appArgs = @("--app=$url", "--user-data-dir=$profDir", '--no-first-run', '--no-default-browser-check', '--window-size=1500,920')

$edge = Find-App 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\msedge.exe' @(
    (Join-Path $env:ProgramFiles 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Microsoft\Edge\Application\msedge.exe'),
    (Join-Path $env:LOCALAPPDATA 'Microsoft\Edge\Application\msedge.exe')
)
if ($edge) {
    Start-Process -FilePath $edge -ArgumentList $appArgs -ErrorAction SilentlyContinue
    exit 0
}

$chrome = Find-App 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\chrome.exe' @(
    (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
    (Join-Path ${env:ProgramFiles(x86)} 'Google\Chrome\Application\chrome.exe'),
    (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe')
)
if ($chrome) {
    Start-Process -FilePath $chrome -ArgumentList $appArgs -ErrorAction SilentlyContinue
    exit 0
}

# 都没有则退回默认浏览器
Start-Process $url -ErrorAction SilentlyContinue
