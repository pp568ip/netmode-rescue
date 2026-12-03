#requires -version 7
<#
  netmode / gui.ps1 —— 单文件界面（离线、无依赖）
  ------------------------------------------------------------
  启动:  pwsh -STA -NoProfile -ExecutionPolicy Bypass -File gui.ps1
  或者双击 桌面的「网络切换」

  它只做三件事:
    1) 展示体检结果(哪一层断了, 为什么, 能不能修)
    2) 两个大按钮切换模式(切前预检, 失败自动回滚)
    3) 一键修复(免提权的直接修; 需要 UAC 的单独弹一次)
#>

param([switch]$Minimized)

$ErrorActionPreference = 'Stop'

# D-07: 统一按 UTF-8 处理控制台与子进程输出。
# 历史事故: 日志里中文全变成 ?，因为捕获子进程输出时按本地 ANSI 代码页解码。
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }$nmRoot = $PSScriptRoot
. (Join-Path $nmRoot 'lib\core.ps1')

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------- 崩溃兜底：任何未捕获异常都写文件，不再弹 .NET 对话框 ----------
[System.Windows.Forms.Application]::SetUnhandledExceptionMode([System.Windows.Forms.UnhandledExceptionMode]::CatchException)
[System.Windows.Forms.Application]::add_ThreadException({
    param($s, $e)
    try {
        $logDir = Join-Path $PSScriptRoot 'logs'
        if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
        $line = "[{0}] {1}`r`n--- STACK ---`r`n{2}`r`n" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $e.Exception.Message, $e.Exception.StackTrace
        Add-Content -Path (Join-Path $logDir 'gui-error.log') -Value $line -Encoding utf8
    } catch { }
})

$diagPs   = Join-Path $nmRoot 'diag.ps1'
$repairPs = Join-Path $nmRoot 'repair.ps1'
$modePs   = Join-Path $nmRoot 'mode.ps1'

# ---------- 配色 ----------
$Pal = @{
    Bg      = [System.Drawing.Color]::FromArgb(16, 21, 28)
    Panel   = [System.Drawing.Color]::FromArgb(23, 30, 39)
    Line    = [System.Drawing.Color]::FromArgb(38, 50, 63)
    Text    = [System.Drawing.Color]::FromArgb(200, 211, 222)
    Dim     = [System.Drawing.Color]::FromArgb(110, 130, 150)
    Ok      = [System.Drawing.Color]::FromArgb(107, 220, 155)
    Warn    = [System.Drawing.Color]::FromArgb(255, 200, 87)
    Bad     = [System.Drawing.Color]::FromArgb(255, 118, 118)
    Blue    = [System.Drawing.Color]::FromArgb(122, 209, 168)
    Accent  = [System.Drawing.Color]::FromArgb(45, 143, 104)
}
$fontUI   = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$fontBig  = New-Object System.Drawing.Font('Microsoft YaHei UI', 15, [System.Drawing.FontStyle]::Bold)
$fontMid  = New-Object System.Drawing.Font('Microsoft YaHei UI', 10.5, [System.Drawing.FontStyle]::Bold)
$fontMono = New-Object System.Drawing.Font('Consolas', 9)

# ---------- 后台任务 ----------
$sync = [hashtable]::Synchronized(@{
    Status    = 'idle'
    JobName   = ''
    Payload   = $null
    Handle    = $null
    PS        = $null
    StartedAt = $null
    Stopping  = $false
    StopAt    = $null
    StuckWarned = $false
})
$script:pendingDiag = $false

function Start-BgTask {
    param([string]$Name, [scriptblock]$Body)

    if ($sync.Status -eq 'running') { return $false }
    $sync.Status  = 'running'
    $sync.JobName = $Name
    $sync.Payload = $null

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.ThreadOptions  = 'ReuseThread'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('nmRoot', $nmRoot)
    $rs.SessionStateProxy.SetVariable('jobArgs', $args)

    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($Body)
    $sync.PS = $ps
    $sync.Handle = $ps.BeginInvoke()
    return $true
}

# ---------- 并发与超时（阶段5）----------
# 原则: ①用户操作优先 ②忙碌时不静默丢弃(记一条待执行，同类只保留最新)
#       ③任何后台任务都有超时，超时强制释放 ④守夜默认只读，不擅自改网络
$global:NMPend = @{ Kind = ''; Arg = '' }
$script:JobTimeout = @{ status = 90; watch = 120; diag = 180; mode = 210; repair = 300; score = 150; fixall = 420 }
# B08: 修改类任务被强制中止后置 true —— 复核过一次真实状态才允许再做修改
$script:NeedRecheck = $false

function Test-CanStart {
    param([string]$Kind, [string]$Arg = '')
    # B08: 修改类任务被强行中止后，实际网络状态未知。在完成一次真实状态复核前，
    # 不再接受任何新的修改类请求（只读的 status/diag 仍然允许）。
    if ($script:NeedRecheck -and ($Kind -in @('mode', 'repair', 'fixall'))) {
        Add-Log ("已拒绝: {0} —— 上一次修改任务是被强制中止的，实际状态未知。" -f $Kind)
        Add-Log '  请先等自动复核完成（或按 F5 刷新状态）确认现在处于什么状态，再操作。'
        return $false
    }
    if ($sync.Status -ne 'running' -and $sync.Status -ne 'stopping') { return $true }
    $global:NMPend.Kind = $Kind
    $global:NMPend.Arg  = $Arg
    Add-Log ("已排队: {0} —— 等当前任务（{1}）跑完自动执行；连点只保留最后一次" -f $Kind, $sync.JobName)
    return $false
}

function Pop-JobResult {
    if ($sync.Status -ne 'running') { return $null }
    if (-not $sync.Handle -or -not $sync.Handle.IsCompleted) { return $null }

    $payload = $sync.Payload
    try { [void]$sync.PS.EndInvoke($sync.Handle) } catch { }
    try { $sync.PS.Dispose() } catch { }
    $sync.PS = $null; $sync.Handle = $null
    $sync.Status = 'idle'
    return $payload
}

# ---------- 窗体 ----------
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
$form = New-Object System.Windows.Forms.Form
$form.Text = 'netmode · 网络模式'

