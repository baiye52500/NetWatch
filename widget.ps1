# NetWatch 悬浮小窗（macOS 风格半透明玻璃卡片）
# - 置顶在所有窗口上方（或仅贴桌面显示）
# - 每个程序：应用图标 + 名称 + 上/下行速率（进程 I/O 计数器近似）+ 远端 IP:端口 + 归属地
# - 四边拖拽调长宽、四角拖拽同时调宽高
# - 鼠标滚轮上下滚动，Ctrl/Shift + 滚轮左右滚动（内容比窗口宽时）
# - 背景 / 边框 可分别在 半透明玻璃 / 全透明 间切换（左上角红黄绿圆点、右键菜单）
# 位置、尺寸与外观保存在 %LOCALAPPDATA%\NetWatch\widget.cfg
param(
    [int]$Port = 8642
)

$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

Add-Type -ReferencedAssemblies 'System.Drawing','System.Windows.Forms' -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;

public static class NWLayer {
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern IntPtr GetDC(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);
    [DllImport("gdi32.dll")] public static extern int GetDeviceCaps(IntPtr hdc, int nIndex);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] public static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] public static extern IntPtr SetWindowLongPtr(IntPtr hWnd, int nIndex, IntPtr dwNewLong);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateCompatibleDC(IntPtr hdc);
    [DllImport("gdi32.dll")] public static extern bool DeleteDC(IntPtr hdc);
    [DllImport("gdi32.dll")] public static extern IntPtr SelectObject(IntPtr hdc, IntPtr h);
    [DllImport("gdi32.dll")] public static extern bool DeleteObject(IntPtr h);
    [DllImport("gdi32.dll")] public static extern IntPtr CreateDIBSection(IntPtr hdc, ref BITMAPINFO pbmi, uint usage, out IntPtr ppvBits, IntPtr hSection, uint offset);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool UpdateLayeredWindow(IntPtr hwnd, IntPtr hdcDst, ref POINT pptDst, ref SIZE psize, IntPtr hdcSrc, ref POINT pptSrc, int crKey, ref BLENDFUNCTION pblend, int dwFlags);

    [StructLayout(LayoutKind.Sequential)] public struct POINT { public int X, Y; }
    [StructLayout(LayoutKind.Sequential)] public struct SIZE { public int cx, cy; }
    [StructLayout(LayoutKind.Sequential, Pack = 1)] public struct BLENDFUNCTION { public byte BlendOp; public byte BlendFlags; public byte SourceConstantAlpha; public byte AlphaFormat; }
    [StructLayout(LayoutKind.Sequential)] public struct BITMAPINFOHEADER { public uint biSize; public int biWidth; public int biHeight; public ushort biPlanes; public ushort biBitCount; public uint biCompression; public uint biSizeImage; public int biXPelsPerMeter; public int biYPelsPerMeter; public uint biClrUsed; public uint biClrImportant; }
    [StructLayout(LayoutKind.Sequential)] public struct BITMAPINFO { public BITMAPINFOHEADER bmiHeader; [MarshalAs(UnmanagedType.ByValArray, SizeConst = 3)] public uint[] bmiColors; }

    public static int GetDpi() {
        IntPtr dc = GetDC(IntPtr.Zero);
        int d = GetDeviceCaps(dc, 88);
        ReleaseDC(IntPtr.Zero, dc);
        if (d <= 0) d = 96;
        return d;
    }

    public static void MakeLayered(IntPtr hwnd) {
        IntPtr ex = GetWindowLongPtr(hwnd, -20);
        long v = ex.ToInt64() | 0x80000L | 0x80L;   // WS_EX_LAYERED | WS_EX_TOOLWINDOW
        SetWindowLongPtr(hwnd, -20, new IntPtr(v));
    }

    public static bool Present(IntPtr hwnd, Bitmap bmp, int x, int y) {
        int w = bmp.Width, h = bmp.Height;
        BitmapData bd = bmp.LockBits(new Rectangle(0, 0, w, h), ImageLockMode.ReadOnly, PixelFormat.Format32bppPArgb);
        try {
            BITMAPINFO bi = new BITMAPINFO();
            bi.bmiHeader.biSize = (uint)Marshal.SizeOf(typeof(BITMAPINFOHEADER));
            bi.bmiHeader.biWidth = w;
            bi.bmiHeader.biHeight = -h;
            bi.bmiHeader.biPlanes = 1;
            bi.bmiHeader.biBitCount = 32;
            bi.bmiHeader.biCompression = 0;
            IntPtr hdcScreen = GetDC(IntPtr.Zero);
            IntPtr hdcMem = CreateCompatibleDC(hdcScreen);
            IntPtr bits;
            IntPtr hDib = CreateDIBSection(hdcScreen, ref bi, 0, out bits, IntPtr.Zero, 0);
            if (hDib == IntPtr.Zero) { DeleteDC(hdcMem); ReleaseDC(IntPtr.Zero, hdcScreen); return false; }
            int stride = bd.Stride;
            int rowBytes = w * 4;
            if (stride == rowBytes) {
                byte[] buf = new byte[rowBytes * h];
                Marshal.Copy(bd.Scan0, buf, 0, buf.Length);
                Marshal.Copy(buf, 0, bits, buf.Length);
            } else {
                byte[] buf = new byte[rowBytes];
                for (int row = 0; row < h; row++) {
                    Marshal.Copy(new IntPtr(bd.Scan0.ToInt64() + (long)row * stride), buf, 0, rowBytes);
                    Marshal.Copy(buf, 0, new IntPtr(bits.ToInt64() + (long)row * rowBytes), rowBytes);
                }
            }
            IntPtr old = SelectObject(hdcMem, hDib);
            POINT dstPt = new POINT(); dstPt.X = x; dstPt.Y = y;
            SIZE sz = new SIZE(); sz.cx = w; sz.cy = h;
            POINT srcPt = new POINT();
            BLENDFUNCTION bf = new BLENDFUNCTION(); bf.BlendOp = 0; bf.BlendFlags = 0; bf.SourceConstantAlpha = 255; bf.AlphaFormat = 1;
            bool ok = UpdateLayeredWindow(hwnd, hdcScreen, ref dstPt, ref sz, hdcMem, ref srcPt, 0, ref bf, 2);
            SelectObject(hdcMem, old);
            DeleteObject(hDib);
            DeleteDC(hdcMem);
            ReleaseDC(IntPtr.Zero, hdcScreen);
            return ok;
        } finally {
            bmp.UnlockBits(bd);
        }
    }
}
'@

[void][NWLayer]::SetProcessDPIAware()
[System.Windows.Forms.Application]::EnableVisualStyles()

$script:D = [NWLayer]::GetDpi() / 96.0
if ($script:D -le 0.5) { $script:D = 1.0 }
function Sx([double]$v) { return [single]($v * $script:D) }
function Pxi([double]$v) { return [int][Math]::Round($v * $script:D) }
function NowMs { return [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() }

$Root = $PSScriptRoot
if (-not $Root) { $Root = Split-Path -Parent $MyInvocation.MyCommand.Path }

# ---- 单实例 ---------------------------------------------------------------
$script:mutex = $null
try {
    $created = $false
    $script:mutex = New-Object System.Threading.Mutex($true, 'Local\NetWatchWidget', [ref]$created)
    if (-not $created) { exit 0 }
} catch { }

# ---- 若后台服务未启动则自动拉起 -------------------------------------------
function Test-SvcPort {
    $c = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $c.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(350)) { return $false }
        $c.EndConnect($ar)
        return $true
    } catch { return $false } finally { try { $c.Close() } catch { } }
}