# 本进程是 DPI-unaware，窗口会被系统整体放大。必须按系统缩放折算，
# 否则 1000x720 会被放大成 1500x1080，直接把底部日志区顶出屏幕。
$scale = 1.0
try {
    $appliedDpi = (Get-ItemProperty 'HKCU:\Control Panel\Desktop\WindowMetrics' -Name AppliedDPI -ErrorAction SilentlyContinue).AppliedDPI
    if ($appliedDpi -and $appliedDpi -gt 0) { $scale = $appliedDpi / 96.0 }
} catch { }
$screenW = $wa.Width; $screenH = $wa.Height
$wWin = [Math]::Min(1080, [int](($screenW / $scale) * 0.94))
$hWin = [Math]::Min(760,  [int](($screenH / $scale) * 0.94))
$form.Size = New-Object System.Drawing.Size($wWin, $hWin)
$form.MinimumSize = New-Object System.Drawing.Size(860, 520)
$form.StartPosition = 'CenterScreen'
$form.BackColor = $Pal.Bg
$form.ForeColor = $Pal.Text
$form.Font = $fontUI
$form.TopMost = $false

# 顶部状态区
$pnlTop = New-Object System.Windows.Forms.Panel
$pnlTop.Dock = 'Top'
$pnlTop.Height = 104
$pnlTop.BackColor = $Pal.Panel
$form.Controls.Add($pnlTop)

$lblMode = New-Object System.Windows.Forms.Label
$lblMode.Text = '正在读取状态…'
$lblMode.Font = $fontBig
$lblMode.ForeColor = $Pal.Text
$lblMode.AutoSize = $false
$lblMode.Location = New-Object System.Drawing.Point(18, 14)
$lblMode.Size = New-Object System.Drawing.Size(520, 32)
$pnlTop.Controls.Add($lblMode)

$lblEgress = New-Object System.Windows.Forms.Label
$lblEgress.Text = '出口: —'
$lblEgress.Font = $fontUI
$lblEgress.ForeColor = $Pal.Dim
$lblEgress.AutoSize = $false
$lblEgress.Location = New-Object System.Drawing.Point(20, 50)
$lblEgress.Size = New-Object System.Drawing.Size(700, 22)
$pnlTop.Controls.Add($lblEgress)

$lblHint = New-Object System.Windows.Forms.Label
$lblHint.Text = ''
$lblHint.Font = $fontUI
$lblHint.ForeColor = $Pal.Dim
$lblHint.AutoSize = $false
$lblHint.Location = New-Object System.Drawing.Point(20, 72)
$lblHint.Size = New-Object System.Drawing.Size(700, 22)
$pnlTop.Controls.Add($lblHint)

# 右侧按钮区
$btnVps = New-Object System.Windows.Forms.Button
$btnVps.Text = '切到越南 VPS'
$btnVps.Font = $fontMid
$btnVps.Size = New-Object System.Drawing.Size(170, 40)
$btnVps.Location = New-Object System.Drawing.Point(790, 12)
$btnVps.FlatStyle = 'Flat'
$btnVps.FlatAppearance.BorderColor = $Pal.Accent
$btnVps.BackColor = [System.Drawing.Color]::FromArgb(28, 62, 48)
$btnVps.ForeColor = $Pal.Ok
$btnVps.Cursor = 'Hand'
$pnlTop.Controls.Add($btnVps)

$btnDaily = New-Object System.Windows.Forms.Button
$btnDaily.Text = '切到日常直连'
$btnDaily.Font = $fontMid
$btnDaily.Size = New-Object System.Drawing.Size(170, 40)
$btnDaily.Location = New-Object System.Drawing.Point(790, 56)
$btnDaily.FlatStyle = 'Flat'
$btnDaily.FlatAppearance.BorderColor = $Pal.Line
$btnDaily.BackColor = [System.Drawing.Color]::FromArgb(30, 38, 48)
$btnDaily.ForeColor = $Pal.Text
$btnDaily.Cursor = 'Hand'
$pnlTop.Controls.Add($btnDaily)

# 工具条
$pnlTools = New-Object System.Windows.Forms.Panel
$pnlTools.Dock = 'Top'
$pnlTools.Height = 44
$pnlTools.BackColor = $Pal.Bg
$form.Controls.Add($pnlTools)

function New-ToolButton {
    param([string]$Text, [int]$X, [int]$W = 96)
    $b = New-Object System.Windows.Forms.Button
    $b.Text = $Text
    $b.Size = New-Object System.Drawing.Size($W, 30)
    $b.Location = New-Object System.Drawing.Point($X, 7)
    $b.FlatStyle = 'Flat'
    $b.FlatAppearance.BorderColor = $Pal.Line
    $b.BackColor = [System.Drawing.Color]::FromArgb(27, 35, 45)
    $b.ForeColor = $Pal.Text
    $b.Font = $fontUI
    $b.Cursor = 'Hand'
    $pnlTools.Controls.Add($b)
    return $b
}

$btnDiag     = New-ToolButton '体检 (Ctrl+R)' 12 112
$btnFixAll   = New-ToolButton '一键修复(实验)' 130 100
$btnDetector = New-ToolButton '打开检测页' 228 100
$btnScore    = New-ToolButton '记分数' 334 76
$btnWatch    = New-ToolButton '守夜: 关' 416 78
$btnLedger   = New-ToolButton '台账' 500 56
$btnStatus   = New-ToolButton '刷新状态' 562 84

$lblBusy = New-Object System.Windows.Forms.Label
$lblBusy.Text = ''
$lblBusy.Font = $fontUI
$lblBusy.ForeColor = $Pal.Warn
$lblBusy.AutoSize = $false
$lblBusy.Location = New-Object System.Drawing.Point(650, 13)
$lblBusy.Size = New-Object System.Drawing.Size(380, 20)
$pnlTools.Controls.Add($lblBusy)

# 体检表格
$dgv = New-Object System.Windows.Forms.DataGridView
$dgv.Dock = 'Fill'
$dgv.AllowUserToAddRows = $false
$dgv.AllowUserToDeleteRows = $false
$dgv.ReadOnly = $true
$dgv.RowHeadersVisible = $false
$dgv.SelectionMode = 'FullRowSelect'
$dgv.MultiSelect = $false
$dgv.AutoSizeColumnsMode = 'None'
$dgv.ScrollBars = 'Vertical'
$dgv.BorderStyle = 'None'
$dgv.CellBorderStyle = 'SingleHorizontal'
$dgv.BackgroundColor = $Pal.Bg
$dgv.GridColor = $Pal.Line
$dgv.EnableHeadersVisualStyles = $false
$dgv.ColumnHeadersHeight = 28
$dgv.RowTemplate.Height = 26

$dgv.DefaultCellStyle.BackColor = $Pal.Bg
$dgv.DefaultCellStyle.ForeColor = $Pal.Text
$dgv.DefaultCellStyle.SelectionBackColor = [System.Drawing.Color]::FromArgb(33, 45, 58)
$dgv.DefaultCellStyle.SelectionForeColor = $Pal.Text
$dgv.ColumnHeadersDefaultCellStyle.BackColor = $Pal.Panel
$dgv.ColumnHeadersDefaultCellStyle.ForeColor = $Pal.Dim
$dgv.ColumnHeadersDefaultCellStyle.Font = $fontUI
$dgv.ColumnHeadersDefaultCellStyle.SelectionBackColor = $Pal.Panel

foreach ($col in @(
    @{ n = '';        w = 30;  r = $false },
    @{ n = '层';      w = 62;  r = $false },
    @{ n = '项目';    w = 122; r = $false },
    @{ n = '状态说明'; w = 480; r = $true; fill = $true },
    @{ n = '修复动作'; w = 110; r = $true }
)) {
    $colObj = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
    $colObj.HeaderText = $col.n
    $colObj.Width = $col.w
    if ($col.fill) { $colObj.AutoSizeMode = 'Fill' }
    $colObj.ReadOnly = $col.r
    $colObj.SortMode = 'NotSortable'
    [void]$dgv.Columns.Add($colObj)
}

# 日志区
$script:txtLog = New-Object System.Windows.Forms.TextBox
$txtLog.Multiline = $true
$txtLog.ScrollBars = 'Vertical'
$txtLog.Dock = 'Bottom'
$txtLog.Height = 132
$txtLog.BackColor = [System.Drawing.Color]::FromArgb(12, 16, 22)
$txtLog.ForeColor = $Pal.Dim
$txtLog.BorderStyle = 'None'
$txtLog.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
$txtLog.ReadOnly = $true

$split = New-Object System.Windows.Forms.SplitContainer
$split.Dock = 'Fill'
$split.Orientation = 'Horizontal'
$split.BackColor = $Pal.Line
$split.SplitterWidth = 1
$split.Panel1.BackColor = $Pal.Bg
$split.Panel2.BackColor = $Pal.Bg
$split.Panel1.Controls.Add($dgv)
$split.Panel2.Controls.Add($txtLog)
$split.FixedPanel = 'Panel2'
$split.Panel2MinSize = 130

# 注意: Dock 顺序 —— Fill 必须最后加
$form.Controls.Add($split)
$form.Controls.Add($pnlTools)
$form.Controls.Add($pnlTop)

# ---------- 全局 UI 引用（事件回调里必须走 global，脚本级变量在 .NET 回调作用域里取不到）----------
$global:NMP = $Pal
$global:NMU = @{
    Root       = $nmRoot
    Log        = $txtLog
    Grid       = $dgv
    Busy       = $lblBusy
    LblMode    = $lblMode
    LblEgress  = $lblEgress
    LblHint    = $lblHint
    WatchBtn   = $btnWatch
    Buttons    = @($btnVps, $btnDaily, $btnDiag, $btnFixAll, $btnDetector, $btnStatus, $btnLedger, $btnWatch)
}

# ---------- UI 辅助 ----------
# 守夜（watchdog）状态：只在越南模式下持续监控，出口跑偏自动切回
# 前缀 $global: 是必须的 —— .NET 事件回调里的 scriptblock 取不到脚本级局部变量（踩过）
$global:NMWatch = @{ On = $false; Timer = $null; LastFix = [datetime]::MinValue; LastPortalWarn = [datetime]::MinValue; LastOkLog = [datetime]::MinValue; LastAlert = [datetime]::MinValue }

function Get-WatchOnState {
    $wf = Join-Path $global:NMU.Root 'watch-state.json'
    if (-not (Test-Path $wf)) { return $false }
    try { return [bool]((Get-Content $wf -Raw | ConvertFrom-Json).on) } catch { return $false }
}