if (-not (Test-SvcPort)) {
    $svc = Join-Path $Root 'NetWatch.ps1'
    if (Test-Path -LiteralPath $svc -PathType Leaf) {
        try {
            $svcArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$svc`"", '-NoBrowser', '-Port', "$Port")
            Start-Process -FilePath 'powershell.exe' -WindowStyle Hidden -ArgumentList $svcArgs -ErrorAction SilentlyContinue
        } catch { }
        for ($i = 0; $i -lt 40 -and -not (Test-SvcPort); $i++) { Start-Sleep -Milliseconds 250 }
    }
}

# ---- 配置 -----------------------------------------------------------------
$CfgDir = Join-Path $env:LOCALAPPDATA 'NetWatch'
$CfgPath = Join-Path $CfgDir 'widget.cfg'
$LogPath = Join-Path $CfgDir 'widget.log'

$L_PAD = 14.0        # 玻璃卡片四周留白（投影空间）
$L_HEADH = 46.0      # 标题栏高度
$L_RAD = 16.0        # 圆角半径
$MINW = 320.0; $MAXW = 1200.0; $MINH = 150.0; $MAXH = 1500.0
$MINCW = 400.0       # 内容最小宽度：窗口更窄时出现横向滚动

$script:S = @{ bgSemi = $true; borderSemi = $true; pinTop = $true; x = $null; y = $null; w = 430; h = 470; hasSize = $false }

function Log([string]$m) {
    try {
        if (-not (Test-Path -LiteralPath $CfgDir)) { [void](New-Item -ItemType Directory -Path $CfgDir -Force) }
        $fi = Get-Item -LiteralPath $LogPath -ErrorAction SilentlyContinue
        if ($fi -and $fi.Length -gt 150000) { [System.IO.File]::WriteAllText($LogPath, '') }
        [System.IO.File]::AppendAllText($LogPath, ((Get-Date -Format 'HH:mm:ss.fff') + ' ' + $m + "`r`n"))
    } catch { }
}

try { if (Test-Path -LiteralPath $LogPath) { [System.IO.File]::WriteAllText($LogPath, '') } } catch { }
Log "start port=$Port root=$Root dpi=$([NWLayer]::GetDpi())"

trap {
    Log ("FATAL: " + $_.Exception.Message + " @line " + $_.InvocationInfo.ScriptLineNumber)
    exit 1
}

function Load-Cfg {
    $fw = $null; $fh = $null
    try {
        if (-not (Test-Path -LiteralPath $CfgPath)) { return }
        foreach ($ln in [System.IO.File]::ReadAllLines($CfgPath)) {
            $p = $ln -split '=', 2
            if ($p.Count -ne 2) { continue }
            $k = $p[0].Trim(); $v = $p[1].Trim()
            $n = 0
            switch ($k) {
                'x' { if ([int]::TryParse($v, [ref]$n)) { $script:S.x = $n } }
                'y' { if ([int]::TryParse($v, [ref]$n)) { $script:S.y = $n } }
                'w' { if ([int]::TryParse($v, [ref]$n) -and $n -ge 320 -and $n -le 1400) { $script:S.w = $n; $fw = $n } }
                'h' { if ([int]::TryParse($v, [ref]$n) -and $n -ge 140 -and $n -le 1600) { $script:S.h = $n; $fh = $n } }
                'bg' { $script:S.bgSemi = ($v -eq '1') }
                'border' { $script:S.borderSemi = ($v -eq '1') }
                'pin' { $script:S.pinTop = ($v -eq '1') }
            }
        }
    } catch { }
    if ($null -ne $fw -and $null -ne $fh) {
        $script:S.hasSize = $true
    } else {
        # 旧版配置没有尺寸：不沿用旧坐标（坐标系不同），回到默认右上角
        $script:S.x = $null; $script:S.y = $null
    }
}

function Save-Cfg {
    try {
        if (-not (Test-Path -LiteralPath $CfgDir)) { [void](New-Item -ItemType Directory -Path $CfgDir -Force) }
        $lines = @(
            "x=$([int]$script:PX)",
            "y=$([int]$script:PY)",
            "w=$([int][Math]::Round($script:W))",
            "h=$([int][Math]::Round($script:H))",
            ('bg=' + $(if ($script:S.bgSemi) { 1 } else { 0 })),
            ('border=' + $(if ($script:S.borderSemi) { 1 } else { 0 })),
            ('pin=' + $(if ($script:S.pinTop) { 1 } else { 0 }))
        )
        [System.IO.File]::WriteAllLines($CfgPath, $lines)
    } catch { }
}

# ---- 字体与配色（Apple HIG 深色系统色板） ----------------------------------
$fams = @((New-Object System.Drawing.Text.InstalledFontCollection).Families | ForEach-Object { $_.Name })
function Pick-Family([string[]]$cands) {
    foreach ($c in $cands) { if ($fams -contains $c) { return $c } }
    return 'Microsoft YaHei UI'
}
$famUI = Pick-Family @('Segoe UI', 'Microsoft YaHei UI')
$famSemi = Pick-Family @('Segoe UI Semibold', 'Segoe UI', 'Microsoft YaHei UI')
$semiBoldStyle = ($famSemi -ne 'Segoe UI Semibold')
$famMono = Pick-Family @('Cascadia Mono', 'Consolas', 'Courier New')

function New-FontPx([string]$family, [double]$px, [bool]$bold = $false) {
    $st = if ($bold) { [System.Drawing.FontStyle]::Bold } else { [System.Drawing.FontStyle]::Regular }
    return New-Object System.Drawing.Font($family, [single]$px, $st, [System.Drawing.GraphicsUnit]::Pixel)
}

$D = $script:D
$F_TITLE = New-FontPx $famSemi (13.0 * $D) $semiBoldStyle
$F_NAME  = New-FontPx $famSemi (13.0 * $D) $semiBoldStyle
$F_MSG   = New-FontPx $famSemi (12.5 * $D) $semiBoldStyle
$F_BADGE = New-FontPx $famSemi (9.5 * $D) $semiBoldStyle
$F_MONO  = New-FontPx $famSemi (15.0 * $D) $semiBoldStyle
$F_IP    = New-FontPx $famMono (10.5 * $D)
$F_RATE  = New-FontPx $famMono (10.5 * $D)
$F_TOTAL = New-FontPx $famMono (10.5 * $D)
$F_GEO   = New-FontPx $famUI (10.5 * $D)
$F_HINT  = New-FontPx $famUI (10.5 * $D)
$F_MSG2  = New-FontPx $famUI (11.0 * $D)

function Col([int]$r, [int]$g, [int]$b, [int]$a = 255) {
    return [System.Drawing.Color]::FromArgb($a, $r, $g, $b)
}

$script:C = @{
    PANEL_TOP = Col 58 58 64 206
    PANEL_BOT = Col 26 26 30 220
    SHEEN1    = Col 255 255 255 20
    SHEEN0    = Col 255 255 255 0
    EDGE_D    = Col 0 0 0 110
    EDGE_L    = Col 255 255 255 46
    EDGE_CD   = Col 0 0 0 120
    EDGE_CL   = Col 255 255 255 90
    SHADOW    = Col 0 0 0 14
    TEXT      = Col 255 255 255 244
    TEXT2     = Col 235 235 245 158
    TEXT3     = Col 235 235 245 100
    IP        = Col 235 235 245 196
    DIV       = Col 255 255 255 32
    UP        = Col 255 159 10 255
    DOWN      = Col 48 209 88 255
    DOT_ON    = Col 48 209 88 255
    DOT_OFF   = Col 255 69 58 255
    DOT_FN    = Col 255 69 58 255
    DOT_CN    = Col 48 209 88 255
    DOT_LAN   = Col 94 92 230 255
    DOT_LOOP  = Col 142 142 147 255
    DOT_PEND  = Col 255 214 10 255
    DOT_GRAY  = Col 142 142 147 255
    TL_RED    = Col 255 95 87 255
    TL_YELLOW = Col 254 188 46 255
    TL_GREEN  = Col 40 200 64 255
    TL_RING   = Col 0 0 0 46
    TL_HOV    = Col 255 255 255 90
    TL_OFF    = Col 255 255 255 34
    TL_OFF_E  = Col 255 255 255 58
    TL_OFF_H  = Col 255 255 255 30
    BTN_HOV   = Col 255 255 255 30
    PROXY_BG  = Col 255 159 10 46
    PROXY_FG  = Col 255 176 32 255
    TXTSH     = Col 0 0 0 175
    SB        = Col 255 255 255 84
    SB_SH     = Col 0 0 0 60
}

$script:BrushC = @{}
$script:PenC = @{}
function New-Brush($col) {
    $k = $col.ToArgb()
    if (-not $script:BrushC.ContainsKey($k)) {
        $script:BrushC[$k] = New-Object System.Drawing.SolidBrush($col)
    }
    return $script:BrushC[$k]
}
function New-Pen($col, [single]$w) {
    $k = "$($col.ToArgb())|$w"
    if (-not $script:PenC.ContainsKey($k)) {
        $p = New-Object System.Drawing.Pen($col, $w)
        try { $p.StartCap = [System.Drawing.Drawing2D.LineCap]::Round; $p.EndCap = [System.Drawing.Drawing2D.LineCap]::Round } catch { }
        $script:PenC[$k] = $p
    }
    return $script:PenC[$k]
}

$script:sfTypo = [System.Drawing.StringFormat]::GenericTypographic

# ---- 绘图工具 -------------------------------------------------------------
function New-RoundPath([single]$x, [single]$y, [single]$w, [single]$h, [single]$r) {
    $p = New-Object System.Drawing.Drawing2D.GraphicsPath
    if ($r -le 0.5) { $p.AddRectangle((New-Object System.Drawing.RectangleF($x, $y, $w, $h))); return $p }
    $d = [single]($r * 2)
    $p.AddArc($x, $y, $d, $d, 180, 90)
    $p.AddArc([single]($x + $w - $d), $y, $d, $d, 270, 90)
    $p.AddArc([single]($x + $w - $d), [single]($y + $h - $d), $d, $d, 0, 90)
    $p.AddArc($x, [single]($y + $h - $d), $d, $d, 90, 90)
    $p.CloseFigure()
    return $p
}

function Measure-Text($g, [string]$t, $font) {
    if (-not $t) { return [single]0 }
    return [single]$g.MeasureString($t, $font, 100000, $script:sfTypo).Width
}

function Fit-Text($g, [string]$t, $font, [single]$maxW) {
    if (-not $t -or $maxW -le 4) { return '' }
    if ((Measure-Text $g $t $font) -le $maxW) { return $t }
    $n = $t.Length
    while ($n -gt 0) {
        $n--
        $cand = $t.Substring(0, $n) + '…'
        if ((Measure-Text $g $cand $font) -le $maxW) { return $cand }
    }
    return '…'
}

# 单行文字：align l/r/c，cy 为行垂直中心（物理像素）；全透明模式下自动加暗色投影
function Draw-Line($g, [string]$t, $font, $col, [single]$x, [single]$cy, [string]$align = 'l', [bool]$shadow = $false) {
    if (-not $t) { return }
    $sf = $script:sfTypo
    $w = Measure-Text $g $t $font
    $th = [single]$font.GetHeight($g)
    if ($align -eq 'r') { $x = [single]($x - $w) }
    elseif ($align -eq 'c') { $x = [single]($x - $w / 2.0) }
    $y = [single]($cy - $th / 2.0)
    if ($shadow) {
        $g.DrawString($t, $font, (New-Brush $script:C['TXTSH']), $x, [single]($y + (Sx 1.2)), $sf)
    }
    $g.DrawString($t, $font, (New-Brush $col), $x, $y, $sf)
}

function Fmt-Rate([double]$bps) {
    if ($bps -lt 0) { $bps = 0 }
    if ($bps -lt 1024) { return ('{0} B/s' -f [int]$bps) }
    if ($bps -lt 1048576) { return ('{0:0.#} KB/s' -f ($bps / 1024)) }
    return ('{0:0.##} MB/s' -f ($bps / 1048576))
}

function Row-H($r) {
    $n = @($r.eps).Count
    if ($n -lt 1) { $n = 1 }
    return [double](59.0 + 19.0 * ($n - 1))
}

# ---- 视图状态 -------------------------------------------------------------
$script:W = 430.0
$script:H = 470.0
$script:PX = 0
$script:PY = 0
$script:PadP = Pxi $L_PAD
$script:IcoPx = Pxi 30.0
$script:Rows = @()
$script:Offline = $true
$script:LastSeq = -1
$script:ScrollX = 0.0
$script:ScrollY = 0.0
$script:MaxSY = 0.0
$script:MaxSX = 0.0
$script:ContentH = 0.0
$script:HoverId = ''
$script:Hit = @{}
$script:Tiles = @{}
$script:TileMiss = @{}
$script:MonoTiles = @{}
$script:viewBmp = $null
$script:Shown = $false
$script:Hwnd = [IntPtr]::Zero
$script:Op = ''
$script:Zone = ''
$script:OpCurX = 0; $script:OpCurY = 0
$script:OpW = 0; $script:OpH = 0; $script:OpPX = 0; $script:OpPY = 0
$script:MonoPalette = @(
    @(10, 132, 255), @(48, 209, 88), @(255, 159, 10), @(191, 90, 242),
    @(255, 55, 95), @(100, 210, 255), @(94, 92, 230), @(255, 120, 60)
)

# ---- 程序图标 -------------------------------------------------------------
function New-IconTile($img) {
    $sz = $script:IcoPx
    $tile = New-Object System.Drawing.Bitmap($sz, $sz, [System.Drawing.Imaging.PixelFormat]::Format32bppPArgb)
    $g = [System.Drawing.Graphics]::FromImage($tile)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    $g.Clear([System.Drawing.Color]::Transparent)
    $rp = New-RoundPath 0 0 $sz $sz (Sx 7.0)
    $g.SetClip($rp)
    $attr = New-Object System.Drawing.Imaging.ImageAttributes
    $attr.SetWrapMode([System.Drawing.Drawing2D.WrapMode]::TileFlipXY)
    $dest = New-Object System.Drawing.Rectangle(0, 0, $sz, $sz)
    $g.DrawImage($img, $dest, 0, 0, $img.Width, $img.Height, [System.Drawing.GraphicsUnit]::Pixel, $attr)
    $attr.Dispose()
    $g.ResetClip()
    $g.Dispose()
    $rp.Dispose()
    return $tile
}

function New-MonoTile([string]$name) {
    $sz = $script:IcoPx
    $tile = New-Object System.Drawing.Bitmap($sz, $sz, [System.Drawing.Imaging.PixelFormat]::Format32bppPArgb)
    $g = [System.Drawing.Graphics]::FromImage($tile)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.Clear([System.Drawing.Color]::Transparent)
    $pal = $script:MonoPalette
    $h = 0
    foreach ($ch in $name.ToCharArray()) { $h = (($h * 31) + [int]$ch) % 100003 }
    $base = $pal[$h % $pal.Count]
    $r0 = [int]$base[0]; $g0 = [int]$base[1]; $b0 = [int]$base[2]
    $lr = [int]($r0 + (255 - $r0) * 0.32); $lg = [int]($g0 + (255 - $g0) * 0.32); $lb = [int]($b0 + (255 - $b0) * 0.32)
    $dr = [int]($r0 * 0.78); $dg = [int]($g0 * 0.78); $db = [int]($b0 * 0.78)
    $pt1 = New-Object System.Drawing.PointF(0, 0)
    $pt2 = New-Object System.Drawing.PointF(0, [single]$sz)
    $lgb = New-Object System.Drawing.Drawing2D.LinearGradientBrush($pt1, $pt2, (Col $lr $lg $lb 255), (Col $dr $dg $db 255))
    $rp = New-RoundPath 0 0 $sz $sz (Sx 7.0)
    $g.FillPath($lgb, $rp)
    $lgb.Dispose()
    $rp.Dispose()
    $letter = ''
    try { if ($name.Length -gt 0) { $letter = $name.Substring(0, 1).ToUpperInvariant() } } catch { }
    if ($letter) {
        $sf = New-Object System.Drawing.StringFormat
        $sf.Alignment = [System.Drawing.StringAlignment]::Center
        $sf.LineAlignment = [System.Drawing.StringAlignment]::Center
        $rc = New-Object System.Drawing.RectangleF(0, [single](Sx (-0.5)), [single]$sz, [single]$sz)
        $g.DrawString($letter, $script:F_MONO, (New-Brush ([System.Drawing.Color]::White)), $rc, $sf)
        $sf.Dispose()
    }
    $g.Dispose()
    $script:MonoTiles[$name] = $tile
    return $tile
}

function Ensure-Tile($r) {
    $nm = [string]$r.name
    if (-not $nm) { return }
    if ($script:Tiles.ContainsKey($nm)) { if ($script:Tiles[$nm]) { return } }
    $now = NowMs
    $miss = $script:TileMiss[$nm]
    if ($miss) {
        if (($now - $miss.at) -lt 8000) { return }
        if ($miss.pid -eq [int]$r.pid -and ($now - $miss.at) -lt 60000) { return }
    }
    try {
        $bytes = Invoke-LocalBytes ("http://127.0.0.1:$Port/icon/" + [int]$r.pid) 1800
        if ($bytes -and $bytes.Length -gt 20) {
            $ms = New-Object System.IO.MemoryStream(, [byte[]]$bytes)
            $img = [System.Drawing.Image]::FromStream($ms)
            $tile = New-IconTile $img
            $img.Dispose()
            $ms.Dispose()
            $script:Tiles[$nm] = $tile
            $script:TileMiss.Remove($nm)
            return
        }
        $script:TileMiss[$nm] = @{ at = $now; pid = [int]$r.pid }
    } catch {
        $script:TileMiss[$nm] = @{ at = $now; pid = [int]$r.pid }
    }
}

function Get-RowTile($r) {
    $nm = [string]$r.name
    if ($script:Tiles.ContainsKey($nm)) {
        $t = $script:Tiles[$nm]
        if ($t) { return $t }
    }
    if ($script:MonoTiles.ContainsKey($nm)) { return $script:MonoTiles[$nm] }
    return (New-MonoTile $nm)
}

# ---- 滚动钳制 -------------------------------------------------------------
function Clamp-Scroll {
    $vp = $script:H - $L_HEADH - 1.0
    $rows = @($script:Rows)
    $ch = 4.0 + 6.0
    if (-not $script:Offline) {
        foreach ($r in $rows) { $ch += Row-H $r }
    }
    $script:ContentH = $ch
    $cw = [Math]::Max([double]$script:W, $MINCW)
    $script:MaxSY = [Math]::Max(0.0, $ch - $vp)
    $script:MaxSX = [Math]::Max(0.0, $cw - [double]$script:W)
    if ($script:ScrollY -gt $script:MaxSY) { $script:ScrollY = $script:MaxSY }
    if ($script:ScrollY -lt 0) { $script:ScrollY = 0.0 }
    if ($script:ScrollX -gt $script:MaxSX) { $script:ScrollX = $script:MaxSX }
    if ($script:ScrollX -lt 0) { $script:ScrollX = 0.0 }
}

# ---- 绘制一帧 -------------------------------------------------------------
function Build-View {
    $D = $script:D
    $P = $script:PadP
    $W = [double]$script:W
    $H = [double]$script:H
    $Wp = Pxi $W
    $Hp = Pxi $H
    $bmp = New-Object System.Drawing.Bitmap(($Wp + 2 * $P), ($Hp + 2 * $P), [System.Drawing.Imaging.PixelFormat]::Format32bppPArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAlias
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    $g.TranslateTransform([single]$P, [single]$P)

    $semi = [bool]$script:S.bgSemi
    $bd = [bool]$script:S.borderSemi
    $clear = -not $semi
    $shadow = $clear
    $R = Sx $L_RAD

    # --- 投影（仅半透明玻璃模式） ---
    if ($semi) {
        $drop = Sx 3.5
        for ($i = 6; $i -ge 0; $i--) {
            $s = Sx (0.8 + $i * 1.45)
            $sp = New-RoundPath (-$s) (-$s + $drop) ($Wp + 2 * $s) ($Hp + 2 * $s) ($R + $s)
            $g.DrawPath((New-Pen $script:C['SHADOW'] (Sx 2.0)), $sp)
            $sp.Dispose()
        }
    }

    # --- 面板背景与描边 ---
    $panel = New-RoundPath 0 0 $Wp $Hp $R
    if ($semi) {
        $lg = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.PointF(0, 0)), (New-Object System.Drawing.PointF(0, $Hp)), $script:C['PANEL_TOP'], $script:C['PANEL_BOT'])
        $g.FillPath($lg, $panel)
        $lg.Dispose()
        $shH = [single][Math]::Min($Hp, (Sx 130.0))
        if ($shH -gt 4) {
            # 顶部玻璃高光：只在顶部 shH 范围内填充（LinearGradientBrush 超出向量会默认 Tile 平铺，导致整窗出现一段段条带）
            $sg = New-Object System.Drawing.Drawing2D.LinearGradientBrush((New-Object System.Drawing.PointF(0, 0)), (New-Object System.Drawing.PointF(0, $shH)), $script:C['SHEEN1'], $script:C['SHEEN0'])
            $g.SetClip($panel)
            $g.FillRectangle($sg, [single]0, [single]0, [single]$Wp, $shH)
            $g.ResetClip()
            $sg.Dispose()
        }
        if ($bd) {
            $ow = [single][Math]::Max(1.0, (Sx 1.0))
            $p1 = New-RoundPath ([single]($ow / 2)) ([single]($ow / 2)) ([single]($Wp - $ow)) ([single]($Hp - $ow)) ([single]($R - $ow / 2))
            $g.DrawPath((New-Pen $script:C['EDGE_D'] $ow), $p1)
            $p1.Dispose()
            $ins = [single](Sx 1.6)
            $p2 = New-RoundPath $ins $ins ([single]($Wp - 2 * $ins)) ([single]($Hp - 2 * $ins)) ([single]($R - $ins))
            $g.DrawPath((New-Pen $script:C['EDGE_L'] ([single][Math]::Max(1.0, (Sx 0.75)))), $p2)
            $p2.Dispose()
        }
    } else {
        # 全透明：alpha=1 的不可见底，让整个窗口范围仍能接收鼠标（拖动/缩放/滚轮）
        $g.FillPath((New-Brush (Col 0 0 0 2)), $panel)
        if ($bd) {
            $ow = [single][Math]::Max(1.0, (Sx 1.0))
            $p1 = New-RoundPath ([single]($ow / 2)) ([single]($ow / 2)) ([single]($Wp - $ow)) ([single]($Hp - $ow)) ([single]($R - $ow / 2))
            $g.DrawPath((New-Pen $script:C['EDGE_CD'] $ow), $p1)
            $p1.Dispose()
            $ins = [single](Sx 1.6)
            $p2 = New-RoundPath $ins $ins ([single]($Wp - 2 * $ins)) ([single]($Hp - 2 * $ins)) ([single]($R - $ins))
            $g.DrawPath((New-Pen $script:C['EDGE_CL'] ([single][Math]::Max(1.0, (Sx 0.75)))), $p2)
            $p2.Dispose()
        }
    }
    $panel.Dispose()

    # --- 标题栏：左上角红黄绿圆点（macOS 交通灯） ---
    $cyH = 23.0
    $hit = @{}
    $dotDefs = @(
        @{ id = 'close'; cx = 20.0; on = $true; c = 'TL_RED' },
        @{ id = 'pin'; cx = 40.0; on = [bool]$script:S.pinTop; c = 'TL_YELLOW' },
        @{ id = 'bg'; cx = 60.0; on = $semi; c = 'TL_GREEN' }
    )
    foreach ($dt in $dotDefs) {
        $cxP = [single](Sx ([double]$dt.cx))
        $cyP = [single](Sx $cyH)
        $rr = Sx 6.0
        $x0 = [single]($cxP - $rr)
        $y0 = [single]($cyP - $rr)
        $dd = [single]($rr * 2)
        $isHov = ($script:HoverId -eq $dt.id)
        if ($dt.on) {
            $g.FillEllipse((New-Brush $script:C[$dt.c]), $x0, $y0, $dd, $dd)
            $g.DrawEllipse((New-Pen $script:C['TL_RING'] ([single][Math]::Max(1.0, $D * 0.5))), [single]($x0 + 0.5), [single]($y0 + 0.5), [single]($dd - 1.0), [single]($dd - 1.0))
            if ($isHov) { $g.DrawEllipse((New-Pen $script:C['TL_HOV'] ([single][Math]::Max(1.0, (Sx 1.4)))), [single]($x0 - (Sx 2.0)), [single]($y0 - (Sx 2.0)), [single]($dd + (Sx 4.0)), [single]($dd + (Sx 4.0))) }
        } else {
            $g.FillEllipse((New-Brush $script:C['TL_OFF']), $x0, $y0, $dd, $dd)
            $g.DrawEllipse((New-Pen $script:C['TL_OFF_E'] ([single][Math]::Max(1.0, $D * 0.75))), [single]($x0 + 0.5), [single]($y0 + 0.5), [single]($dd - 1.0), [single]($dd - 1.0))
            if ($isHov) { $g.FillEllipse((New-Brush $script:C['TL_OFF_H']), $x0, $y0, $dd, $dd) }
        }
        $hit[$dt.id] = @{ cx = [double]$dt.cx; cy = $cyH; r = 11.5 }
    }

    # --- 标题与在线状态 ---
    $txTitle = Sx 78.0
    $cyP = [single](Sx $cyH)
    Draw-Line $g 'NetWatch' $script:F_TITLE $script:C['TEXT'] $txTitle $cyP 'l' $shadow
    $tw = Measure-Text $g 'NetWatch' $script:F_TITLE
    $sr = Sx 3.0
    $statCol = if ($script:Offline) { $script:C['DOT_OFF'] } else { $script:C['DOT_ON'] }
    $g.FillEllipse((New-Brush $statCol), [single]($txTitle + $tw + (Sx 7.0) - $sr), [single]($cyP - $sr), [single]($sr * 2), [single]($sr * 2))

    # --- 右上角「更多」按钮（⋯） ---
    $mx = [single](Sx ($W - 26.0))
    $mcy = $cyP
    $mh = Sx 13.0
    if ($script:HoverId -eq 'menu') {
        $g.FillEllipse((New-Brush $script:C['BTN_HOV']), [single]($mx - $mh), [single]($mcy - $mh), [single]($mh * 2), [single]($mh * 2))
    }
    $mdCol = if ($script:HoverId -eq 'menu') { $script:C['TEXT'] } else { $script:C['TEXT2'] }
    foreach ($k in @(-1, 0, 1)) {
        $dr = Sx 1.7
        $dcx = [single]($mx + (Sx (5.2 * $k)))
        $g.FillEllipse((New-Brush $mdCol), [single]($dcx - $dr), [single]($mcy - $dr), [single]($dr * 2), [single]($dr * 2))
    }
    $hit['menu'] = @{ x1 = ($W - 44.0); y1 = 8.0; x2 = ($W - 8.0); y2 = 38.0 }
    $script:Hit = $hit

    # --- 标题栏右侧：悬停提示 / 总速率 ---
    $xRightH = [single](Sx ($W - 46.0))
    $titleEnd = [single]($txTitle + $tw + (Sx 16.0))
    $avail = [single]($xRightH - $titleEnd)
    if ($script:HoverId) {
        $hint = ''
        switch ($script:HoverId) {
            'close' { $hint = '关闭小窗' }
            'pin' { $hint = if ($script:S.pinTop) { '置顶中 · 点击切到桌面' } else { '桌面中 · 点击切到置顶' } }
            'bg' { $hint = if ($semi) { '玻璃 · 点击切全透明' } else { '全透明 · 点击切玻璃' } }
            'menu' { $hint = '更多选项' }
        }
        if ($hint -and $avail -gt (Sx 30.0)) {
            $hf = Fit-Text $g $hint $script:F_HINT $avail
            Draw-Line $g $hf $script:F_HINT $script:C['TEXT2'] $xRightH $cyP 'r' $shadow
        }
    } elseif (-not $script:Offline -and @($script:Rows).Count -gt 0) {
        $sumUp = 0.0; $sumDown = 0.0
        foreach ($rr in $script:Rows) { $sumUp += [double]$rr.up; $sumDown += [double]$rr.down }
        $uTxt = '↑ ' + (Fmt-Rate $sumUp)
        $dTxt = '↓ ' + (Fmt-Rate $sumDown)
        $uw = Measure-Text $g $uTxt $script:F_TOTAL
        $dw = Measure-Text $g $dTxt $script:F_TOTAL
        $gapT = Sx 9.0
        if (($uw + $gapT + $dw) -le $avail) {
            Draw-Line $g $dTxt $script:F_TOTAL $script:C['DOWN'] $xRightH $cyP 'r' $shadow
            Draw-Line $g $uTxt $script:F_TOTAL $script:C['UP'] ([single]($xRightH - $dw - $gapT)) $cyP 'r' $shadow
        }
    }

    # --- 分隔线 ---
    $divY = [single](Sx $L_HEADH)
    $divPen = New-Pen $script:C['DIV'] ([single][Math]::Max(1.0, $D * 0.66))
    $g.DrawLine($divPen, [single](Sx 16.0), $divY, [single]($Wp - (Sx 16.0)), $divY)

    # --- 内容区（裁剪到标题栏以下） ---
    $g.SetClip((New-Object System.Drawing.RectangleF(0, $divY, [single]$Wp, [single]($Hp - $divY))))
    $vpTop = $L_HEADH + 1.0
    $rows = @($script:Rows)
    if ($script:Offline -or $rows.Count -eq 0) {
        $c1 = if ($script:Offline) { '后台服务未连接' } else { '当前没有活跃的外联程序' }
        $vc = [single](($vpTop + $H) / 2.0)
        Draw-Line $g $c1 $script:F_MSG $script:C['TEXT2'] (Sx ($W / 2.0)) (Sx ($vc - 7.0)) 'c' $shadow
        if ($script:Offline) {
            Draw-Line $g '双击 start.bat 启动监控服务' $script:F_MSG2 $script:C['TEXT3'] (Sx ($W / 2.0)) (Sx ($vc + 15.0)) 'c' $shadow
        }
    } else {
        $CW = [Math]::Max($W, $MINCW)
        $xR = [single](Sx ($CW - 16.0))
        $txBase = [single](Sx 56.0)
        $scx = [single](Sx $script:ScrollX)
        $y = $vpTop + 4.0 - $script:ScrollY
        $nRows = $rows.Count
        for ($ri = 0; $ri -lt $nRows; $ri++) {
            $r = $rows[$ri]
            $eps = @($r.eps)
            $rowH = Row-H $r
            $dy = $y
            $y += $rowH
            if (($dy + $rowH) -lt $vpTop -or $dy -gt $H) { continue }

            $rowCy = [single](Sx ($dy + 24.0))
            $rightEdge = [single]($xR - $scx)

            # 速率（右对齐）
            $upTxt = '↑ ' + (Fmt-Rate ([double]$r.up))
            $dnTxt = '↓ ' + (Fmt-Rate ([double]$r.down))
            $wu = Measure-Text $g $upTxt $script:F_RATE
            $wd = Measure-Text $g $dnTxt $script:F_RATE
            Draw-Line $g $dnTxt $script:F_RATE $script:C['DOWN'] $rightEdge $rowCy 'r' $shadow
            $upRight = [single]($rightEdge - $wd - (Sx 10.0))
            Draw-Line $g $upTxt $script:F_RATE $script:C['UP'] $upRight $rowCy 'r' $shadow
            $ratesLeft = [single]($upRight - $wu - (Sx 10.0))

            # 应用图标
            $tile = Get-RowTile $r
            if ($tile) {
                $g.DrawImageUnscaled($tile, [int](Pxi (16.0 - $script:ScrollX)), [int](Pxi ($dy + 9.0)))
            }

            # 程序名 + 代理徽标
            $disp = if ($r.desc) { [string]$r.desc } else { [string]$r.name }
            $disp = ($disp -replace '[\r\n\t]', ' ').Trim()
            if (-not $disp) { $disp = '?' }
            $hasProxy = ([int]$r.proxy -gt 0)
            $badgeW = 0.0
            if ($hasProxy) { $badgeW = [double](Measure-Text $g '代理' $script:F_BADGE) + [double](Sx 12.0) }
            $nameX = [single]($txBase - $scx)
            $nameMax = [single]($ratesLeft - $nameX - $(if ($hasProxy) { $badgeW + (Sx 6.0) } else { 0.0 }))
            if ($nameMax -lt (Sx 10.0)) { $nameMax = Sx 10.0 }
            $nameFit = Fit-Text $g $disp $script:F_NAME $nameMax
            Draw-Line $g $nameFit $script:F_NAME $script:C['TEXT'] $nameX $rowCy 'l' $shadow
            if ($hasProxy -and $nameFit -and ($nameFit -ne '…')) {
                $nw = Measure-Text $g $nameFit $script:F_NAME
                $bwP = [single]($badgeW)
                $bhP = [single](Sx 17.0)
                $bxp = [single]($nameX + $nw + (Sx 6.0))
                $byP = [single]($rowCy - $bhP / 2.0)
                $bp = New-RoundPath $bxp $byP $bwP $bhP ([single](Sx 8.5))
                $g.FillPath((New-Brush $script:C['PROXY_BG']), $bp)
                $bp.Dispose()
                Draw-Line $g '代理' $script:F_BADGE $script:C['PROXY_FG'] ([single]($bxp + $bwP / 2.0)) $rowCy 'c' $false
            }

            # 连接行：彩色圆点 + IP:端口 + 归属地
            $epCount = $eps.Count
            $more = [int]$r.more
            if ($more -lt 0) { $more = 0 }
            $moreTxt = if ($more -gt 0) { '+' + $more } else { '' }
            $moreW = 0.0
            if ($more -gt 0) { $moreW = [double](Measure-Text $g $moreTxt $script:F_GEO) + [double](Sx 10.0) }
            for ($j = 0; $j -lt $epCount; $j++) {
                $ep = $eps[$j]
                $epCy = [single](Sx ($dy + 45.0 + 19.0 * $j))
                $cls = [string]$ep.cls
                $dotC = 'DOT_GRAY'
                if ($cls -eq 'fn') { $dotC = 'DOT_FN' }
                elseif ($cls -eq 'cn') { $dotC = 'DOT_CN' }
                elseif ($cls -eq 'lan') { $dotC = 'DOT_LAN' }
                elseif ($cls -eq 'loop') { $dotC = 'DOT_LOOP' }
                elseif ($cls -eq 'pending') { $dotC = 'DOT_PEND' }
                $dr = Sx 3.0
                $dotCx = [single]($txBase + (Sx 3.0) - $scx)
                $g.FillEllipse((New-Brush $script:C[$dotC]), [single]($dotCx - $dr), [single]($epCy - $dr), [single]($dr * 2), [single]($dr * 2))

                $ip = [string]$ep.ip
                if ($ip -match ':' -and $ip -notmatch '^\[') { $ip = '[' + $ip + ']' }
                $ipText = $ip + ':' + [string]$ep.port
                $ipX = [single]($txBase + (Sx 12.0) - $scx)
                $ipMax = [single]($rightEdge - $ipX - (Sx 70.0))
                if ($ipMax -lt (Sx 20.0)) { $ipMax = Sx 20.0 }
                $ipFit = Fit-Text $g $ipText $script:F_IP $ipMax
                Draw-Line $g $ipFit $script:F_IP $script:C['IP'] $ipX $epCy 'l' $shadow
                $ipW = Measure-Text $g $ipFit $script:F_IP

                $geo = '归属未知'
                if ($cls -eq 'loop') { $geo = '本机回环' }
                elseif ($cls -eq 'lan') { $geo = '局域网' }
                elseif ($cls -eq 'pending') { $geo = '归属查询中…' }
                elseif ([string]$ep.geo) { $geo = [string]$ep.geo }
                $geoX = [single]($ipX + $ipW + (Sx 8.0))
                $geoMax = [single]($rightEdge - $geoX - $(if ($j -eq ($epCount - 1)) { $moreW } else { 0.0 }))
                if ($geoMax -lt (Sx 16.0)) { $geoMax = Sx 16.0 }
                $geoFit = Fit-Text $g $geo $script:F_GEO $geoMax
                Draw-Line $g $geoFit $script:F_GEO $script:C['TEXT2'] $geoX $epCy 'l' $shadow
                if ($j -eq ($epCount - 1) -and $more -gt 0) {
                    Draw-Line $g $moreTxt $script:F_GEO $script:C['TEXT3'] $rightEdge $epCy 'r' $shadow
                }
            }

            # 行间分隔线（内缩到文字起点）
            if ($ri -lt ($nRows - 1)) {
                $sepY = [single](Sx ($dy + $rowH - 0.5))
                $g.DrawLine($divPen, [single]($txBase - $scx), $sepY, $rightEdge, $sepY)
            }
        }
    }
    $g.ResetClip()

    # --- 滚动条（细胶囊，覆盖式） ---
    $vpTopP = [single](Sx $vpTop)
    $viewH = $H - $vpTop
    if ($script:MaxSY -gt 0.5) {
        $trackTop = [single]($vpTopP + (Sx 6.0))
        $trackBot = [single]($Hp - (Sx 8.0))
        $trackH = [single]($trackBot - $trackTop)
        $thumbH = [single][Math]::Max((Sx 26.0), ($trackH * ($viewH / [Math]::Max([double]$script:ContentH, $viewH))))
        $ty = [single]($trackTop + ($trackH - $thumbH) * ($script:ScrollY / [Math]::Max(0.001, $script:MaxSY)))
        $tw = [single](Sx 3.5)
        $txp = [single]($Wp - (Sx 8.0))
        if ($clear) {
            $tps = New-RoundPath ([single]($txp + 1.0)) ([single]($ty + 1.0)) ([single]($tw + 1.0)) ([single]($thumbH + 1.0)) ([single](($tw + 1.0) / 2.0))
            $g.FillPath((New-Brush $script:C['SB_SH']), $tps)
            $tps.Dispose()
        }
        $tp = New-RoundPath $txp $ty $tw $thumbH ([single]($tw / 2.0))
        $g.FillPath((New-Brush $script:C['SB']), $tp)
        $tp.Dispose()
    }
    if ($script:MaxSX -gt 0.5) {
        $tl = [single](Sx 16.0)
        $tr = [single]($Wp - (Sx 16.0))
        $tW = [single]($tr - $tl)
        $cw = [Math]::Max($W, $MINCW)
        $thumbW = [single][Math]::Max((Sx 26.0), ($tW * ($W / $cw)))
        $thx = [single]($tl + ($tW - $thumbW) * ($script:ScrollX / [Math]::Max(0.001, $script:MaxSX)))
        $thh = [single](Sx 3.5)
        $thy = [single]($Hp - (Sx 8.0))
        $hp = New-RoundPath $thx $thy $thumbW $thh ([single]($thh / 2.0))
        $g.FillPath((New-Brush $script:C['SB']), $hp)
        $hp.Dispose()
    }

    $g.Dispose()
    return $bmp
}

function Update-View {
    try {
        Clamp-Scroll
        $bmp = Build-View
        $old = $script:viewBmp
        $script:viewBmp = $bmp
        if ($old -and (-not [object]::ReferenceEquals($old, $bmp))) {
            try { $old.Dispose() } catch { }
        }
        if ($script:Shown) { Present-Now }
    } catch {
        Log ("Update-View error: " + $_.Exception.Message + " @line " + $_.InvocationInfo.ScriptLineNumber)
    }
}

function Present-Now {
    if ($script:viewBmp -and $script:Hwnd -ne [IntPtr]::Zero) {
        [void][NWLayer]::Present($script:Hwnd, $script:viewBmp, [int]$script:PX, [int]$script:PY)
    }
}

# ---- 置顶 / 贴桌面 ---------------------------------------------------------
function Apply-PinMode {
    # 先取消再设置，强制触发真正的 SetWindowPos(HWND_TOPMOST)
    $form.TopMost = $false
    if ($script:S.pinTop) {
        $form.TopMost = $true
        try { $form.BringToFront() } catch { }
    } else {
        try { $form.SendToBack() } catch { }
    }
}

# ---- 数据 -----------------------------------------------------------------
# 本机 HTTP 直连（禁用代理）：比 Invoke-RestMethod / Invoke-WebRequest 更轻，也避免系统代理残留拖慢请求
function Invoke-LocalBytes([string]$u, [int]$timeoutMs = 1800) {
    try {
        $req = [System.Net.HttpWebRequest]::Create($u)
        $req.Proxy = $null
        $req.Timeout = $timeoutMs
        $req.ReadWriteTimeout = $timeoutMs
        $req.KeepAlive = $false
        $resp = $req.GetResponse()
        try {
            $st = $resp.GetResponseStream()
            $ms = New-Object System.IO.MemoryStream
            $st.CopyTo($ms)
            $st.Close()
            $arr = $ms.ToArray()
            $ms.Dispose()
            return ,$arr
        } finally { $resp.Close() }
    } catch { return $null }
}

# 解析 /api/widget 的 JSON，更新行数据与图标（纯本地处理，不联网/不阻塞）
function Set-WidgetData([string]$json) {
    try {
        if (-not $json) { throw 'empty' }
        $r = $json | ConvertFrom-Json -ErrorAction Stop
        $list = @()
        foreach ($it in @($r.items)) {
            if ($null -eq $it) { continue }
            $eps = @()
            foreach ($e in @($it.eps)) {
                if ($null -eq $e) { continue }
                $eps += @{ ip = [string]$e.ip; port = [int]$e.port; geo = [string]$e.geo; cls = [string]$e.cls }
            }
            $list += @{
                name = [string]$it.name; desc = [string]$it.desc; pid = [int]$it.pid
                up = [double]$it.up; down = [double]$it.down
                proxy = [int]$it.proxy; more = [int]$it.more; eps = $eps
            }
        }
        $script:Rows = $list
        $script:Offline = $false
        foreach ($row in $list) { Ensure-Tile $row }
    } catch {
        $script:Rows = @()
        $script:Offline = $true
    }
}

# 启动时同步取一次（仅用于决定初始高度/首帧显示）
function Fetch-WidgetData {
    $txt = ''
    $b = Invoke-LocalBytes ("http://127.0.0.1:$Port/api/widget") 1800
    if ($b -and $b.Length -gt 0) { $txt = [System.Text.Encoding]::UTF8.GetString($b) }
    Set-WidgetData $txt
}

function Refresh-Data {
    Fetch-WidgetData
    Update-View
}

# ---- 后台取数线程：网络请求永不占用界面线程（拖动/缩放不再卡顿） -----------
# 旧实现用 UI 定时器每 1.5s 同步 Invoke-RestMethod + 重绘；服务端 /api/widget 缓存仅 400ms，
# 每次几乎都要重算 Get-NetTCPConnection（约 0.2~0.6s），UI 线程被阻塞 → 小窗停在原处，返回后瞬移到鼠标处。
$fetchWorker = @'
param($box, $url)
while (-not $box['stop']) {
    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Proxy = $null
        $req.Timeout = 1500
        $req.ReadWriteTimeout = 1500
        $req.KeepAlive = $false
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd()
        $sr.Close()
        $resp.Close()
        if ($txt) {
            $box['json'] = $txt
            $box['at'] = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
            $box['fails'] = 0
            $box['seq'] = [int]$box['seq'] + 1
        } else {
            $box['fails'] = [int]$box['fails'] + 1
        }
    } catch {
        $box['fails'] = [int]$box['fails'] + 1
    }
    Start-Sleep -Milliseconds 700
}
'@
$script:FetchBox = [hashtable]::Synchronized(@{ seq = 0; json = ''; at = 0; fails = 0; stop = $false })
try {
    $fetchRunspace = [runspacefactory]::CreateRunspace()
    $fetchRunspace.Open()
    $fetchPs = [powershell]::Create()
    $fetchPs.Runspace = $fetchRunspace
    [void]$fetchPs.AddScript($fetchWorker).AddArgument($script:FetchBox).AddArgument("http://127.0.0.1:$Port/api/widget")
    $script:FetchHandle = $fetchPs.BeginInvoke()
} catch { Log ("fetch worker error: " + $_.Exception.Message) }

# 把后台线程取到的最新数据应用到界面（只在拖动/缩放结束后调用，避免操作途中重绘）
function Apply-PendingData {
    try {
        $seq = [int]$script:FetchBox['seq']
        if ($seq -ne $script:LastSeq) {
            $json = [string]$script:FetchBox['json']
            if ($json) {
                $script:LastSeq = $seq
                Set-WidgetData $json
                Update-View
            }
        }
    } catch { Log ("apply error: " + $_.Exception.Message) }
}

# ---- 命中测试（物理像素，客户区坐标） --------------------------------------
function Hit-Control([int]$mx, [int]$my) {
    $P = $script:PadP
    $D = $script:D
    $lx = ($mx - $P) / $D
    $ly = ($my - $P) / $D
    $hit = $script:Hit
    foreach ($id in @('close', 'pin', 'bg')) {
        $h = $hit[$id]
        if ($null -eq $h) { continue }
        $dx = $lx - [double]$h.cx
        $dy = $ly - [double]$h.cy
        if (($dx * $dx + $dy * $dy) -le ([double]$h.r * [double]$h.r)) { return $id }
    }
    $m = $hit['menu']
    if ($m) {
        if ($lx -ge [double]$m.x1 -and $lx -le [double]$m.x2 -and $ly -ge [double]$m.y1 -and $ly -le [double]$m.y2) { return 'menu' }
    }
    return ''
}

function Hit-Zone([int]$mx, [int]$my) {
    $P = $script:PadP
    $D = $script:D
    $cx = ($mx - $P) / $D
    $cy = ($my - $P) / $D
    $W = [double]$script:W
    $H = [double]$script:H
    if ($cx -lt 0 -or $cx -gt $W -or $cy -lt 0 -or $cy -gt $H) { return '' }
    $t = 7.0
    $c = 16.0
    $L = ($cx -lt $t); $R = ($cx -gt ($W - $t)); $T = ($cy -lt $t); $B = ($cy -gt ($H - $t))
    $LC = ($cx -lt $c); $RC = ($cx -gt ($W - $c)); $TC = ($cy -lt $c); $BC = ($cy -gt ($H - $c))
    if ($LC -and $TC) { return 'nw' }
    if ($RC -and $TC) { return 'ne' }
    if ($LC -and $BC) { return 'sw' }
    if ($RC -and $BC) { return 'se' }
    if ($L) { return 'w' }
    if ($R) { return 'e' }
    if ($T) { return 'n' }
    if ($B) { return 's' }
    return ''
}

function Test-Inside([int]$mx, [int]$my) {
    $P = $script:PadP
    $x = $mx - $P
    $y = $my - $P
    return ($x -ge 0 -and $x -le (Pxi $script:W) -and $y -ge 0 -and $y -le (Pxi $script:H))
}

# ---- 操作 -----------------------------------------------------------------
function Invoke-Control([string]$id) {
    switch ($id) {
        'close' { Save-Cfg; $form.Close() }
        'pin' { $script:S.pinTop = -not $script:S.pinTop; Apply-PinMode; Save-Cfg; Update-View }
        'bg' { $script:S.bgSemi = -not $script:S.bgSemi; Save-Cfg; Update-View }
    }
}

function Invoke-Action([string]$a) {
    switch ($a) {
        'pin-top' { $script:S.pinTop = $true; Apply-PinMode; Save-Cfg; Update-View }
        'pin-desktop' { $script:S.pinTop = $false; Apply-PinMode; Save-Cfg; Update-View }
        'bg-semi' { $script:S.bgSemi = $true; Save-Cfg; Update-View }
        'bg-clear' { $script:S.bgSemi = $false; Save-Cfg; Update-View }
        'bd-semi' { $script:S.borderSemi = $true; Save-Cfg; Update-View }
        'bd-clear' { $script:S.borderSemi = $false; Save-Cfg; Update-View }
        'reset-pos' {
            $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
            $tw = (Pxi $script:W) + 2 * $script:PadP
            $script:PX = $wa.Right - $tw - 12
            $script:PY = $wa.Top + 10
            Save-Cfg
            Update-View
        }
        'reset-size' {
            $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
            $script:W = 430.0
            $script:H = 480.0
            $tw = (Pxi $script:W) + 2 * $script:PadP
            $script:PX = $wa.Right - $tw - 12
            $script:PY = $wa.Top + 10
            $script:S.w = 430; $script:S.h = 480; $script:S.hasSize = $true
            Save-Cfg
            Update-View
        }
        'exit' { Save-Cfg; $form.Close() }
    }
}

function Add-Mi($menu, [string]$text, [string]$action, [bool]$checked = $false, [bool]$enabled = $true) {
    $mi = New-Object System.Windows.Forms.ToolStripMenuItem($text)
    $mi.Tag = $action
    $mi.Checked = $checked
    $mi.Enabled = $enabled
    $mi.Add_Click({ param($s, $e) Invoke-Action ([string]$s.Tag) })
    [void]$menu.Items.Add($mi)
}

function Show-Menu {
    $menu = New-Object System.Windows.Forms.ContextMenuStrip
    Add-Mi $menu '置顶显示（在所有窗口上方）' 'pin-top' ([bool]$script:S.pinTop)
    Add-Mi $menu '仅桌面显示（不遮挡其他窗口）' 'pin-desktop' (-not [bool]$script:S.pinTop)
    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    Add-Mi $menu '背景：半透明玻璃' 'bg-semi' ([bool]$script:S.bgSemi)
    Add-Mi $menu '背景：全透明' 'bg-clear' (-not [bool]$script:S.bgSemi)
    Add-Mi $menu '边框：半透明细线' 'bd-semi' ([bool]$script:S.borderSemi)
    Add-Mi $menu '边框：全透明无框' 'bd-clear' (-not [bool]$script:S.borderSemi)
    [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
    Add-Mi $menu '重置位置到右上角' 'reset-pos'
    Add-Mi $menu '重置窗口大小' 'reset-size'
    $info = New-Object System.Windows.Forms.ToolStripMenuItem('滚轮：上下滚动 · Ctrl+滚轮：左右滚动 · 拖边/角：调整大小')
    $info.Enabled = $false
    [void]$menu.Items.Add($info)
    $info2 = New-Object System.Windows.Forms.ToolStripMenuItem('流量取自进程 I/O 计数器，为近似值（含少量磁盘 I/O）')
    $info2.Enabled = $false
    [void]$menu.Items.Add($info2)
    Add-Mi $menu '退出小窗' 'exit'
    $menu.Show([System.Windows.Forms.Cursor]::Position)
}

# ---- 窗体 -----------------------------------------------------------------
Load-Cfg
$script:W = [double]$script:S.w
$script:H = [double]$script:S.h

$form = New-Object System.Windows.Forms.Form
$form.Text = 'NetWatch 小窗'
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.ShowInTaskbar = $false
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$form.MinimizeBox = $false
$form.MaximizeBox = $false
$form.BackColor = [System.Drawing.Color]::Black
$form.TopMost = [bool]$script:S.pinTop

# 初始位置
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$tw0 = (Pxi $script:W) + 2 * $script:PadP
$th0 = (Pxi $script:H) + 2 * $script:PadP
if ($script:S.hasSize -and $null -ne $script:S.x -and $null -ne $script:S.y) {
    $posX = [int]$script:S.x
    $posY = [int]$script:S.y
} else {
    $posX = $wa.Right - $tw0 - 12
    $posY = $wa.Top + 10
}
if ($posX -gt ($wa.Right - 120)) { $posX = $wa.Right - $tw0 - 12 }
if ($posX -lt ($wa.Left - $tw0 + 120)) { $posX = $wa.Left }
if ($posY -gt ($wa.Bottom - 60)) { $posY = $wa.Bottom - $th0 - 16 }
if ($posY -lt ($wa.Top - 10)) { $posY = $wa.Top }
$script:PX = $posX
$script:PY = $posY

$script:Hwnd = $form.Handle
[NWLayer]::MakeLayered($script:Hwnd)

# 事件
$form.Add_MouseDown({
    param($s, $e)
    try {
        if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Right) { Show-Menu; return }
        if ($e.Button -ne [System.Windows.Forms.MouseButtons]::Left) { return }
        $cid = Hit-Control $e.X $e.Y
        if ($cid) {
            if ($cid -eq 'menu') { Show-Menu; return }
            Invoke-Control $cid
            return
        }
        $cp = [System.Windows.Forms.Cursor]::Position
        $zone = Hit-Zone $e.X $e.Y
        if ($zone) {
            $script:Op = 'resize'
            $script:Zone = $zone
            $script:OpCurX = $cp.X; $script:OpCurY = $cp.Y
            $script:OpW = [double]$script:W; $script:OpH = [double]$script:H
            $script:OpPX = [int]$script:PX; $script:OpPY = [int]$script:PY
            try { $form.Capture = $true } catch { }
            return
        }
        if (Test-Inside $e.X $e.Y) {
            $script:Op = 'move'
            $script:OpCurX = $cp.X; $script:OpCurY = $cp.Y
            $script:OpPX = [int]$script:PX; $script:OpPY = [int]$script:PY
            try { $form.Capture = $true } catch { }
        }
    } catch { Log ("down error: " + $_.Exception.Message) }
})

$form.Add_MouseMove({
    param($s, $e)
    try {
        if ($script:Op -eq 'move') {
            $cp = [System.Windows.Forms.Cursor]::Position
            $nx = [int]($script:OpPX + ($cp.X - $script:OpCurX))
            $ny = [int]($script:OpPY + ($cp.Y - $script:OpCurY))
            if ($nx -ne $script:PX -or $ny -ne $script:PY) {
                $script:PX = $nx; $script:PY = $ny
                Present-Now
            }
            return
        }
        if ($script:Op -eq 'resize') {
            $cp = [System.Windows.Forms.Cursor]::Position
            $dx = ($cp.X - $script:OpCurX) / $script:D
            $dy = ($cp.Y - $script:OpCurY) / $script:D
            $nw = [double]$script:OpW
            $nh = [double]$script:OpH
            $npX = [int]$script:OpPX
            $npY = [int]$script:OpPY
            $z = $script:Zone
            if ($z -match 'e') { $nw = $script:OpW + $dx }
            if ($z -match 'w') { $nw = $script:OpW - $dx }
            if ($z -match 's') { $nh = $script:OpH + $dy }
            if ($z -match 'n') { $nh = $script:OpH - $dy }
            if ($nw -lt $MINW) { $nw = $MINW }
            if ($nw -gt $MAXW) { $nw = $MAXW }
            if ($nh -lt $MINH) { $nh = $MINH }
            if ($nh -gt $MAXH) { $nh = $MAXH }
            $nw = [Math]::Round($nw)
            $nh = [Math]::Round($nh)
            if ($z -match 'w') { $npX = [int]($script:OpPX + (Pxi ($script:OpW - $nw))) }
            if ($z -match 'n') { $npY = [int]($script:OpPY + (Pxi ($script:OpH - $nh))) }
            if ($nw -ne $script:W -or $nh -ne $script:H -or $npX -ne $script:PX -or $npY -ne $script:PY) {
                $script:W = $nw
                $script:H = $nh
                $script:PX = $npX
                $script:PY = $npY
                Update-View
            }
            return
        }
        # 悬停
        $cid = Hit-Control $e.X $e.Y
        if ($cid -ne $script:HoverId) {
            $script:HoverId = $cid
            Update-View
        }
        if ($cid) { $form.Cursor = [System.Windows.Forms.Cursors]::Hand; return }
        $z = Hit-Zone $e.X $e.Y
        switch ($z) {
            'nw' { $form.Cursor = [System.Windows.Forms.Cursors]::SizeNWSE }
            'se' { $form.Cursor = [System.Windows.Forms.Cursors]::SizeNWSE }
            'ne' { $form.Cursor = [System.Windows.Forms.Cursors]::SizeNESW }
            'sw' { $form.Cursor = [System.Windows.Forms.Cursors]::SizeNESW }
            'n' { $form.Cursor = [System.Windows.Forms.Cursors]::SizeNS }
            's' { $form.Cursor = [System.Windows.Forms.Cursors]::SizeNS }
            'e' { $form.Cursor = [System.Windows.Forms.Cursors]::SizeWE }
            'w' { $form.Cursor = [System.Windows.Forms.Cursors]::SizeWE }
            default {
                if (Test-Inside $e.X $e.Y) { $form.Cursor = [System.Windows.Forms.Cursors]::SizeAll }
                else { $form.Cursor = [System.Windows.Forms.Cursors]::Default }
            }
        }
    } catch { Log ("move error: " + $_.Exception.Message) }
})

$form.Add_MouseUp({
    param($s, $e)
    try {
        if ($script:Op) {
            $was = $script:Op
            $script:Op = ''
            $script:Zone = ''
            try { $form.Capture = $false } catch { }
            $script:S.x = [int]$script:PX
            $script:S.y = [int]$script:PY
            $script:S.w = [int][Math]::Round($script:W)
            $script:S.h = [int][Math]::Round($script:H)
            $script:S.hasSize = $true
            Save-Cfg
            if ($was -eq 'resize') {
                if ($script:W -ne $script:OpW -or $script:H -ne $script:OpH -or $script:PX -ne $script:OpPX -or $script:PY -ne $script:OpPY) {
                    Log ("resize -> " + $script:S.w + "x" + $script:S.h + " at " + $script:S.x + "," + $script:S.y)
                }
            } elseif ($was -eq 'move') {
                if ($script:PX -ne $script:OpPX -or $script:PY -ne $script:OpPY) {
                    Log ("moved -> " + $script:S.x + "," + $script:S.y)
                }
            }
            # 拖动/缩放期间暂缓的数据刷新，松手后立即应用
            Apply-PendingData
        }
    } catch { Log ("up error: " + $_.Exception.Message) }
})

$form.Add_MouseLeave({
    if ($script:Op) { return }
    if ($script:HoverId) {
        $script:HoverId = ''
        Update-View
    }
})

$form.Add_MouseWheel({
    param($s, $e)
    try {
        $d = [int]$e.Delta
        if ($d -eq 0) { return }
        $mods = [int][System.Windows.Forms.Control]::ModifierKeys
        $ctrl = (($mods -band [int][System.Windows.Forms.Keys]::Control) -ne 0) -or (($mods -band [int][System.Windows.Forms.Keys]::Shift) -ne 0)
        if ($ctrl) {
            if ($script:MaxSX -gt 0.5) {
                $step = $script:ScrollX - ($d * 0.5)
                if ($step -lt 0.0) { $step = 0.0 }
                if ($step -gt $script:MaxSX) { $step = $script:MaxSX }
                if ($step -ne $script:ScrollX) { $script:ScrollX = $step; Update-View }
            }
        } else {
            if ($script:MaxSY -gt 0.5) {
                $step = $script:ScrollY - ($d * 0.5)
                if ($step -lt 0.0) { $step = 0.0 }
                if ($step -gt $script:MaxSY) { $step = $script:MaxSY }
                if ($step -ne $script:ScrollY) { $script:ScrollY = $step; Update-View }
            }
        }
    } catch { Log ("wheel error: " + $_.Exception.Message) }
})

$form.Add_Activated({
    if ((-not $script:S.pinTop) -and $form.Visible) {
        try { $form.SendToBack() } catch { }
    }
})

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 150
$timer.Add_Tick({
    try {
        # 拖动/缩放进行中不做数据解析与重绘，只让窗口跟随鼠标（保证跟手）
        if ($script:Op) { return }
        $seq = [int]$script:FetchBox['seq']
        if ($seq -ne $script:LastSeq) {
            $json = [string]$script:FetchBox['json']
            if ($json) {
                $script:LastSeq = $seq
                Set-WidgetData $json
                Update-View
            }
        }
        if ((-not $script:Offline) -and ([int]$script:FetchBox['fails'] -ge 3)) {
            $script:Rows = @()
            $script:Offline = $true
            Update-View
        }
    } catch { Log ("tick error: " + $_.Exception.Message) }
})

$form.Add_Shown({
    try { $form.Cursor = [System.Windows.Forms.Cursors]::SizeAll } catch { }
    Apply-PinMode
    $script:Shown = $true
    Refresh-Data
    $timer.Start()
})

$form.Add_FormClosed({
    try { $script:FetchBox['stop'] = $true } catch { }
    try { $timer.Stop(); $timer.Dispose() } catch { }
    try { if ($script:viewBmp) { $script:viewBmp.Dispose() } } catch { }
    try { [System.Windows.Forms.Application]::Exit() } catch { }
    try { if ($script:mutex) { $script:mutex.ReleaseMutex() } } catch { }
})

# ---- 启动 -----------------------------------------------------------------
Fetch-WidgetData
if (-not $script:S.hasSize) {
    $ch0 = $L_HEADH + 1.0 + 4.0 + 6.0
    if (-not $script:Offline -and @($script:Rows).Count -gt 0) {
        foreach ($r in $script:Rows) { $ch0 += Row-H $r }
        $hInit = [Math]::Min(560.0, [Math]::Max(230.0, $ch0))
    } else {
        $hInit = 240.0
    }
    $script:H = [Math]::Round($hInit)
    $script:S.h = [int]$script:H
    $script:S.w = [int][Math]::Round($script:W)
    $script:S.hasSize = $true
    $twN = (Pxi $script:W) + 2 * $script:PadP
    $script:PX = $wa.Right - $twN - 12
    $script:PY = $wa.Top + 10
    Save-Cfg
}
$form.Show()
Apply-PinMode
$script:Shown = $true
Refresh-Data
$timer.Start()
[System.Windows.Forms.Application]::Run($form)