function Set-WatchOnState {
    param([bool]$On)
    $wf = Join-Path $global:NMU.Root 'watch-state.json'
    @{ on = $On; at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') } | ConvertTo-Json -Compress | Set-Content $wf -Encoding utf8
}

function Update-WatchButton {
    $b = $global:NMU.WatchBtn
    if (-not $b) { return }
    $on = $global:NMWatch.On
    $b.Text = if ($on) { '守夜: 开' } else { '守夜: 关' }
    $b.ForeColor = if ($on) { $global:NMP.Ok } else { $global:NMP.Dim }
    $b.FlatAppearance.BorderColor = if ($on) { $global:NMP.Ok } else { $global:NMP.Line }
}

function Add-Log {
    param([string]$Text)
    try {
        $ts = (Get-Date).ToString('HH:mm:ss')
        $line = "[$ts] $Text"
        $tb = $global:NMU.Log
        if ($tb) {
            $tb.AppendText($line + "`r`n")
            $tb.SelectionStart = $tb.Text.Length
            $tb.ScrollToCaret()
        }
        $traceDir = Join-Path $PSScriptRoot 'logs'
        if (-not (Test-Path $traceDir)) { New-Item -ItemType Directory -Force -Path $traceDir | Out-Null }
        Add-Content -Path (Join-Path $traceDir 'gui-trace.log') -Value $line -Encoding utf8
    } catch {
        try { Add-Content -Path (Join-Path $PSScriptRoot 'logs\gui-trace.log') -Value ("[LOGFAIL] " + $_.Exception.Message) -Encoding utf8 } catch { }
    }
}

function Set-Busy {
    param([string]$Text)
    if ($global:NMU.Busy) { $global:NMU.Busy.Text = $Text }
    $enabled = [string]::IsNullOrEmpty($Text)
    foreach ($b in $global:NMU.Buttons) {
        if ($b) { $b.Enabled = $enabled }
    }
    [System.Windows.Forms.Application]::DoEvents()
}

function Update-StatusBar {
    param($Payload)
    if (-not $Payload) { return }
    $modeText = switch ($Payload.Mode) {
        'vps'    { '越南 VPS 模式' }
        'hys'    { '越南 VPS 模式(备用线)' }
        'daily'  { '日常直连模式' }
        'direct' { '日常直连模式' }
        'off'    { '日常直连模式' }
        'normal' { '日常直连模式' }
        ''       { '模式未设置' }
        default  { '未知模式' }
    }
    # 阶段2: 模式标签必须带上"是否验证过"，因为"模式说 vps"和"实际是 vps"是两件事
    if ($Payload.State) { $modeText = "$modeText · $($Payload.State)" }
    if ($global:NMU.LblMode) {
        $global:NMU.LblMode.Text = $modeText
        $global:NMU.LblMode.ForeColor = switch ($Payload.State) {
            '已验证' { if ($Payload.Mode -eq 'vps') { $global:NMP.Ok } else { $global:NMP.Text } }
            '切换中' { $global:NMP.Warn }
            '不一致' { $global:NMP.Bad }
            '无法确认' { $global:NMP.Warn }
            default  { $global:NMP.Dim }
        }
    }

    if ($global:NMU.LblEgress) {
        if ($Payload.Egress) {
            $global:NMU.LblEgress.Text = "出口: $($Payload.Egress)"
            $global:NMU.LblEgress.ForeColor = if ($Payload.Good) { $global:NMP.Ok } else { $global:NMP.Warn }
        } else {
            $global:NMU.LblEgress.Text = '出口: 探测失败'
            $global:NMU.LblEgress.ForeColor = $global:NMP.Bad
        }
    }
    if ($global:NMU.LblHint) { $global:NMU.LblHint.Text = $Payload.Hint }
}

function Fill-Grid {
    param($Items)
    $global:NMU.Grid.Rows.Clear()
    foreach ($it in $Items) {
        $mark = switch ($it.Status) { 'ok' { '●' } 'warn' { '▲' } 'bad' { '■' } 'skip' { '○' } }
        $idx = $global:NMU.Grid.Rows.Add($mark, $it.Layer, $it.Name, $it.Message, $it.Repair)
        $row = $global:NMU.Grid.Rows[$idx]
        $color = switch ($it.Status) {
            'ok'   { $global:NMP.Ok }
            'warn' { $global:NMP.Warn }
            'bad'  { $global:NMP.Bad }
            'skip' { $global:NMP.Dim }
        }
        $row.DefaultCellStyle.ForeColor = $color
        $tip = [string]$it.Message
        if ($it.Hint) { $tip = $tip + [Environment]::NewLine + [Environment]::NewLine + $it.Hint }
        $row.Cells[3].ToolTipText = $tip
        $row.Cells[2].ToolTipText = [string]$it.Name
        $row.Tag = $it
    }
}

# ---------- 事件 ----------
function Request-Diag {
    param([string]$Expect = 'auto')
    if (-not (Test-CanStart -Kind 'diag' -Arg 'auto')) { return }
    Set-Busy '体检中…'
    Add-Log "开始体检 (目标: $Expect)"
    $body = {
        param($expect)
        try {
            $out = & (Join-Path $nmRoot 'diag.ps1') -Json -Expect $expect 2>&1 | Out-String
            $sync.Payload = @{ Kind = 'diag'; Json = $out }
        } catch {
            $sync.Payload = @{ Kind = 'diag'; Error = $_.Exception.Message }
        }
    }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('nmRoot', $nmRoot)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($body.ToString()).AddParameter('expect', $Expect)
    $sync.Status = 'running'; $sync.JobName = 'diag'; $sync.Payload = $null
    $sync.PS = $ps
    $sync.Handle = $ps.BeginInvoke()
}

function Request-Mode {
    param([string]$Target)
    if (-not (Test-CanStart -Kind 'mode' -Arg $Target)) { return }
    Set-Busy "切换到 $(if ($Target -eq 'vps') { '越南 VPS' } else { '日常直连' })…"
    Add-Log "切换模式 -> $Target"
    $body = {
        param($target)
        try {
            # 走 -Json：人类可读输出已静音，stdout 只有一行 NETMODE_RESULT
            $lines = @()
            & (Join-Path $nmRoot 'mode.ps1') $target -Json 2>&1 | ForEach-Object { $lines += "$_" }
            $sync.Payload = @{ Kind = 'mode'; Lines = $lines; Target = $target }
        } catch {
            $sync.Payload = @{ Kind = 'mode'; Error = $_.Exception.Message }
        }
    }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('nmRoot', $nmRoot)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($body.ToString()).AddParameter('target', $Target)
    $sync.Status = 'running'; $sync.JobName = 'mode'; $sync.Payload = $null
    $sync.PS = $ps
    $sync.Handle = $ps.BeginInvoke()
}

function Request-Score {
    if (-not (Test-CanStart -Kind 'score')) { return }
    Set-Busy '读检测页分数…'
    Add-Log '读检测页分数（读不到会自动用调试端口打开检测页）'
    $body = {
        try {
            $out = & (Join-Path $nmRoot 'score.ps1') -Json 2>&1 | Out-String
            $sync.Payload = @{ Kind = 'score'; Json = $out }
        } catch {
            $sync.Payload = @{ Kind = 'score'; Error = $_.Exception.Message }
        }
    }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('nmRoot', $nmRoot)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($body.ToString())
    $sync.Status = 'running'; $sync.JobName = 'score'; $sync.Payload = $null
    $sync.PS = $ps
    $sync.Handle = $ps.BeginInvoke()
}

function Request-Repair {
    param([string]$Action)
    if (-not (Test-CanStart -Kind 'repair' -Arg $Action)) { return }
    if (-not $Action) { Add-Log '这一项没有自动修复动作，需要人工处理'; return }
    Set-Busy "修复: $Action…"
    Add-Log "执行修复 -> $Action"
    $body = {
        param($action)
        try {
            $out = & (Join-Path $nmRoot 'repair.ps1') -Action $action 2>&1 | Out-String
            $sync.Payload = @{ Kind = 'repair'; Text = $out; Action = $action }
        } catch {
            $sync.Payload = @{ Kind = 'repair'; Error = $_.Exception.Message }
        }
    }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('nmRoot', $nmRoot)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($body.ToString()).AddParameter('action', $Action)
    $sync.Status = 'running'; $sync.JobName = 'repair'; $sync.Payload = $null
    $sync.PS = $ps
    $sync.Handle = $ps.BeginInvoke()
}

function Request-Status {
    if (-not (Test-CanStart -Kind 'status')) { return }
    Set-Busy '读取状态…'
    $body = {
        try {
            . (Join-Path $nmRoot 'lib\core.ps1')
            # 阶段2: 状态不再以 state.json 为唯一依据。四层分开取:
            #   期望态(desired) -> 程序态(锁) -> 系统事实(Test-ModeAssert 采集) -> 验证态(verdict)
            $lk  = Get-NetLock
            $doc = Get-StateDoc
            $desired = ''
            try { $desired = Get-Desired } catch { }
            $target = if ($desired -in @('vps', 'hys')) { 'vps' } elseif ($desired -eq 'daily') { 'daily' } else { $null }
            $v = $null
            if ($target) { try { $v = Test-ModeAssert -Target $target } catch { } }
            $vf = $null; try { $vf = Get-LastVerified } catch { }

            $state = '未知'
            if ($lk.Locked) { $state = '切换中' }
            elseif (-not $target) { $state = '未知' }
            elseif (-not $v) { $state = '无法确认' }
            elseif ($v.Verdict -eq 'verified') { $state = '已验证' }
            elseif ($v.Verdict -eq 'mismatch') { $state = '不一致' }
            else { $state = '无法确认' }

            $f = if ($v) { $v.Facts } else { $null }
            $bad = ''
            if ($v -and $v.Items) { $bad = ((@($v.Items | Where-Object { $_.State -in @('bad', 'unknown') }) | ForEach-Object { $_.Name }) -join '、') }
            $sync.Payload = @{
                Kind       = 'status'
                State      = $state
                Mode       = $desired
                Verdict    = if ($v) { $v.Verdict } else { 'unknown' }
                Reason     = if ($v) { $v.Reason } else { '' }
                BadList    = $bad
                LockOwner  = if ($lk.Locked) { $lk.Owner } else { '' }
                Node       = if ($f) { $f.Global } else { $null }
                ProxyOwner = if ($f) { $f.ProxyOwner } else { $null }
                Egress     = if ($f -and $f.EgressIp) { $f.EgressIp } else { $null }
                EgressIp   = if ($f) { $f.EgressIp } else { $null }
                ExpectVn   = $script:NM.ExpectVn
                Good       = ($state -eq '已验证')
                Hint       = ("状态={0}  期望={1}  上次验证={2}  GLOBAL={3}  TUN={4}  系统代理={5}  出口={6}" -f `
                             $state, $(if ($desired) { $desired } else { '未设置' }), `
                             $(if ($vf) { "{0}@{1}" -f $vf.mode, $vf.at } else { '无' }), `
                             $(if ($f) { $f.Global } else { '?' }), `
                             $(if ($f) { if ($f.TunEnable) { '开' } else { '关' } } else { '?' }), `
                             $(if ($f) { if ($f.ProxyOn) { $f.ProxyOwner } else { '关' } } else { '?' }), `
                             $(if ($f -and $f.EgressIp) { $f.EgressIp } else { '探测失败' }))
            }
        } catch {
            $sync.Payload = @{ Kind = 'status'; Error = $_.Exception.Message }
        }
    }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('nmRoot', $nmRoot)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($body.ToString())
    $sync.Status = 'running'; $sync.JobName = 'status'; $sync.Payload = $null
    $sync.PS = $ps
    $sync.Handle = $ps.BeginInvoke()
}

# 守夜巡检：只在 vps 模式下动作；不调 Set-Busy，避免每次 tick 把按钮闪成禁用
function Request-Watch {
    if (-not (Test-CanStart -Kind 'watch')) { return }
    $body = {
        try {
            . (Join-Path $nmRoot 'lib\core.ps1')
            $st = Get-State
            if ($st -ne 'vps') {
                $sync.Payload = @{ Kind = 'watch'; Skip = 'not-vps'; Mode = $st }
                return
            }
            $proxy = Get-SysProxyState
            $eg = Get-LiveEgress
            # 阶段4/5: 不再用「204 探测不是 204 就是校园网」这种单点判定。
            # 走分层探测 + 归因，归因不出来就承认未知，绝不硬套校园网。
            $ex = $null
            try {
                $layers = Get-ConnectivityLayers
                $ex = Resolve-EgressCause -Layers $layers
            } catch {
                $ex = [pscustomobject]@{ Verdict = 'unknown'; Layer = 'probe'; Detail = $_.Exception.Message }
            }
            $sync.Payload = @{
                Kind        = 'watch'
                Skip        = ''
                Mode        = $st
                Cause       = $ex.Verdict
                CauseLayer  = $ex.Layer
                CauseDetail = $ex.Detail
                PortalBad   = ($ex.Verdict -in @('portal', 'portal-suspect'))
                CauseUnknown= ($ex.Verdict -eq 'unknown')
                EgressBad   = (($ex.Verdict -ne 'ok') -or ((-not $eg) -or ($eg.Ip -ne $script:NM.ExpectVn)))
                EgressText  = if ($eg) { Format-Egress $eg } else { '探测失败' }
                EgressIp    = if ($eg) { $eg.Ip } else { '' }
                ProxyBad    = (-not ($proxy.Enabled -and $proxy.Owner -eq 'clash'))
                ProxyText   = if ($proxy.Enabled) { $proxy.Server } else { '关' }
            }
        } catch {
            $sync.Payload = @{ Kind = 'watch'; Error = $_.Exception.Message }
        }
    }
    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('nmRoot', $nmRoot)
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript($body.ToString())
    $sync.Status = 'running'; $sync.JobName = 'watch'; $sync.Payload = $null
    $sync.PS = $ps
    $sync.Handle = $ps.BeginInvoke()
}

# ---------- 按钮行为 ----------
$btnVps.Add_Click({ Request-Mode 'vps' })
$btnDaily.Add_Click({ Request-Mode 'daily' })
$btnDiag.Add_Click({ Request-Diag 'auto' })
$btnStatus.Add_Click({ Request-Status })
$btnDetector.Add_Click({ Start-Process 'https://ip.net.coffee/claude' | Out-Null })
$btnScore.Add_Click({ Request-Score })

# ---------- 守夜定时器（替代已废弃的 watch-vn.ps1）----------
# 原 watch-vn.ps1 的毛病：不看当前模式，日常模式下也会每 3 分钟把网络切回越南。
# 这里加了三道约束：①只在 state=vps 时动作 ②Portal 掉认证只报警不自动切（切了也没用）
# ③同一类故障 3 分钟内不重复动手
$watchTimer = New-Object System.Windows.Forms.Timer
$watchTimer.Interval = 60000
$watchTimer.Add_Tick({
    try {
        if (-not $global:NMWatch.On) { return }
        Request-Watch
    } catch {
        try { Add-Log "守夜巡检异常: $($_.Exception.Message)" } catch { }
    }
})
$global:NMWatch.Timer = $watchTimer

$btnWatch.Add_Click({
    $global:NMWatch.On = -not $global:NMWatch.On
    Set-WatchOnState $global:NMWatch.On
    Update-WatchButton
    if ($global:NMWatch.On) {
        $global:NMWatch.Timer.Start()
        Add-Log '守夜已开 —— 只在越南模式下生效：出口跑偏自动切回；校园网掉认证只报警不瞎切'
    } else {
        $global:NMWatch.Timer.Stop()
        Add-Log '守夜已关'
    }
})

$btnFixAll.Add_Click({
    $bad = @($dgv.Rows | Where-Object { $_.Tag -and $_.Tag.Status -eq 'bad' })
    if ($bad.Count -eq 0) {
        Add-Log '当前没有 bad 项。先点「体检」看一遍'
        [void][System.Windows.Forms.MessageBox]::Show('体检表里没有 bad 项，不需要修。', 'netmode', 'OK', 'Information')
        return
    }
    $acts = @($bad | ForEach-Object { $_.Tag.Repair } | Where-Object { $_ } | Select-Object -Unique)
    if ($acts.Count -eq 0) {
        Add-Log '所有 bad 项都需要人工处理（没有对应修复动作）'
        [void][System.Windows.Forms.MessageBox]::Show("这些项需要人工看：`r`n" + (($bad | ForEach-Object { $_.Tag.Name }) -join "`r`n"), 'netmode', 'OK', 'Warning')
        return
    }
    $msg = "将依次执行：`r`n  " + ($acts -join "`r`n  ") + "`r`n`r`n其中需要管理员权限的会弹一次 UAC。继续？"
    $r = [System.Windows.Forms.MessageBox]::Show($msg, '一键修复', 'YesNo', 'Question')
    if ($r -ne 'Yes') { return }
    Add-Log ('一键修复: ' + ($acts -join ', '))
    Set-Busy '一键修复中…'
    $body = {
        param($actList)
        try {
            $out = & (Join-Path $nmRoot 'repair.ps1') -FixAll -Yes 2>&1 | Out-String
            $sync.Payload = @{ Kind = 'fixall'; Text = $out }
        } catch { $sync.Payload = @{ Kind = 'fixall'; Error = $_.Exception.Message } }
    }
    $rs = [runspacefactory]::CreateRunspace(); $rs.ApartmentState = 'MTA'; $rs.Open()
    $rs.SessionStateProxy.SetVariable('sync', $sync)
    $rs.SessionStateProxy.SetVariable('nmRoot', $nmRoot)
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript($body.ToString()).AddParameter('actList', $acts)
    $sync.Status = 'running'; $sync.JobName = 'fixall'; $sync.Payload = $null
    $sync.PS = $ps; $sync.Handle = $ps.BeginInvoke()
})

$btnLedger.Add_Click({
    $led = Join-Path $nmRoot 'logs\ledger.csv'
    if (-not (Test-Path $led)) { Add-Log '台账还没有记录'; return }
    $rows = @(Get-Content $led -Encoding utf8 | Select-Object -Last 30)
    $txt = ($rows -join "`r`n")
    $f2 = New-Object System.Windows.Forms.Form
    $f2.Text = '台账（最近 30 条）'
    $f2.Size = New-Object System.Drawing.Size(820, 460)
    $f2.StartPosition = 'CenterParent'
    $f2.BackColor = $Pal.Bg
    $tb = New-Object System.Windows.Forms.TextBox
    $tb.Multiline = $true; $tb.ScrollBars = 'Both'; $tb.Dock = 'Fill'
    $tb.Font = $fontMono; $tb.ReadOnly = $true
    $tb.BackColor = [System.Drawing.Color]::FromArgb(12, 16, 22)
    $tb.ForeColor = $Pal.Text
    $tb.Text = $txt
    $f2.Controls.Add($tb)
    [void]$f2.ShowDialog($form)
})

# 双击某一行 = 执行该行的修复动作
$dgv.Add_CellDoubleClick({
    param($sender, $e)
    if ($e.RowIndex -lt 0) { return }
    $it = $dgv.Rows[$e.RowIndex].Tag
    if (-not $it) { return }
    if (-not $it.Repair) {
        Add-Log "「$($it.Name)」没有自动修复动作。$($it.Hint)"
        return
    }
    Add-Log "「$($it.Name)」-> $($it.Repair)"
    Request-Repair $it.Repair
})

# 快捷键
$form.KeyPreview = $true
$form.Add_KeyDown({
    param($sender, $e)
    if ($e.Control -and $e.KeyCode -eq 'R') { Request-Diag 'auto'; $e.Handled = $true }
    if ($e.KeyCode -eq 'F5') { Request-Status; $e.Handled = $true }
})

# ---------- 轮询 ----------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 350
$timer.Add_Tick({
  try {
    # ---- 超时看门狗: 任何后台任务都不许无限挂住 ----
    if ($sync.Status -eq 'running') {
      if (-not $sync.StartedAt) { $sync.StartedAt = Get-Date }
      $lim = [int]($script:JobTimeout[$sync.JobName])
      if ($lim -le 0) { $lim = 180 }
      if (((Get-Date) - $sync.StartedAt).TotalSeconds -gt $lim) {
        $jn = $sync.JobName
        $wasModify = ($jn -in @('mode', 'repair', 'fixall'))
        # B08: Stop() 是同步阻塞调用，会把 GUI 一起卡住 —— 改用 BeginStop 异步停止，
        # 真正的 Dispose 放到下面的 'stopping' 状态里，等 Runspace 真的停下再做。
        try { if ($sync.PS) { $null = $sync.PS.BeginStop($null, $null) } } catch { }
        $sync.Status = 'stopping'; $sync.Stopping = $true; $sync.StopAt = Get-Date; $sync.StartedAt = $null
        Set-Busy ''
        Add-Log "任务 $jn 超过 $lim 秒没结束，已请求强制中止。"
        if ($wasModify) {
          # 修改类任务被中途打断 = 网络可能停在中间态：清空排队请求，强制先复核
          $global:NMPend.Kind = ''; $global:NMPend.Arg = ''
          $script:NeedRecheck = $true
          Add-Log '  这是一次网络修改任务：排队中的请求已全部清除，复核完成前不会执行任何修改。'
        }
      }
    } else {
      $sync.StartedAt = $null
    }

    # ---- B08: 等被中止的 Runspace 真正停下来，再释放并复核 ----
    if ($sync.Status -eq 'stopping') {
      $st = ''
      try { if ($sync.PS) { $st = [string]$sync.PS.Runspace.RunspaceStateInfo.State } } catch { $st = 'Unknown' }
      if ($st -in @('Stopped', 'Closed', 'Broken', 'None', '')) {
        try { if ($sync.PS) { $sync.PS.Dispose() } } catch { }
        $sync.PS = $null; $sync.Handle = $null; $sync.Status = 'idle'
        $sync.Stopping = $false; $sync.StopAt = $null; $sync.StuckWarned = $false
        Add-Log '被中止的后台任务已完全停止，资源已释放。'
        if ($script:NeedRecheck) { Add-Log '正在复核实际网络状态…'; Request-Status }
      } elseif ($sync.StopAt -and ((Get-Date) - $sync.StopAt).TotalSeconds -gt 8) {
        # C02：8 秒还没停 = 卡在系统调用里。这里绝对不能把状态放回 idle ——
        #   1) 旧任务还活着，随时可能继续改网络；放回 idle 就等于允许新任务进来跟它同时改。
        #   2) 覆盖 $sync.PS / $sync.Handle 会丢掉唯一能确认它死活的引用。
        #   3) 一次只读状态刷新成功，也不能证明那个修改任务结束了。
        # 所以：保持 stopping（Test-CanStart 已经把 stopping 当忙），只提示，不改状态。
        if (-not $sync.StuckWarned) {
          $sync.StuckWarned = $true
          Add-Log '后台任务 8 秒内没有停下来，可能卡在系统调用里。'
          Add-Log '  修改功能已锁定：在确认它真的结束之前，不接受任何切换 / 修复请求。'
          Add-Log '  请这样处理：先关掉本窗口 → 运行 rescue.cmd（默认只读检查）看真实状态'
          Add-Log '             → 需要时用任务管理器结束残留的 pwsh 进程再重新打开本程序。'
        }
      }
      return
    }

    $payload = Pop-JobResult
    if (-not $payload) {
      # ---- 空闲时执行排队动作（只保留最新一条，不排过时命令）----
      if ($sync.Status -ne 'running' -and $global:NMPend.Kind) {
        $pk = $global:NMPend.Kind; $pa = $global:NMPend.Arg
        $global:NMPend.Kind = ''; $global:NMPend.Arg = ''
        Add-Log "执行排队动作: $pk $pa"
        switch ($pk) {
          'diag'   { Request-Diag 'auto' }
          'mode'   { Request-Mode $pa }
          'repair' { Request-Repair $pa }
          'score'  { Request-Score }
          'status' { Request-Status }
        }
      }
      return
    }

    Set-Busy ''
    $kind = $payload.Kind

    if ($payload.Error) {
        Add-Log "出错: $($payload.Error)"
        return
    }

    switch ($kind) {
        'status' {
            Update-StatusBar $payload
            Add-Log "状态: $($payload.Hint)"
            # B08: 已经拿到一次真实状态复核结果 → 解除"禁止修改"门禁
            if ($script:NeedRecheck) {
                $script:NeedRecheck = $false
                Add-Log '复核完成：现在可以对网络做修改了。'
            }
        }
        'diag' {
            try {
                $obj = $payload.Json | ConvertFrom-Json
                Fill-Grid $obj.Items
                $s = $obj.summary
                Add-Log ("体检完成: ok={0} warn={1} bad={2}" -f $s.ok, $s.warn, $s.bad)
                if ($s.bad -eq 0) { Add-Log '结构层面全绿。最后以检测页实际显示为准（点「打开检测页」）' }
                else { Add-Log ('待处理: ' + (($obj.Items | Where-Object { $_.Status -eq 'bad' } | ForEach-Object { $_.Name }) -join ', ')) }
            } catch {
                Add-Log "解析体检结果失败: $($_.Exception.Message)"
            }
            Request-Status
        }
        'mode' {
            if ($payload.Error) { Add-Log ("切换执行出错: " + $payload.Error); Request-Status; return }
            $json = $null
            foreach ($l in @($payload.Lines)) {
                $t = "$l"
                if ($t -match 'NETMODE_RESULT\s+(\{.*\})\s*$') {
                    try { $json = $Matches[1] | ConvertFrom-Json } catch { }
                } elseif ($t.Trim()) {
                    Add-Log ('  ' + $t.TrimEnd())
                }
            }
            if ($json) {
                switch ("$($json.verdict)") {
                    'verified' { Add-Log '切换成功：已复核三项开关与出口，全部对上' }
                    'blocked'  { Add-Log ('未切换：预检阻断 —— ' + $json.reason) }
                    'busy'     { Add-Log '未切换：另一个操作正在进行，等它跑完再试' }
                    'aborted'  { Add-Log ('已中止并回滚 —— ' + $json.reason) }
                    'mismatch' { Add-Log ('切换后复核未通过 —— ' + $json.reason) }
                    'unknown'  { Add-Log ('切换已执行，但关键项无法确认 —— ' + $json.reason) }
                    'error'    { Add-Log ('执行出错 —— ' + $json.reason) }
                    default    { Add-Log ("结果: $($json.verdict)  $($json.reason)") }
                }
                foreach ($b in @($json.bad)) { if ($b) { Add-Log ('  不符: ' + $b) } }
                # V3.2/F04：能确认是权限问题就必须说清楚 —— 不许让用户以为"网络坏了"。
                if ($json.needsAdmin) {
                    Add-Log '这条失败的真正原因是权限不足，不是网络故障。'
                    Add-Log '启用被禁用的隧道网卡必须管理员：请关掉本窗口，双击 netfix.cmd（或用 rescue-admin.cmd），再执行一次同样的切换。'
                }
                if ($json.rollback) {
                    Add-Log ("  回滚: ok={0} 结果={1} 来源={2}" -f $json.rollback.ok, $json.rollback.verdict, $json.rollback.source)
                }
            } else {
                Add-Log '没拿到结构化结果，以上方原始输出为准'
            }
            Request-Status
        }
        'repair' {
            foreach ($line in ($payload.Text -split "`r?`n")) {
                if ($line.Trim()) { Add-Log $line.TrimEnd() }
            }
            Request-Diag 'auto'
        }
        'score' {
            try {
                $o = $payload.Json | ConvertFrom-Json
                $tag = if ($o.Score -ge 80) { '达标' } else { '未达标' }
                Add-Log ("检测页: {0} 分 {1} / 高危 {2} / {3} —— {4}" -f $o.Score, $o.Verdict, $o.Risk, $o.Ip, $tag)
                Add-Log ("  地区 {0} · 时区 {1} · 语言 {2} · DNS {3} · WebRTC {4}" -f $o.RegionOk, $o.TzOk, $o.LangOk, $o.DnsLeak, $o.RtcLeak)
                Add-Log '  已记入 logs\score.csv（点「台账」旁边的历史可看趋势）'
            } catch {
                Add-Log "读分数失败: $($_.Exception.Message)"
            }
        }
        'fixall' {
            foreach ($line in ($payload.Text -split "`r?`n")) {
                if ($line.Trim()) { Add-Log $line.TrimEnd() }
            }
            Request-Diag 'auto'
        }
        'watch' {
            $now = Get-Date
            if ($payload.Skip) {
                # 非越南模式，静默（这正是原 watch-vn.ps1 最该有却没有的判断）
            } elseif ($payload.PortalBad -or $payload.ProxyBad -or $payload.EgressBad -or $payload.CauseUnknown) {
                # 阶段5: 守夜默认只读 —— 只报告，不擅自改网络。要不要修由用户点按钮决定。
                # 理由: 主动改网络这件事，判定一错就会把可用的网络改坏(历史上真发生过)。
                if (($now - $global:NMWatch.LastAlert).TotalMinutes -ge 15) {
                    $global:NMWatch.LastAlert = $now
                    $tags = @()
                    if ($payload.Cause) { $tags += ("归因={0}@{1}" -f $payload.Cause, $payload.CauseLayer) }
                    if ($payload.ProxyBad) { $tags += ("系统代理={0}" -f $payload.ProxyText) }
                    $tags += ("出口={0}" -f $payload.EgressText)
                    Add-Log ("⚠ 守夜告警（只报告，未自动修改）: " + ($tags -join '  |  '))
                    if ($payload.CauseDetail) { Add-Log ("  说明: {0}" -f $payload.CauseDetail) }
                    Add-Log '  要修就点「一键修复」/「切到越南 VPS」/ 跑紧急恢复；守夜不会自己动网络。'
                    Set-Busy '守夜: 发现异常（未自动修复）'
                }
            } else {
                # 一切正常：静默，但每 30 分钟留一行心跳，证明守夜还活着
                if (($now - $global:NMWatch.LastOkLog).TotalMinutes -ge 30) {
                    $global:NMWatch.LastOkLog = $now
                    Add-Log ("守夜巡检正常：出口 {0}" -f $payload.EgressText)
                }
            }
        }
    }
  } catch {
    try { Add-Log "界面内部错误: $($_.Exception.Message)" } catch { }
  }
})

# 一次性首检定时器（必须是脚本级，脚本块里的局部变量在回调作用域里取不到）
$firstDiagTimer = New-Object System.Windows.Forms.Timer
$firstDiagTimer.Interval = 2500
$firstDiagTimer.Add_Tick({
  try {
    $firstDiagTimer.Stop()
    Request-Diag 'auto'
  } catch {
    try { Add-Log "首检失败: $($_.Exception.Message)" } catch { }
  }
})

# ---------- 启动 ----------
$form.Add_Shown({
    Start-Sleep -Milliseconds 120
    Add-Log 'netmode 就绪。双击表格任意一行 = 执行该行的修复动作'
    $headline = if ($Minimized) { '后台自检' } else { '就绪' }
    Add-Log $headline
    $split.SplitterDistance = [Math]::Max(220, $split.Height - 150)
    if (Get-WatchOnState) {
        $global:NMWatch.On = $true
        $global:NMWatch.Timer.Start()
        Add-Log '守夜: 上次是开着的，已自动恢复'
    }
    Update-WatchButton
    Request-Status
    $timer.Start()
    $firstDiagTimer.Start()
})

$form.Add_FormClosing({
    $timer.Stop()
    $firstDiagTimer.Stop()
    if ($global:NMWatch.Timer) { $global:NMWatch.Timer.Stop() }
    # B08: 关窗时也不能用同步的 Runspace.Stop() —— 后台任务可能正卡在一个网络调用上，
    # 同步停在此时会把窗口一起钉住，用户以为程序挂了，就又去点别的入口。
    # 这里改用 BeginStop 请求停止后立即返回；本进程马上退出，残留线程随进程一起结束。
    if ($sync.Status -eq 'running' -or $sync.Status -eq 'stopping') {
        try { if ($sync.PS) { $null = $sync.PS.BeginStop($null, $null) } } catch { }
        try { if ($sync.PS) { $sync.PS.Dispose() } } catch { }
        $sync.PS = $null; $sync.Handle = $null; $sync.Status = 'idle'
    }
})

[void]$form.ShowDialog()










