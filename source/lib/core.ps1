#requires -version 7
<#
  netmode / lib / core.ps1  —— 函数库（只定义，不执行动作）
  ------------------------------------------------------------
  被 mode.ps1 / diag.ps1 / repair.ps1 / gui.ps1 共同 dot-source。

  设计原则:
    1) 不动 TUN 的真实开关语义 —— TUN 通过 mihomo 运行时 PATCH /configs 控制, 免提权、不闪断
    2) 主流程 100% 免提权; 只有 elevate.ps1 里的三个动作需要 UAC
    3) 每个探测都返回结构化对象, 不做"猜"
    4) 任何写操作前先记原值, 便于回滚
#>

$script:Quiet = $false

$script:NM = @{
    Root        = (Split-Path $PSScriptRoot -Parent)
    VergeDir    = (Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev')
    StateFile   = (Join-Path (Split-Path $PSScriptRoot -Parent) 'state.json')
    LogDir      = (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs')
    Ledger      = (Join-Path (Split-Path $PSScriptRoot -Parent) 'logs\ledger.csv')

    NodeVps     = 'reality'
    NodeAlt     = 'hysteria2'
    ExpectVn    = '<VPS_EXIT_IP>'
    VpsHost     = '<VPS_EXIT_IP>'
    VpsTcpPort  = <REALITY_PORT>
    VpsUdpPort  = <HY2_PORT>

    NanoExe     = 'nano'
    NanoPath    = 'D:\Program Files\Nano\nano.exe'
    NanoPort    = 65532

    ClashExe    = 'D:\Program Files\Clash Verge\clash-verge.exe'
    ServiceName = 'clash_verge_service'

    # 集中管理的外部路径（原来散落在函数里的硬编码）
    ChromeProfile = (Join-Path $env:USERPROFILE 'claude-env\chrome-profile')
    RescueScript  = (Join-Path (Split-Path $PSScriptRoot -Parent) 'rescue.ps1')
    DpiKey        = 'HKCU:\Control Panel\Desktop\WindowMetrics'

    ProbeUrl    = 'https://ipinfo.io/json'
    CaptiveUrl  = 'http://connect.rom.miui.com/generate_204'

    ExpectTz    = 'SE Asia Standard Time'
    ExpectGeo   = 251

    EgressTimeout = 12
}
$script:NM.ClashYaml    = (Join-Path $script:NM.VergeDir 'clash-verge.yaml')
$script:NM.ProfilesYaml = (Join-Path $script:NM.VergeDir 'profiles.yaml')
$script:NM.VergeYaml    = (Join-Path $script:NM.VergeDir 'verge.yaml')

# ---------- 输出 ----------
function Write-Step  { param($m) if (-not $script:Quiet) { Write-Host "  $m" -ForegroundColor DarkGray } }
function Write-Ok    { param($m) if (-not $script:Quiet) { Write-Host "  [OK] $m" -ForegroundColor Green } }
function Write-Bad   { param($m) if (-not $script:Quiet) { Write-Host "  [!!] $m" -ForegroundColor Red } }
function Write-Warn2 { param($m) if (-not $script:Quiet) { Write-Host "  [??] $m" -ForegroundColor Yellow } }
function Write-Info2 { param($m) if (-not $script:Quiet) { Write-Host "  $m" -ForegroundColor Cyan } }

# ---------- 台账 ----------
function Write-Ledger {
    param(
        [string]$Action,
        [string]$Result,
        [string]$Detail = '',
        [string]$Egress = ''
    )
    try {
        $nm = $script:NM
        if (-not (Test-Path $nm.LogDir)) { New-Item -ItemType Directory -Force -Path $nm.LogDir | Out-Null }
        if (-not (Test-Path $nm.Ledger)) {
            '"time","action","result","egress","detail"' | Set-Content -Path $nm.Ledger -Encoding utf8
        }
        $line = '"{0}","{1}","{2}","{3}","{4}"' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Action, $Result, $Egress, ($Detail -replace '"', "'")
        Add-Content -Path $nm.Ledger -Value $line -Encoding utf8
    } catch {}
}

function Get-LedgerTail {
    param([int]$Count = 20)
    $nm = $script:NM
    if (-not (Test-Path $nm.Ledger)) { return @() }
    return @(Get-Content $nm.Ledger -Encoding utf8 | Select-Object -Last ($Count + 1))
}

# ---------- Clash 配置读取 ----------
function Get-ClashSetting {
    param([string]$Key)
    $y = $script:NM.ClashYaml
    if (-not (Test-Path $y)) { return $null }
    $hit = Select-String -Path $y -Pattern "^$([regex]::Escape($Key)):\s*(.*)$" | Select-Object -First 1
    if (-not $hit) { return $null }
    return $hit.Matches[0].Groups[1].Value.Trim().Trim("'").Trim('"')
}

function Get-ClashPort {
    $p = Get-ClashSetting 'mixed-port'
    if ($p -and $p -match '^\d+$') { return [int]$p }
    return 7897
}

function Get-MihomoPipeName {
    try {
        $hit = [System.IO.Directory]::GetFiles('\\.\pipe\') |
               Where-Object { $_ -match 'verge-mihomo-' } | Select-Object -First 1
        if ($hit) { return ($hit -replace '^.*\\pipe\\', '') }
    } catch {}
    return $null
}

function Invoke-Mihomo {
    # D-10: 这个函数是全部网络操作的唯一通道。原来 Read 是阻塞的，
    # 内核一旦半死不活(接得上但不出数据)，调用方就会永远挂住 ——
    # GUI 会显示"正在切换"不动，守夜也会卡死。现在整条请求都有预算。
    param(
        [string]$Method,
        [string]$Path,
        [string]$Body,
        [int]$TimeoutMs = 5000,
        [int]$MaxBytes = 4194304
    )
    $pipeName = Get-MihomoPipeName
    if (-not $pipeName) { throw 'Clash Verge 内核没在跑(找不到 verge-mihomo 管道)' }

    $pipe = [System.IO.Pipes.NamedPipeClientStream]::new('.', $pipeName, [System.IO.Pipes.PipeDirection]::InOut)
    try { $pipe.Connect(3000) } catch { throw "连接内核管道失败: $($_.Exception.Message)" }

    $secret = Get-ClashSetting 'secret'
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.Append("$Method $Path HTTP/1.1`r`nHost: localhost`r`nAccept: application/json`r`nConnection: close`r`n")
    if ($secret) { [void]$sb.Append("Authorization: Bearer $secret`r`n") }
    if ($Body) {
        $len = [System.Text.Encoding]::UTF8.GetByteCount($Body)
        [void]$sb.Append("Content-Type: application/json`r`nContent-Length: $len`r`n")
    }
    [void]$sb.Append("`r`n")
    if ($Body) { [void]$sb.Append($Body) }

    $ms = [System.IO.MemoryStream]::new()
    $buf = New-Object byte[] 16384
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    try {
        $reqBytes = [System.Text.Encoding]::UTF8.GetBytes($sb.ToString())
        $pipe.Write($reqBytes, 0, $reqBytes.Length)
        $pipe.Flush()

        # ReadAsync + Wait(剩余预算): 管道没有原生读超时，只能自己掐表
        while ($true) {
            $task = $pipe.ReadAsync($buf, 0, $buf.Length)
            $remain = [int](($deadline - (Get-Date)).TotalMilliseconds)
            if ($remain -lt 1) { throw "读取超时：超过 $TimeoutMs ms 内核仍未返回数据" }
            if (-not $task.Wait($remain)) { throw "读取超时：超过 $TimeoutMs ms 内核仍未返回数据" }
            $n = $task.Result
            if ($n -le 0) { break }
            $ms.Write($buf, 0, $n)
            if ($ms.Length -gt $MaxBytes) { throw "内核响应超过 $MaxBytes 字节，已放弃" }
        }
    } catch {
        $msg = $_.Exception.Message
        try { $pipe.Dispose() } catch {}
        throw "内核请求失败: $msg"
    } finally {
        try { $pipe.Dispose() } catch {}
    }

    $all = $ms.ToArray()
    if ($all.Length -eq 0) { return @{ Status = 0; Body = '' } }

    $text = [System.Text.Encoding]::UTF8.GetString($all)
    $sep = $text.IndexOf("`r`n`r`n")
    if ($sep -lt 0) { return @{ Status = 0; Body = $text } }

    $head = $text.Substring(0, $sep)
    $status = 0
    if ($head -match '^HTTP/\d\.\d\s+(\d{3})') { $status = [int]$matches[1] }

    $bodyStart = $sep + 4
    $raw = New-Object byte[] ([Math]::Max(0, $all.Length - $bodyStart))
    if ($raw.Length -gt 0) { [Array]::Copy($all, $bodyStart, $raw, 0, $raw.Length) }

    $bodyText = ''
    if ($head -match '(?i)transfer-encoding:\s*chunked') {
        $o = [System.IO.MemoryStream]::new()
        $pos = 0
        while ($pos -lt $raw.Length) {
            $crlf = -1
            for ($i = $pos; $i -lt $raw.Length - 1; $i++) {
                if ($raw[$i] -eq 13 -and $raw[$i + 1] -eq 10) { $crlf = $i; break }
            }
            if ($crlf -lt 0) { break }
            $line = [System.Text.Encoding]::ASCII.GetString($raw, $pos, $crlf - $pos).Trim()
            $hex = ($line -split ';')[0]
            if (-not $hex) { break }
            $size = 0
            try { $size = [Convert]::ToInt32($hex, 16) } catch { break }
            if ($size -le 0) { break }
            if ($crlf + 2 + $size -gt $raw.Length) { $size = $raw.Length - ($crlf + 2) }
            $o.Write($raw, $crlf + 2, $size)
            $pos = $crlf + 2 + $size + 2
        }
        $bodyText = [System.Text.Encoding]::UTF8.GetString($o.ToArray())
    } elseif ($head -match '(?i)content-length:\s*(\d+)') {
        $cl = [int]$matches[1]
        if ($cl -le $raw.Length) { $bodyText = [System.Text.Encoding]::UTF8.GetString($raw, 0, $cl) }
        else { $bodyText = [System.Text.Encoding]::UTF8.GetString($raw) }
    } else {
        $bodyText = [System.Text.Encoding]::UTF8.GetString($raw)
    }

    return @{ Status = $status; Body = $bodyText }
}

function Get-GlobalNow {
    $r = Invoke-Mihomo -Method GET -Path '/proxies/GLOBAL'
    if ($r.Status -ne 200) { throw "读 GLOBAL 失败: HTTP $($r.Status)" }
    return ($r.Body | ConvertFrom-Json).now
}

function Set-GlobalNode {
    param([string]$Name)
    $r = Invoke-Mihomo -Method PUT -Path '/proxies/GLOBAL' -Body ('{"name":"' + $Name + '"}')
    if ($r.Status -notin @(200, 204)) { throw "切换 GLOBAL 到 $Name 失败: HTTP $($r.Status) $($r.Body)" }
}

function Get-ClashMode {
    # mihomo 的 mode: rule / global / direct
    try {
        $r = Invoke-Mihomo -Method GET -Path '/configs'
        if ($r.Status -eq 200) { return (($r.Body | ConvertFrom-Json).mode) }
    } catch {}
    return $null
}

function Get-TunRuntime {
    <#
      读内核里 TUN 的真实状态(不是 verge.yaml 里的意愿值)。
      V3/A11: 返回值带 Known —— 读不到 ≠ 没开。以前读失败直接 return null，
      上层再把 null 当 False，于是"查询失败"被显示成"确认关闭"，这是错报的源头。
    #>
    try {
        $r = Invoke-Mihomo -Method GET -Path '/configs'
        if ($r.Status -eq 200) {
            $j = $r.Body | ConvertFrom-Json
            if ($null -eq $j.tun) {
                return [pscustomobject]@{ Known = $false; Enable = $null; Stack = ''; Device = ''; Reason = '内核返回里没有 tun 字段' }
            }
            return [pscustomobject]@{
                Known  = $true
                Enable = [bool]$j.tun.enable
                Stack  = [string]$j.tun.stack
                Device = [string]$j.tun.device
                Reason = ''
            }
        }
        return [pscustomobject]@{ Known = $false; Enable = $null; Stack = ''; Device = ''; Reason = "内核返回 HTTP $($r.Status)" }
    } catch {
        return [pscustomobject]@{ Known = $false; Enable = $null; Stack = ''; Device = ''; Reason = "读 /configs 失败: $($_.Exception.Message)" }
    }
}

function Set-TunRuntime {
    # 运行时开关 TUN: 免提权、不需要重启内核、不断已有连接
    param([bool]$Enable)
    $body = if ($Enable) { '{"tun":{"enable":true}}' } else { '{"tun":{"enable":false}}' }
    $r = Invoke-Mihomo -Method PATCH -Path '/configs' -Body $body
    return $r
}

function Get-TunNic {
    <#
      V3/A11: 返回「全部」候选隧道网卡（旧版只 Select 第一张，多张时可能看错）。
      加 -Device 时优先返回与内核 tun.device 名字对应的那一张。
      查询本身失败会抛异常并由 Get-TunNicQuery 捕获成 Known=$false。
    #>
    param([string]$Device = '')
    $all = @(Get-NetAdapter -ErrorAction Stop |
             Where-Object { ($_.Name -match 'Meta|Mihomo|TUN') -or ($_.InterfaceDescription -match 'Meta Tunnel|mihomo') } |
             Select-Object Name, Status, InterfaceDescription, ifIndex)
    if ($Device) {
        $hit = @($all | Where-Object { $_.Name -eq $Device })
        if ($hit.Count -gt 0) { return $hit }
    }
    return $all
}

function Get-TunNicQuery {
    <#
      A11: 把"查询失败"和"确认没有"分开。
      Known = $true  查询成功（Items 可能为空 = 确认没有隧道网卡）
      Known = $false 查询本身失败/权限不足 —— 此时绝不能当成"不存在"
    #>
    param([string]$Device = '')
    try {
        $items = @(Get-TunNic -Device $Device)
        return [pscustomobject]@{ Known = $true; Items = $items; Reason = '' }
    } catch {
        return [pscustomobject]@{ Known = $false; Items = @(); Reason = "枚举网卡失败: $($_.Exception.Message)" }
    }
}

function Test-NmAdmin {
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        return ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

function Wait-TunNicUp {
    <# V3.2/F01：轮询等隧道网卡真的变 Up。返回 Ok/Query/Nic/ElapsedMs #>
    param([string]$Device = '', [int]$TimeoutMs = 9000, [int]$PollMs = 500)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $last = $null
    while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
        $q = Get-TunNicQuery -Device $Device
        if ($q.Known) {
            $last = $q
            $up = @($q.Items | Where-Object { $_.Status -eq 'Up' })
            if ($up.Count -gt 0) {
                return [pscustomobject]@{ Ok = $true; Query = $q; Nic = $up[0]; ElapsedMs = [int]$sw.ElapsedMilliseconds }
            }
        }
        Start-Sleep -Milliseconds $PollMs
    }
    return [pscustomobject]@{ Ok = $false; Query = $last; Nic = $null; ElapsedMs = [int]$sw.ElapsedMilliseconds }
}

function Repair-TunNic {
    <#
      V3.2 / F01：把「隧道网卡真的能用」变成可执行的一步，而不只是一条断言。

      背景（2026-12-03 事故）：紧急恢复按用户要求把 Meta 网卡 Disable 了；
      此后切 VPS，Set-TunRuntime 返回 200、Get-TunRuntime 也说 enable=True，
      但 Windows 里那张网卡仍是 Disabled —— 流量根本没被接管。
      旧代码只复核内核配置，于是控制台一片绿、网却不通。

      安全边界：
        - 只看 Get-TunNic 认定的隧道网卡（Name 匹配 Meta/Mihomo/TUN，
          或描述匹配 Meta Tunnel/mihomo），绝不无差别 Enable 其他虚拟网卡；
        - 只用 Enable-NetAdapter，不改网卡 DNS、不改路由表、不碰物理网卡；
        - 查询本身失败（Known=$false）时不做任何修改，如实报「查不到」。

      State 取值：Up / Disabled / Detached / absent / unknown
    #>
    param(
        [string]$Device = '',
        [int]$WaitMs = 9000,
        [switch]$NoRebuild
    )
    $actions = [System.Collections.Generic.List[string]]::new()
    $admin = Test-NmAdmin

    $q = Get-TunNicQuery -Device $Device
    if (-not $q.Known) {
        return [pscustomobject]@{
            Ok = $false; State = 'unknown'; NeedsAdmin = $true; Actions = $actions; Nic = $null
            Reason = "查不到隧道网卡：$($q.Reason)。『查不到』不等于『没问题』，这一步不能跳过。"
        }
    }

    $up = @($q.Items | Where-Object { $_.Status -eq 'Up' })
    if ($up.Count -gt 0) {
        $actions.Add('隧道网卡已经是 Up，无需处理')
        return [pscustomobject]@{ Ok = $true; State = 'Up'; NeedsAdmin = $false; Actions = $actions; Nic = $up[0]; Reason = '' }
    }

    $target = $null
    if ($q.Items.Count -gt 0) {
        $pref = @($q.Items | Where-Object { $Device -and $_.Name -eq $Device })
        $target = if ($pref.Count -gt 0) { $pref[0] } else { $q.Items[0] }
    }

    if ($target) {
        $st = [string]$target.Status
        $actions.Add("发现隧道网卡 '$($target.Name)' 状态=$st")

        if ($st -eq 'Disabled') {
            if (-not $admin) {
                return [pscustomobject]@{
                    Ok = $false; State = 'Disabled'; NeedsAdmin = $true; Actions = $actions; Nic = $target
                    Reason = "隧道网卡 '$($target.Name)' 处于 Disabled。重新启用它必须有管理员权限——普通权限下 PATCH 内核配置照样返回 200，但网卡不会起来，网也不会通。请用管理员身份运行本工具（或先跑 rescue-admin.cmd）。"
                }
            }
            $actions.Add("Enable-NetAdapter -Name '$($target.Name)' -Confirm:`$false")
            try {
                # V3.2/F01：必须 $null = 吞掉返回值。只要有任何一条语句把输出漏进管道，
                #   调用方拿到的就是数组，`if ($r.Ok)` 会退化成"数组非空 = true"，
                #   于是失败被当成成功 —— 这正是 F01 明令禁止的误报。
                $null = Enable-NetAdapter -Name $target.Name -Confirm:$false -ErrorAction Stop
            } catch {
                return [pscustomobject]@{
                    Ok = $false; State = 'Disabled'; NeedsAdmin = $true; Actions = $actions; Nic = $target
                    Reason = "启用隧道网卡失败：$($_.Exception.Message)"
                }
            }
            $w = Wait-TunNicUp -Device $Device -TimeoutMs $WaitMs
            if ($w.Ok) {
                $actions.Add("启用后网卡已 Up（等了 $($w.ElapsedMs)ms）")
                return [pscustomobject]@{ Ok = $true; State = 'Up'; NeedsAdmin = $false; Actions = $actions; Nic = $w.Nic; Reason = '' }
            }
            $actions.Add("启用后 $WaitMs ms 内仍未 Up，继续尝试重建 TUN")
        } else {
            $actions.Add("网卡状态是 $st —— 内核侧的 TUN 实例已经不在，需要重建")
        }
    } else {
        $actions.Add('系统里找不到隧道网卡（内核说开着，但网卡不存在）')
    }

    if ($NoRebuild) {
        return [pscustomobject]@{
            Ok = $false; State = $(if ($target) { [string]$target.Status } else { 'absent' })
            NeedsAdmin = $false; Actions = $actions; Nic = $target
            Reason = '隧道网卡没能就绪，且本次不允许重建 TUN。'
        }
    }

    $actions.Add('重建 TUN：enable=false → 等 1.2s → enable=true')
    $r1 = Set-TunRuntime -Enable $false
    Start-Sleep -Milliseconds 1200
    $r2 = Set-TunRuntime -Enable $true
    $w2 = Wait-TunNicUp -Device $Device -TimeoutMs $WaitMs
    if ($w2.Ok) {
        $actions.Add("重建后网卡已 Up（等了 $($w2.ElapsedMs)ms，PATCH 返回 $($r1.Status)/$($r2.Status)）")
        return [pscustomobject]@{ Ok = $true; State = 'Up'; NeedsAdmin = $false; Actions = $actions; Nic = $w2.Nic; Reason = '' }
    }

    $q3 = Get-TunNicQuery -Device $Device
    $cur = if ($q3.Known -and $q3.Items.Count -gt 0) { ($q3.Items | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join ', ' } else { '（仍然找不到网卡）' }
    return [pscustomobject]@{
        Ok = $false; State = $(if ($target) { [string]$target.Status } else { 'absent' })
        NeedsAdmin = (-not $admin); Actions = $actions; Nic = $target
        Reason = "重建 TUN 之后隧道网卡依然没有起来（等了 $($w2.ElapsedMs)ms）。当前：$cur。这已经不是切换能解决的，请先跑 rescue.cmd 把网络恢复成纯直连，再排查 Clash 内核。"
    }
}

# ---------- Nano ----------
function Get-NanoInfo {
    $nm = $script:NM
    $p = Get-Process -Name $nm.NanoExe -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $p) { return [pscustomobject]@{ Ok = $false; Id = 0; Port = $nm.NanoPort; Responding = $false } }
    $port = $nm.NanoPort
    try {
        $listens = Get-NetTCPConnection -State Listen -OwningProcess $p.Id -ErrorAction SilentlyContinue
        $ports = @($listens | Select-Object -ExpandProperty LocalPort -Unique)
        if ($ports.Count -gt 0 -and $ports -notcontains $nm.NanoPort) {
            $best = $null; $bestN = -1
            foreach ($lp in $ports) {
                $n = @(Get-NetTCPConnection -State Established -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -eq $lp }).Count
                if ($n -gt $bestN) { $bestN = $n; $best = $lp }
            }
            $wild = @($listens | Where-Object { $_.LocalAddress -in @('0.0.0.0', '::') } | Select-Object -ExpandProperty LocalPort -Unique)
            if ($wild.Count -gt 0) { $port = [int]$wild[0] }
            elseif ($best) { $port = [int]$best }
        }
    } catch {}
    return [pscustomobject]@{ Ok = $true; Id = $p.Id; Port = $port; Responding = $p.Responding }
}

# ---------- 系统代理 ----------
function Get-ProxyOwner {
    param([string]$Server)
    if ([string]::IsNullOrWhiteSpace($Server)) { return 'none' }
    $m = [regex]::Match($Server, ':(\d+)\s*$')
    if (-not $m.Success) { return 'unknown' }
    $port = [int]$m.Groups[1].Value
    $nano = Get-NanoInfo
    if ($nano.Ok -and $port -eq $nano.Port) { return 'nano' }
    if ($port -eq (Get-ClashPort)) { return 'clash' }
    return "port$port"
}

function Get-SysProxyState {
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    # A11: 读失败 != 关着。注册表读不到时 Known=$false，上层必须显示"未知"。
    try {
        $v = Get-ItemProperty -Path $k -ErrorAction Stop
        $en = ($null -ne $v.ProxyEnable) -and ([int]$v.ProxyEnable -eq 1)
        return [pscustomobject]@{
            Known   = $true
            Enabled = $en
            Server  = [string]$v.ProxyServer
            Owner   = (Get-ProxyOwner ([string]$v.ProxyServer))
            Reason  = ''
        }
    } catch {
        return [pscustomobject]@{ Known = $false; Enabled = $false; Server = ''; Owner = 'unknown'; Reason = "读 HKCU Internet Settings 失败: $($_.Exception.Message)" }
    }
}

function Set-SysProxyServer {
    param([string]$Server)
    $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    if ($Server -eq 'off') {
        Set-ItemProperty -Path $k -Name ProxyEnable -Value 0 -Type DWord
    } else {
        Set-ItemProperty -Path $k -Name ProxyEnable  -Value 1 -Type DWord
        Set-ItemProperty -Path $k -Name ProxyServer  -Value $Server
        Set-ItemProperty -Path $k -Name ProxyOverride -Value 'localhost;127.*;10.*;172.16.*;172.17.*;172.18.*;192.168.*;<local>'
    }
    try {
        if (-not ('Native.NetRefresh' -as [type])) {
            Add-Type -Namespace 'Native' -Name 'NetRefresh' -MemberDefinition @'
[DllImport("wininet.dll", SetLastError = true)]
public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);
'@
        }
        [void][Native.NetRefresh]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)
        [void][Native.NetRefresh]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)
    } catch {}
}

# ---------- 出口探测 ----------
function Get-EgressInfo {
    param([int]$Port, [switch]$Bypass)
    $nm = $script:NM
    $cargs = @('-s', '--max-time', "$($nm.EgressTimeout)")
    if ($Bypass) { $cargs += @('--noproxy', '*') } else { $cargs += @('-x', "http://127.0.0.1:$Port") }
    $cargs += $nm.ProbeUrl
    try {
        $out = & curl.exe @cargs 2>$null
        $j = ($out | Out-String).Trim() | ConvertFrom-Json
        if ($j.ip) { return [pscustomobject]@{ Ip = $j.ip; Country = $j.country; City = $j.city; Org = $j.org } }
    } catch {}
    return $null
}

function Format-Egress {
    param($E)
    if (-not $E) { return '探测失败' }
    return ('{0}  {1}/{2}  {3}' -f $E.Ip, $E.Country, $E.City, $E.Org)
}

function Get-LiveEgress {
    # 浏览器此刻真正会走哪条路
    $port  = Get-ClashPort
    $proxy = Get-SysProxyState
    $nano  = Get-NanoInfo
    if (-not $proxy.Enabled) {
        $tun = Get-TunRuntime
        return (Get-EgressInfo -Port $port -Bypass)
    }
    if ($proxy.Owner -eq 'nano' -and $nano.Ok) { return (Get-EgressInfo -Port $nano.Port) }
    if ($proxy.Owner -eq 'clash') { return (Get-EgressInfo -Port $port) }
    return (Get-EgressInfo -Port $port -Bypass)
}

# ---------- 网络拓扑 ----------
function Get-NetTopology {
    $routes = @()
    try {
        $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop | ForEach-Object {
            $ifm = $null
            try { $ifm = (Get-NetIPInterface -InterfaceIndex $_.ifIndex -AddressFamily IPv4 -ErrorAction Stop).InterfaceMetric } catch {}
            $desc = ''
            try { $desc = (Get-NetAdapter -InterfaceIndex $_.ifIndex -ErrorAction Stop).InterfaceDescription } catch {}
            # TUN 网卡(Meta/Clash/wintun)的 InterfaceMetric 在 Windows 里本身就是空值，
            # 实际参与路由选择时按 0 处理 —— 这正是 TUN 能接管全部流量的原因。
            $isTun = ($_.InterfaceAlias -match '^(Meta|Clash|Mihomo|Tun)') -or ($desc -match 'Tunnel|wintun|Meta')
            $hasIf = ($null -ne $ifm)
            $metric = if ($hasIf) { [int]$ifm } else { 0 }
            [pscustomobject]@{
                Alias      = $_.InterfaceAlias
                NextHop    = $_.NextHop
                RouteMetric= [int]$_.RouteMetric
                IfMetric   = $metric
                MetricKnown= $hasIf
                Effective  = [int]$_.RouteMetric + $metric
                IfIndex    = $_.ifIndex
                IsTun      = [bool]$isTun
            }
        })
    } catch {}
    $physRoutes = @($routes | Where-Object { -not $_.IsTun })
    $tunRoutes  = @($routes | Where-Object { $_.IsTun })
    $primary = $physRoutes | Sort-Object Effective | Select-Object -First 1
    $tie = $false
    if ($physRoutes.Count -ge 2) {
        $top2 = @($physRoutes | Sort-Object Effective | Select-Object -First 2 | Select-Object -ExpandProperty Effective)
        $tie = ($top2[0] -eq $top2[1])
    }
    $nics = @()
    try {
        $nics = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Select-Object Name, Status, LinkSpeed, InterfaceDescription, ifIndex)
    } catch {}
    return [pscustomobject]@{
        Routes     = $routes
        PhysRoutes = $physRoutes
        TunRoutes  = $tunRoutes
        Primary    = $primary
        Nics       = $nics
        Dual       = ($physRoutes.Count -gt 1)
        Tie        = $tie
    }
}

function Get-DnsSetup {
    param([string]$Alias)
    try {
        $d = Get-DnsClientServerAddress -InterfaceAlias $Alias -AddressFamily IPv4 -ErrorAction Stop
        # V3.2/F03：fake-ip 段同时有 198.18.0.0/15（含 198.18 与 198.19）。
        # 旧版只匹配 '198.18.*'，198.19.* 会被当成真实 DNS —— 漏报。
        return [pscustomobject]@{ Alias = $Alias; Servers = @($d.ServerAddresses); IsFakeIp = (@($d.ServerAddresses) | Where-Object { $_ -like '198.18.*' -or $_ -like '198.19.*' }).Count -gt 0 }
    } catch { return $null }
}

# ---------- 连通性探测 ----------
function Test-Tcp {
    param([string]$Target, [int]$Port, [int]$TimeoutMs = 3000)
    $c = [System.Net.Sockets.TcpClient]::new()
    try {
        $t = $c.ConnectAsync($Target, $Port)
        if ($t.Wait($TimeoutMs) -and $c.Connected) { return $true }
        return $false
    } catch { return $false } finally { try { $c.Dispose() } catch {} }
}

function Test-Captive {
    # 204 = 干净通行; 3xx/200 = 被 Portal 劫持(认证页还没过); 000 = 完全不通
    $nm = $script:NM
    try {
        $code = (& curl.exe -s -o NUL -w '%{http_code}' --max-time 6 --noproxy '*' $nm.CaptiveUrl 2>$null | Out-String).Trim()
        $redirect = (& curl.exe -s -o NUL -w '%{redirect_url}' --max-time 6 --noproxy '*' $nm.CaptiveUrl 2>$null | Out-String).Trim()
        return [pscustomobject]@{ Code = $code; Redirect = $redirect }
    } catch { return [pscustomobject]@{ Code = '000'; Redirect = '' } }
}

function Get-ConnectivityLayers {
    # 分层探测: 物理网关 → DNS → TCP443 → HTTPS → 204 探针
    # 目的: 把"网络不通"拆到具体一层，而不是笼统一句"出网完全不通"
    $r = [ordered]@{
        Gateway   = 'unknown'; GatewayIp = ''
        Dns       = 'unknown'; DnsIp = ''
        Tcp       = 'unknown'; TcpTarget = ''
        Https     = 'unknown'; HttpsCode = ''
        Captive   = 'unknown'; CaptiveCode = ''
        Redirect  = ''
        TunUp     = $false
        TunState  = 'absent'
        ProxyOn   = $false
        ProxySrv  = ''
        DnsFake   = @()
        DnsFakeTun = @()
        DnsFakeAnswer = $false
        ClashAlive = $false
        ClashNote = ''
        Global    = ''
        IsAdmin   = $false
        At        = (Get-Date).ToString('s')
    }

    # --- 1. 物理网关(只看非隧道的默认路由) ---
    $gwIp = ''
    $gwOk = $false
    try {
        $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
                    Where-Object { $_.InterfaceAlias -notmatch '^(Meta|Clash|Mihomo|Tun)' })
        foreach ($rt in $routes) {
            if ($rt.NextHop -and $rt.NextHop -ne '0.0.0.0') {
                $gwIp = $rt.NextHop
                if (Test-Connection -TargetName $gwIp -Count 1 -Quiet -ErrorAction SilentlyContinue) { $gwOk = $true; break }
            }
        }
    } catch {}
    $r.GatewayIp = $gwIp
    $r.Gateway = if ($gwOk) { 'ok' } elseif ($gwIp) { 'bad' } else { 'unknown' }

    # --- 2. DNS ---
    # V3.2/F03：解析成功 ≠ 解析出真实公网地址。
    #   TUN 正常工作时域名解析返回 fake-ip(198.18.x) 是健康的；
    #   但网卡 DNS 被钉在 fake-ip 上、TUN 又没接管流量，就是无人应答。
    #   旧版只要 Test-DnsResolve 成功就先报「域名解析正常」，把后面真正的
    #   fake-ip 事实盖住了 —— 用户看到「DNS 正常 + HTTPS 失败」，方向被带偏。
    $d = Test-DnsResolve -Name 'www.cloudflare.com'
    $dnsFakeAnswer = (([string]$d.Ip) -like '198.18.*') -or (([string]$d.Ip) -like '198.19.*')
    $r.DnsFakeAnswer = [bool]$dnsFakeAnswer
    $r.Dns = if (-not $d.Ok) { 'bad' } elseif ($dnsFakeAnswer) { 'fake' } else { 'ok' }
    $r.DnsIp = [string]$d.Ip

    # --- 3. TCP 443(用 IP，绕过 DNS，单独验证 TCP 层) ---
    $tcpTarget = '1.1.1.1'
    $tcpOk = Test-Tcp -Target $tcpTarget -Port 443 -TimeoutMs 3500
    $r.TcpTarget = "$tcpTarget:443"
    $r.Tcp = if ($tcpOk) { 'ok' } else { 'bad' }

    # --- 4. HTTPS(端到端，带 DNS) ---
    try {
        $code = (& curl.exe -s -o NUL -w '%{http_code}' --max-time 8 --noproxy '*' 'https://www.cloudflare.com/cdn-cgi/trace' 2>$null | Out-String).Trim()
        if (-not $code) { $code = '000' }
        $r.HttpsCode = $code
        $r.Https = if ($code -eq '200') { 'ok' } elseif ($code -eq '000') { 'bad' } else { 'partial' }
    } catch { $r.Https = 'bad'; $r.HttpsCode = '000' }

    # --- 5. 204 探针 ---
    $cap = Test-Captive
    $r.CaptiveCode = $cap.Code
    $r.Redirect = $cap.Redirect
    $r.Captive = switch -Regex ($cap.Code) {
        '^204$' { 'ok' }
        '^0+$'  { 'none' }
        '^[23]' { 'intercepted' }
        default { 'odd' }
    }

    # --- 6. 环境上下文(用于归因，不参与判定) ---
    $facts = Get-SystemFacts
    $r.TunUp = $facts.TunNicUp
    $r.TunState = $facts.TunNicState
    $r.ProxyOn = $facts.ProxyOn
    $r.ProxySrv = $facts.ProxyServer
    $r.DnsFake = $facts.DnsFake
    $r.DnsFakeTun = $facts.DnsFakeTun
    $r.IsAdmin = $facts.IsAdmin
    $r.TunNicAdminNeeded = $facts.TunNicAdminNeeded
    $r.ClashAlive = $facts.ClashAlive
    $r.ClashNote = $facts.ClashNote
    $r.Global = $facts.Global
    return [pscustomobject]$r
}

function Resolve-EgressCause {
    # 把"网络异常"归因到具体层。**禁止**因为 204 返回 000 就直接判校园网。
    # Verdict: ok | portal | portal-suspect | tunnel | physical | dns | tcp | tls | unknown
    param($Layers)

    if (-not $Layers) { $Layers = Get-ConnectivityLayers }
    $L = $Layers

    # 已经有明确结论的
    if ($L.Captive -eq 'ok') {
        return [pscustomobject]@{ Verdict = 'ok'; Layer = 'none'; Detail = '204 探针干净通行'; Suggest = ''
            Layers = $L }
    }

    # 被 3xx/200 拦截 —— 这才是校园网认证的正面证据(必须拿到地址才敢说"去登录")
    if ($L.Captive -eq 'intercepted') {
        if ($L.Redirect) {
            return [pscustomobject]@{ Verdict = 'portal'; Layer = 'auth'; Detail = "204 探针被劫持到 $($L.Redirect)"; Suggest = "打开 $($L.Redirect) 登录后再测"; Redirect = $L.Redirect; Layers = $L }
        }
        return [pscustomobject]@{ Verdict = 'portal-suspect'; Layer = 'auth'; Detail = '204 探针被拦截但拿不到跳转地址，无法确认是校园网认证'; Suggest = '手动开浏览器访问任意 http 站点看是否弹认证页'; Redirect = ''; Layers = $L }
    }

    if ($L.Captive -eq 'odd') {
        return [pscustomobject]@{ Verdict = 'unknown'; Layer = 'http'; Detail = "204 探针返回非常规状态码 $($L.CaptiveCode)"; Suggest = '先跑紧急恢复 rescue.cmd'; Layers = $L }
    }

    # --- 以下都是 000: 必须逐层排除，不许直接判校园网 ---
    # V3.2/F02：把「谁在接管流量」和「接管方自己有没有出口」分开判。
    #   旧版只有"TUN 网卡 Up"一条线索，遇到「系统代理指向 Clash、但内核根本没在跑」
    #   （2026-12-03 09:30 那次就是这个形态）会一路掉到 DNS/TLS 分支，方向全错。
    #   现在按 内核存活 → TUN 接管 → 系统代理 → 物理链路 → 分层探测 的顺序判。

    $clashGone = (-not $L.ClashAlive)

    # 0) 内核不在，但系统代理还指着它 —— 应用层代理必然 000
    if ($clashGone -and $L.ProxyOn) {
        return [pscustomobject]@{ Verdict = 'tunnel'; Layer = 'proxy'; Detail = "系统代理仍指向 $($L.ProxySrv)，但 Clash 内核此刻不在（$($L.ClashNote)）—— 所有走代理的应用都会被指向一个没人接的端口。注意：curl --noproxy 能绕过系统代理，但绕不过 TUN。"; Suggest = '跑 rescue.cmd（关系统代理 + 清 TUN 残留），或用 Clash Verge 把内核重新起来'; Layers = $L }
    }

    # 1) TUN 网卡 Up，但内核不在 —— 这是残留网卡在拦流量，最像"断了但网卡还在"
    if ($L.TunUp -and $clashGone) {
        return [pscustomobject]@{ Verdict = 'tunnel'; Layer = 'tunnel'; Detail = "TUN 网卡($($L.TunState))仍在接管流量，但 Clash 内核不在（$($L.ClashNote)）—— 流量被吞掉，没有任何程序在转发"; Suggest = '跑 rescue.cmd（它会先禁用隧道网卡再清 DNS）；注意禁用 Meta 需要管理员权限'; Layers = $L }
    }

    # 2) 隧道在跑但出口不通（含 fake-ip 落在物理网卡的情况）
    if ($L.TunUp -and (@($L.DnsFake).Count -gt 0)) {
        return [pscustomobject]@{ Verdict = 'tunnel'; Layer = 'tunnel'; Detail = "TUN 网卡仍在 Up，且物理网卡 DNS 被钉到 fake-ip ($($L.DnsFake -join ', ')) —— 这是 2026-11-27 全断事故的形态：DNS 指向只有 TUN 活着才存在的地址"; Suggest = '跑 rescue.cmd（它会关 TUN 残留 + 把物理网卡 DNS 恢复成 DHCP 下发的真实地址）'; Layers = $L }
    }
    if ($L.TunUp) {
        return [pscustomobject]@{ Verdict = 'tunnel'; Layer = 'tunnel'; Detail = "204 探针失败，但 TUN 网卡仍是 Up（DNS 答案是 $($L.DnsIp)）—— 请求被隧道抓走，出口不通"; Suggest = '先把模式切到日常再切回 VPS；仍不通则跑 rescue.cmd'; Layers = $L }
    }

    # 3) TUN 已关，但物理网卡 DNS 还是 fake-ip —— 无人应答
    if (@($L.DnsFake).Count -gt 0) {
        return [pscustomobject]@{ Verdict = 'tunnel'; Layer = 'dns'; Detail = "物理网卡 DNS 指向 fake-ip ($($L.DnsFake -join ', '))，而 TUN 已经不在 —— 这个地址没有任何程序应答，域名解析必然失败、HTTPS 必然 000"; Suggest = '跑 rescue.cmd（重置被污染的物理网卡 DNS；不要手工改成 198.18.0.2，那是 Clash 的 fake-ip 地址）'; Layers = $L }
    }

    # 4) 解析出来是 fake-ip，但 TUN 没接管 —— 同一个病，另一条路径
    if ($L.DnsFakeAnswer -and -not $L.TunUp) {
        return [pscustomobject]@{ Verdict = 'tunnel'; Layer = 'dns'; Detail = "域名解析得到 fake-ip（$($L.DnsIp)），但 TUN 网卡并没有接管流量 —— 这个 IP 无人应答，连接必然失败"; Suggest = '跑 rescue.cmd；必要时重启 Clash Verge 让内核把 TUN 重新建起来'; Layers = $L }
    }

    if ($L.Gateway -eq 'bad') {
        return [pscustomobject]@{ Verdict = 'physical'; Layer = 'link'; Detail = "物理网关 $($L.GatewayIp) 不可达 —— 先查网线/WiFi/校园网是否掉线"; Suggest = '检查网线或 WiFi 连接；这不是代理问题'; Layers = $L }
    }
    if ($L.Gateway -eq 'unknown') {
        return [pscustomobject]@{ Verdict = 'unknown'; Layer = 'link'; Detail = '找不到物理默认路由，无法判断链路'; Suggest = '检查网卡是否被禁用'; Layers = $L }
    }
    if ($L.Dns -eq 'bad') {
        return [pscustomobject]@{ Verdict = 'dns'; Layer = 'dns'; Detail = "网关可达但域名解析失败(网关 $($L.GatewayIp) 通)"; Suggest = '跑 rescue.cmd 或 ipconfig /flushdns 后重试'; Layers = $L }
    }
    if ($L.Tcp -eq 'bad') {
        return [pscustomobject]@{ Verdict = 'tcp'; Layer = 'tcp'; Detail = "DNS 能解($($L.DnsIp))但 TCP $($L.TcpTarget) 连不上 —— 可能被防火墙/隧道/校园网限速拦"; Suggest = '跑 rescue.cmd；若仍不通看是否有其他 VPN 在跑'; Layers = $L }
    }
    if ($L.Https -eq 'bad') {
        return [pscustomobject]@{ Verdict = 'tls'; Layer = 'tls'; Detail = "DNS 能解($($L.DnsIp))、TCP 443 能连，但 HTTPS 拿不到响应（HTTP $($L.HttpsCode)）—— TLS 被中断或被重置。注意：TUN 在工作时 TCP 握手由 mihomo 本地代答，所以「TCP 通」不能证明公网可达"; Suggest = '跑 rescue.cmd；必要时禁用以太网2(TAP)网卡'; Layers = $L }
    }

    return [pscustomobject]@{ Verdict = 'unknown'; Layer = 'http'; Detail = "各层探测都能通，唯独 204 探针失败(网关 $($L.GatewayIp) / DNS $($L.DnsIp) / TCP ok / HTTPS $($L.HttpsCode)) —— 原因未知"; Suggest = '不要盲目去登校园网；先跑 rescue.cmd 并保留日志'; Layers = $L }
}

function Format-LayerReport {
    param($L)
    if (-not $L) { return '(无分层数据)' }
    $mark = { param($v) switch ($v) { 'ok' { 'OK' } 'fake' { 'FK' } 'bad' { 'X ' } 'partial' { '~ ' } 'none' { 'X ' } 'intercepted' { '! ' } default { '? ' } } }
    $lines = @(
        ("  [{0}] 物理网关   {1}" -f (& $mark $L.Gateway), $(if ($L.GatewayIp) { $L.GatewayIp } else { '(无)' })),
        ("  [{0}] 域名解析   {1}{2}" -f (& $mark $L.Dns), $(if ($L.DnsIp) { $L.DnsIp } else { '(失败)' }), $(if ($L.Dns -eq 'fake') { '  ← fake-ip，只有在 TUN 接管时才是正常值' } else { '' })),
        ("  [{0}] TCP 443    {1}" -f (& $mark $L.Tcp), $L.TcpTarget),
        ("  [{0}] HTTPS      HTTP {1}" -f (& $mark $L.Https), $L.HttpsCode),
        ("  [{0}] 204 探针   HTTP {1}" -f (& $mark $L.Captive), $L.CaptiveCode),
        ("  [--] 接管方      内核=$(if ($L.ClashAlive) { '在跑' } else { '不在(' + $L.ClashNote + ')' })  TUN网卡=$($L.TunState)  系统代理=$(if ($L.ProxyOn) { $L.ProxySrv } else { '关' })  GLOBAL=$(if ($L.Global) { $L.Global } else { '?' })")
    )
    return ($lines -join "`n")
}

function Test-DnsResolve {
    param([string]$Name = 'www.cloudflare.com')
    try {
        $r = Resolve-DnsName -Name $Name -Type A -DnsOnly -QuickTimeout -ErrorAction Stop | Where-Object { $_.IPAddress } | Select-Object -First 1
        if ($r) { return [pscustomobject]@{ Ok = $true; Ip = $r.IPAddress } }
    } catch {}
    return [pscustomobject]@{ Ok = $false; Ip = '' }
}

function Get-ServiceSnapshot {
    # D-09: 曾经无默认值，不传参直接抛"无法验证参数 'Name' 上的自变量"。
    # 现在默认取本项目的服务名，显式传入其它名字仍然有效。
    param([string]$Name = $script:NM.ServiceName)
    if ([string]::IsNullOrWhiteSpace($Name)) { return [pscustomobject]@{ Exists = $false; Status = 'Missing'; StartType = 'Missing' } }
    $s = Get-Service -Name $Name -ErrorAction SilentlyContinue
    if (-not $s) { return [pscustomobject]@{ Exists = $false; Status = 'Missing'; StartType = 'Missing' } }
    $st = 'Unknown'
    try { $st = (Get-CimInstance Win32_Service -Filter "Name='$Name'" -ErrorAction Stop).StartMode } catch {}
    return [pscustomobject]@{ Exists = $true; Status = [string]$s.Status; StartType = $st }
}

function Get-ClashProc {
    $names = @('clash-verge', 'verge-mihomo', 'verge-mihomo-alpha', 'mihomo')
    return @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $names -contains $_.Name })
}

function Test-PortListen {
    param([int]$Port)
    try {
        return [bool](Get-NetTCPConnection -State Listen -LocalPort $Port -ErrorAction SilentlyContinue)
    } catch { return $false }
}

# ---------- 环境项 ----------
function Get-EnvSnapshot {
    $tz = $null; try { $tz = (Get-TimeZone).Id } catch {}
    $geo = $null; try { $geo = (Get-ItemProperty 'HKCU:\Control Panel\International\Geo' -ErrorAction Stop).Nation } catch {}
    $cul = $null; try { $cul = (Get-Culture).Name } catch {}
    $tzu = Get-ServiceSnapshot 'tzautoupdate'
    $fonts = @()
    try {
        $fonts = @(Get-ChildItem 'C:\Windows\Fonts' -ErrorAction SilentlyContinue |
                   Where-Object { $_.Name -match '^(msyh|simsun|simhei|simkai|simfang|deng|mingliu|msjh|kaiu|yugoth)' } |
                   Select-Object -ExpandProperty Name)
    } catch {}
    $doh = @{}
    foreach ($k in @('HKLM:\SOFTWARE\Policies\Google\Chrome', 'HKLM:\SOFTWARE\Policies\Microsoft\Edge')) {
        try {
            $v = Get-ItemProperty $k -ErrorAction Stop
            $doh[$k] = [pscustomobject]@{ Mode = $v.DnsOverHttpsMode; Template = $v.DnsOverHttpsTemplates }
        } catch { $doh[$k] = $null }
    }
    return [pscustomobject]@{
        TimeZone = $tz
        GeoNation = $geo
        Culture = $cul
        TzAutoUpdate = $tzu
        CjkFonts = $fonts
        Doh = $doh
    }
}

function Get-ProfilesYamlHealth {
    # profiles.yaml 只允许最小格式(uid/type/name/file); 带 chain/url/extra 会加载失败 -> 全直连
    $p = $script:NM.ProfilesYaml
    if (-not (Test-Path $p)) { return [pscustomobject]@{ Ok = $false; Reason = 'profiles.yaml 不存在'; BadKeys = @() } }
    $txt = Get-Content $p -Raw -Encoding utf8
    $bad = @()
    foreach ($k in @('chain', 'url:', 'extra:', 'option:')) {
        if ($txt -match "(?m)^\s*$([regex]::Escape($k))") { $bad += $k }
    }
    return [pscustomobject]@{ Ok = ($bad.Count -eq 0); Reason = if ($bad.Count) { '含非法字段: ' + ($bad -join ',') } else { 'ok' }; BadKeys = $bad }
}

# ---------- 状态(阶段2: 四层状态模型) ----------
# 1) 期望态 desired    —— 用户点了什么。只有这一层可以凭 state.json 判断
# 2) 程序态 process    —— 是否正在切换。靠 netmode.lock 判断，不靠 state.json
# 3) 系统事实 actual   —— 每次都实时采集(Get-SystemFacts)，绝不信 state.json
# 4) 验证结果 verified —— 只有全部断言通过才写 lastVerified
# state.json schema:2 = { schema, desired, at, detail, lastVerified, lastFailure }
# 硬约束: 任何未通过 Test-ModeAssert 的切换，都不得留下 lastVerified。

# V3: 真正的互斥交给 OS 命名 Mutex（进程死掉由内核自动释放，不存在"过期时间"这回事）。
# netmode.lock.info.json 只用来告诉人"现在是谁在改网络"，不参与任何锁判定。
$script:NM.MutexName = 'Global\netmode-netcfg-mutex'
$script:NM.LockFile = (Join-Path $script:NM.Root 'netmode.lock.info.json')

function Write-JsonAtomic {
    # 原子写: 先写 .tmp，再 Replace/Move 覆盖。写完的内容要么是旧的要么是新的，不会半截。
    param([string]$Path, $Object)
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $tmp = "$Path.tmp-$PID"
    $json = $Object | ConvertTo-Json -Depth 6
    [System.IO.File]::WriteAllText($tmp, $json, [System.Text.UTF8Encoding]::new($false))
    if (Test-Path $Path) {
        try { [System.IO.File]::Replace($tmp, $Path, $null) }
        catch { Move-Item -LiteralPath $tmp -Destination $Path -Force }
    } else {
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }
}

function Get-StateDoc {
    $f = $script:NM.StateFile
    if (-not (Test-Path $f)) { return $null }
    try {
        $raw = Get-Content $f -Raw -Encoding utf8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    } catch {
        return [pscustomobject]@{ Corrupt = $true; Error = $_.Exception.Message }
    }
}

function Test-StateDocCorrupt {
    $d = Get-StateDoc
    if (-not $d) { return $false }
    return ($d.PSObject.Properties.Name -contains 'Corrupt')
}

function New-StateDoc {
    $old = Get-StateDoc
    $doc = [ordered]@{
        schema       = 2
        desired      = $null
        at           = (Get-Date).ToString('s')
        detail       = ''
        lastVerified = $null
        lastFailure  = $null
    }
    if ($old -and -not ($old.PSObject.Properties.Name -contains 'Corrupt')) {
        foreach ($k in 'desired', 'detail', 'lastVerified', 'lastFailure') {
            if ($old.PSObject.Properties.Name -contains $k) { $doc[$k] = $old.$k }
        }
        if (-not $doc.desired -and ($old.PSObject.Properties.Name -contains 'mode')) { $doc.desired = $old.mode }
    }
    return $doc
}

function Get-Desired {
    $d = Get-StateDoc
    if (-not $d) { return $null }
    if ($d.PSObject.Properties.Name -contains 'Corrupt') { return $null }
    if ($d.PSObject.Properties.Name -contains 'desired') { return $d.desired }
    if ($d.PSObject.Properties.Name -contains 'mode') { return $d.mode }
    return $null
}

function Get-LastVerified {
    $d = Get-StateDoc
    if (-not $d) { return $null }
    if ($d.PSObject.Properties.Name -contains 'Corrupt') { return $null }
    if ($d.PSObject.Properties.Name -contains 'lastVerified') { return $d.lastVerified }
    return $null
}

function Get-LastFailure {
    $d = Get-StateDoc
    if (-not $d) { return $null }
    if ($d.PSObject.Properties.Name -contains 'Corrupt') { return $null }
    if ($d.PSObject.Properties.Name -contains 'lastFailure') { return $d.lastFailure }
    return $null
}

function Save-Desired {
    # 只写期望态。不动 lastVerified / lastFailure。
    param([string]$Mode, [string]$Detail = '')
    $doc = New-StateDoc
    $doc.desired = $Mode
    $doc.at = (Get-Date).ToString('s')
    $doc.detail = $Detail
    try { Write-JsonAtomic -Path $script:NM.StateFile -Object $doc; return $true } catch { return $false }
}

function Test-RollbackGlobalSkip {
    <#
      V3/A04 + 可测性抽取。
      回滚时会不会因为"TUN 关不掉"而把 GLOBAL 也硬改成 DIRECT？
      那样会造出 TUN 开着 + GLOBAL=DIRECT 的死亡组合，正是 11-28 那次全断的成因。
      规则：目标状态是"TUN 关"、实际 TUN 还开着、且要回滚到的 GLOBAL 是 DIRECT
            → 此时跳过 GLOBAL，避免亲手拼出那个组合。
      抽成纯函数是为了能直接对行为下断言，而不是去源码里搜字符串。
    #>
    param(
        [bool]$TunTargetOff,
        [bool]$TunStillOn,
        [string]$SnapGlobal
    )
    $skip = ($TunTargetOff -and $TunStillOn -and ($SnapGlobal -eq 'DIRECT'))
    return [pscustomobject]@{
        Skip   = $skip
        Reason = $(if ($skip) { 'TUN 关不掉，跳过 GLOBAL 改动，避免造出「TUN 开着 + GLOBAL=DIRECT」的组合' } else { '' })
    }
}
function Get-NetEnvSignature {
    <# 网络环境指纹: 物理网卡名 + 主网关。用来判断历史快照是否还适用于当前网络。 #>
    try {
        $t = Get-NetTopology
        $parts = @($t.PhysRoutes | ForEach-Object { "$($_.Alias)|$($_.NextHop)" } | Sort-Object)
        return ($parts -join ';')
    } catch { return '' }
}

function Save-Verified {
    # 只有 Test-ModeAssert 全绿才能调这个
    param([string]$Mode, $Facts)
    $doc = New-StateDoc
    $doc.desired = $Mode
    $doc.at = (Get-Date).ToString('s')
    $doc.lastVerified = [ordered]@{
        mode   = $Mode
        at     = (Get-Date).ToString('s')
        global = $Facts.Global
        tun    = $Facts.TunEnable
        nic    = $Facts.TunNicState
        proxy  = $(if ($Facts.ProxyOn) { $Facts.ProxyServer } else { 'off' })
        egress = $Facts.EgressIp
        dns    = $(if (@($Facts.DnsFake).Count -gt 0) { 'fake-ip' } else { 'ok' })
        # 记下当时的网络环境，供 Get-LastGoodSnapshot 判断"换了网络后这份快照还算不算数"
        netEnv = (Get-NetEnvSignature)
    }
    $doc.lastFailure = $null
    try { Write-JsonAtomic -Path $script:NM.StateFile -Object $doc; return $true } catch { return $false }
}

function Save-Failure {
    param([string]$Mode, [string]$Reason)
    $doc = New-StateDoc
    if ($Mode) { $doc.desired = $Mode }
    $doc.at = (Get-Date).ToString('s')
    $doc.lastFailure = [ordered]@{ mode = $Mode; at = (Get-Date).ToString('s'); reason = $Reason }
    # 失败时把 lastVerified 作废 —— 不能留下"上次验证过"的假安全感
    $doc.lastVerified = $null
    try { Write-JsonAtomic -Path $script:NM.StateFile -Object $doc; return $true } catch { return $false }
}

function Save-State {
    # 兼容旧调用的别名: 等同 Save-Desired
    param([string]$Mode, [string]$Detail = '')
    return (Save-Desired -Mode $Mode -Detail $Detail)
}

function Get-State {
    # 兼容旧调用的别名: 返回期望态
    return (Get-Desired)
}

# ---------- 跨进程互斥锁 ----------
function ConvertTo-AgeSeconds {
    # 把锁里的时间戳换算成"多少秒之前"。
    # 血泪教训：ConvertFrom-Json 会把 ISO 字符串自动转成 [datetime]，
    # 此时再 [datetime]::Parse($j.at) 会拿到 "11/28/2026 23:11:27" 这种本地化字符串而抛异常，
    # 异常被吞掉后 age 永远停在 999999 —— 结果是"锁永远被判过期"，跨进程互斥形同虚设。
    param($Value)
    $dt = $null
    if ($Value -is [datetime]) { $dt = $Value }
    elseif ($Value) {
        $sval = [string]$Value
        if (-not [datetime]::TryParse($sval, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$dt)) {
            if (-not [datetime]::TryParse($sval, [ref]$dt)) { return 999999 }
        }
    }
    if (-not $dt) { return 999999 }
    $sec = ((Get-Date) - $dt).TotalSeconds
    if ($sec -lt 0) { return 0 }   # 时钟回拨时按刚发生处理，不当作过期
    return [int]$sec
}

# ============================================================
# 跨进程互斥（V3 重写）
# ------------------------------------------------------------
# V2 用"锁文件 + PID + 300 秒过期"模拟互斥，被审计指出 5 个漏洞：
#   活进程跑超过 300 秒被误判过期 / 读文件异常被当成过期 / 覆盖过期锁仍有竞态 /
#   只靠 PID 分不清任务实例 / dev 与 prod 可能各用一份锁文件。
# V3 直接改用操作系统命名 Mutex：
#   - 持有期间别人 WaitOne 一律拿不到（不存在"过期"概念，活多久都算持有）
#   - 持有进程被 kill 时内核自动释放，下一次 WaitOne 抛 AbandonedMutexException（视为拿到，并记台账）
#   - 名字是全局固定的，dev 与 prod 天然用同一把锁
#   - 不存在"读文件失败即判过期"这类推断
# info 文件只剩人类可读用途：谁在改、什么时候开始的。
# ============================================================
$script:NetMutexHandle = $null
$script:NetMutexDepth = 0
$script:NetMutexOwner = ''

function Get-NetMutexHandle {
    if (-not $script:NetMutexHandle) {
        $script:NetMutexHandle = [System.Threading.Mutex]::new($false, $script:NM.MutexName)
    }
    return $script:NetMutexHandle
}

function Write-NetLockInfo {
    param([string]$Owner = 'mode')
    try {
        $doc = [ordered]@{
            pid   = $PID
            owner = $Owner
            at    = (Get-Date).ToString('s')
            script = $PSCommandPath
        }
        Write-JsonAtomic -Path $script:NM.LockFile -Object $doc
    } catch { }
}

function Clear-NetLockInfo {
    try { Remove-Item -LiteralPath $script:NM.LockFile -Force -ErrorAction SilentlyContinue } catch { }
}

function Get-NetLockInfo {
    # 只用于显示"是谁"，读失败/文件损坏一律返回 Known=$false —— 绝不影响锁判定
    $f = $script:NM.LockFile
    if (-not (Test-Path $f)) { return [pscustomobject]@{ Known = $false; Owner = ''; Pid = 0; At = $null } }
    try {
        $j = Get-Content $f -Raw -Encoding utf8 | ConvertFrom-Json
        return [pscustomobject]@{ Known = $true; Owner = [string]$j.owner; Pid = [int]$j.pid; At = $j.at }
    } catch {
        return [pscustomobject]@{ Known = $false; Owner = ''; Pid = 0; At = $null }
    }
}

function Enter-NetLock {
    <#
      拿锁。成功 True，拿不到 False（调用方必须自己决定"等"还是"报忙"）。
      - 同进程重入直接成功（mode 内部调用 repair 不会自锁）
      - 进程被强杀后，内核释放；下一次 WaitOne 会抛 AbandonedMutexException，
        这在语义上等于"我们拿到了锁，但上一次是异常退出"，记一笔台账后继续。
    #>
    param(
        [string]$Owner = 'mode',
        [int]$WaitMs = 2000,
        [switch]$NoInfo
    )
    if ($script:NetMutexDepth -gt 0) { $script:NetMutexDepth++; return $true }

    $m = Get-NetMutexHandle
    $got = $false
    $abandoned = $false
    try {
        $got = $m.WaitOne($WaitMs)
    } catch [System.Threading.AbandonedMutexException] {
        $got = $true
        $abandoned = $true
    } catch {
        return $false
    }
    if (-not $got) { return $false }

    $script:NetMutexDepth = 1
    $script:NetMutexOwner = $Owner
    if (-not $NoInfo) { Write-NetLockInfo -Owner $Owner }
    if ($abandoned) {
        try {
            Write-Ledger -Action 'lock:abandoned' -Result 'warn' -Detail "上一次持有者异常退出，$Owner 接手"
        } catch { }
    }
    return $true
}

function Exit-NetLock {
    if ($script:NetMutexDepth -le 0) { return }
    $script:NetMutexDepth--
    if ($script:NetMutexDepth -gt 0) { return }
    try { Clear-NetLockInfo } catch { }
    try { (Get-NetMutexHandle).ReleaseMutex() } catch { }
    $script:NetMutexOwner = ''
}

function Get-NetLock {
    <#
      只查询，不获取。
      返回 Locked / Mine / Known / Owner / Pid / Age。
      Known=$false 表示 info 读不到 —— 但锁状态本身仍然可信（Mutex 说了算）。
    #>
    if ($script:NetMutexDepth -gt 0) {
        return [pscustomobject]@{ Locked = $true; Mine = $true; Known = $true; Owner = $script:NetMutexOwner; Pid = $PID; Age = 0 }
    }
    $m = Get-NetMutexHandle
    $got = $false
    try {
        $got = $m.WaitOne(0)
    } catch [System.Threading.AbandonedMutexException] {
        $got = $true
    } catch {
        return [pscustomobject]@{ Locked = $false; Mine = $false; Known = $false; Owner = ''; Pid = 0; Age = -1 }
    }
    if ($got) {
        try { $m.ReleaseMutex() } catch { }
        return [pscustomobject]@{ Locked = $false; Mine = $false; Known = $true; Owner = ''; Pid = 0; Age = 0 }
    }
    $info = Get-NetLockInfo
    return [pscustomobject]@{
        Locked = $true
        Mine   = $false
        Known  = $info.Known
        Owner  = $info.Owner
        Pid    = $info.Pid
        Age    = (ConvertTo-AgeSeconds -Value $info.At)
    }
}

function Test-NetLockBusy {
    # 供 GUI / rescue 一句话判断"现在有没有人在改网络"
    return (Get-NetLock).Locked
}
# ---------- 系统事实 + 模式断言 ----------
function Get-AllDnsSetup {
    <# A11: 返回对象里带 Known / Failed —— 枚举失败不能说成"没有 fake-ip 残留" #>
    $out = @()
    $failed = @()
    try {
        $nics = @(Get-NetAdapter -ErrorAction Stop | Where-Object { $_.Status -eq 'Up' })
    } catch {
        return [pscustomobject]@{ Known = $false; Items = @(); Failed = @('枚举网卡失败'); Reason = "枚举网卡失败: $($_.Exception.Message)" }
    }
    foreach ($nic in $nics) {
        try {
            $d = Get-DnsSetup -Alias $nic.Name
            # V3.1/B02: 带上 ifIndex —— 修 DNS 的动作必须能指名具体网卡，
            # 而不是"把物理网卡都重置一遍"。
            # 2026-12-03 修（误报）：加 IsTun。TUN 网卡自身的 198.18.0.2 是内核按
            # fake-ip-range 设的 DNS，属 TUN 正常状态；教训 1 讲的是**物理网卡**被钉成
            # 198.18.x 才会全断。不加这个标记，TUN 一 Up 就会被误判成 bad。
            $desc  = [string]$nic.InterfaceDescription
            $isTun = ($nic.Name -match '^(Meta|Clash|Mihomo|Tun)') -or ($desc -match 'Tunnel|wintun|Meta')
            if ($d) { $out += [pscustomobject]@{ Alias = $nic.Name; IfIndex = [int]$nic.ifIndex; Servers = $d.Servers; IsFakeIp = $d.IsFakeIp; IsTun = [bool]$isTun } }
            else { $failed += $nic.Name }
        } catch { $failed += $nic.Name }
    }
    return [pscustomobject]@{
        Known  = ($failed.Count -eq 0)
        Items  = $out
        Failed = $failed
        Reason = $(if ($failed.Count) { "这些网卡的 DNS 没读到: $($failed -join ', ')" } else { '' })
    }
}

function Get-SystemFacts {
    <#
      V3/A11 重写：每个字段都带"这一项本身查没查到"的标记。
      Known=$false 表示「查询失败/权限不足/状态未知」，上层必须显示未知，
      绝不能把查询失败折叠成 0 / 空 / false —— 那是把"不知道"说成"确认没有"。
    #>
    $f = [ordered]@{
        At               = (Get-Date).ToString('s')
        ClashProc        = $false
        ClashProcKnown   = $false
        ClashAlive       = $false
        ClashNote        = ''
        Global           = $null
        GlobalKnown      = $false
        TunRuntimeKnown  = $false
        TunRuntimeReason = ''
        TunEnable        = $null
        TunStack         = ''
        TunDevice        = ''
        TunNicKnown      = $false
        TunNicReason     = ''
        TunNics          = @()
        TunNic           = $null
        TunNicState      = 'unknown'
        TunNicUp         = $false
        TunNicAmbiguous  = $false
        ProxyKnown       = $false
        ProxyReason      = ''
        ProxyOn          = $false
        ProxyServer      = ''
        ProxyOwner       = 'unknown'
        DnsKnown         = $false
        DnsReason        = ''
        DnsAll           = @()
        DnsFake          = @()
        DnsFakeTun       = @()
        IsAdmin          = $false
        TunNicAdminNeeded= $false
        DnsFailed        = @()
        EgressIp         = ''
        EgressNote       = ''
        RouteTunnel      = $null
        RouteTunnelKnown = $false
    }

    # 1) 内核进程 / 管道
    try {
        $f.ClashProc = ($null -ne (Get-ClashProc))
        $f.ClashProcKnown = $true
    } catch { $f.ClashProcKnown = $false }
    $pipe = Get-MihomoPipeName
    $f.ClashAlive = [bool]$pipe
    if ($f.ClashProc -and -not $f.ClashAlive) {
        $f.ClashNote = '内核进程在跑，但 API 管道不可用（可能正在重启）'
    } elseif (-not $f.ClashProc -and $f.ClashProcKnown) {
        $f.ClashNote = '内核进程没在跑'
    } elseif (-not $f.ClashProcKnown) {
        $f.ClashNote = '读不到进程列表（查询失败）'
    }

    # 2) 内核里的 GLOBAL / TUN 运行时
    if ($f.ClashAlive) {
        try {
            $g = Get-GlobalNow
            if ($g) { $f.Global = $g; $f.GlobalKnown = $true }
        } catch { }
        $t = Get-TunRuntime
        if ($t) {
            $f.TunRuntimeKnown  = [bool]$t.Known
            $f.TunRuntimeReason = [string]$t.Reason
            if ($t.Known) {
                $f.TunEnable = $t.Enable
                $f.TunStack  = $t.Stack
                $f.TunDevice = $t.Device
            }
        } else {
            $f.TunRuntimeReason = 'Get-TunRuntime 没有返回'
        }
    } else {
        $f.TunRuntimeReason = '内核不可用，无法读取 TUN 运行时'
    }

    # 3) TUN 网卡（多张 + 与内核 device 比对）
    $q = Get-TunNicQuery -Device $f.TunDevice
    $f.TunNicKnown  = [bool]$q.Known
    $f.TunNicReason = [string]$q.Reason
    $f.TunNics      = @($q.Items)
    if ($q.Known) {
        if ($q.Items.Count -eq 0) {
            $f.TunNicState = 'absent'
        } else {
            # 有多张时：只要有一张 Up 就算"被接管"，并标记 ambiguous 让人知道不止一张
            $up = @($q.Items | Where-Object { $_.Status -eq 'Up' })
            $pick = if ($up.Count -gt 0) { $up[0] } else { $q.Items[0] }
            $f.TunNic         = $pick
            $f.TunNicState    = [string]$pick.Status
            $f.TunNicUp       = (@($q.Items | Where-Object { $_.Status -eq 'Up' }).Count -gt 0)
            $f.TunNicAmbiguous = ($q.Items.Count -gt 1)
        }
    } else {
        $f.TunNicState = 'unknown'
    }

    # 4) 系统代理
    $pr = Get-SysProxyState
    $f.ProxyKnown  = [bool]$pr.Known
    $f.ProxyReason = [string]$pr.Reason
    $f.ProxyOn     = [bool]$pr.Enabled
    $f.ProxyServer = [string]$pr.Server
    $f.ProxyOwner  = [string]$pr.Owner

    # 5) DNS
    $d = Get-AllDnsSetup
    $f.DnsKnown  = [bool]$d.Known
    $f.DnsReason = [string]$d.Reason
    $f.DnsAll    = @($d.Items)
    $f.DnsFailed = @($d.Failed)
    # V3.2 / F02：必须排除 IsTun。
    #   TUN 网卡(Meta)自己的 DNS = 198.18.0.2 是 mihomo 按 fake-ip-range 主动设的，
    #   属于 TUN 正常工作状态，不是污染。只有「物理网卡被钉到 198.18.x」才是
    #   2026-11-27 那次全断事故的形态（参见教训 1）。
    #   旧版没排除，导致 Meta 一 Up 就恒报「fake-ip 残留」，把正常工作态渲染成故障。
    $f.DnsFake    = @($f.DnsAll | Where-Object { $_.IsFakeIp -and -not $_.IsTun } | ForEach-Object { $_.Alias })
    $f.DnsFakeTun = @($f.DnsAll | Where-Object { $_.IsFakeIp -and $_.IsTun } | ForEach-Object { $_.Alias })
    $f.TunNicAdminNeeded = ($f.TunNicKnown -and -not $f.TunNicUp -and @($f.TunNics | Where-Object { $_.Status -eq 'Disabled' }).Count -gt 0)
    $f.IsAdmin = Test-NmAdmin

    # 6) 隧道路由（mihomo 全接管时会写 0.0.0.0/1 + 128.0.0.0/1）
    try {
        $all = @(Get-NetRoute -ErrorAction Stop | Where-Object { $_.DestinationPrefix -in @('0.0.0.0/0', '0.0.0.0/1', '128.0.0.0/1') })
        $f.RouteTunnel = @($all | Where-Object { $_.InterfaceAlias -match 'Meta|Clash|Mihomo|Tun' }).Count
        $f.RouteTunnelKnown = $true
    } catch {
        $f.RouteTunnel = $null
        $f.RouteTunnelKnown = $false
    }
    return [pscustomobject]$f
}
function Test-ModeAssert {
    # 唯一"切换算不算成功"的判定入口。返回 Verdict = verified | mismatch | unknown
    param(
        [ValidateSet('vps', 'daily')][string]$Target,
        [switch]$SkipEgress,
        $Facts
    )
    if (-not $Facts) { $Facts = Get-SystemFacts }
    $nm = $script:NM
    $items = [System.Collections.Generic.List[object]]::new()

    if ($Target -eq 'vps') {
        if (-not $Facts.ClashAlive) {
            $items.Add([pscustomobject]@{ Name = '内核存活'; State = 'bad'; Detail = $(if ($Facts.ClashNote) { "Clash 内核不可用：$($Facts.ClashNote)" } else { 'Clash 内核没在跑' }) })
        } else {
            $items.Add([pscustomobject]@{ Name = '内核存活'; State = 'ok'; Detail = '管道可用' })
            if (-not $Facts.GlobalKnown) {
                $items.Add([pscustomobject]@{ Name = 'GLOBAL 节点'; State = 'unknown'; Detail = '读不到当前 GLOBAL 节点（API 查询失败）' })
            } elseif ($Facts.Global -eq $nm.NodeVps -or $Facts.Global -eq $nm.NodeAlt) {
                $items.Add([pscustomobject]@{ Name = 'GLOBAL 节点'; State = 'ok'; Detail = "$($Facts.Global)" })
            } else {
                $items.Add([pscustomobject]@{ Name = 'GLOBAL 节点'; State = 'bad'; Detail = "现在是 $($Facts.Global)，期望 $($nm.NodeVps)" })
            }
        }
        if (-not $Facts.TunRuntimeKnown) {
            $items.Add([pscustomobject]@{ Name = 'TUN 运行时'; State = 'unknown'; Detail = "读不到内核 TUN 状态：$($Facts.TunRuntimeReason)" })
        } elseif ($Facts.TunEnable -eq $true) {
            $items.Add([pscustomobject]@{ Name = 'TUN 运行时'; State = 'ok'; Detail = "enable=True stack=$($Facts.TunStack)" })
        } else {
            $items.Add([pscustomobject]@{ Name = 'TUN 运行时'; State = 'bad'; Detail = "内核里 TUN 没开着(值: $($Facts.TunEnable))" })
        }
        if (-not $Facts.TunNicKnown) {
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡'; State = 'unknown'; Detail = "查不到网卡：$($Facts.TunNicReason)" })
        } elseif ($Facts.TunNicUp) {
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡'; State = 'ok'; Detail = "$($Facts.TunNic.Name) = Up$(if ($Facts.TunNicAmbiguous) { '（存在多张隧道网卡）' })" })
        } elseif ($Facts.TunNicState -eq 'absent') {
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡'; State = 'bad'; Detail = '内核说 TUN 开着，但系统里找不到隧道网卡(不一致)' })
        } else {
            # V3.2/F04：权限不足和"网络真有问题"必须能区分开。
            #   网卡是 Disabled 且当前不是管理员 —— 判定仍然是 bad（确实没接管），
            #   但要直接告诉用户"这是权限问题，提权重跑就能好"，而不是让他去查网络。
            $adminHint = ''
            if ($Facts.TunNicAdminNeeded -and -not $Facts.IsAdmin) {
                $adminHint = ' —— 这是权限问题：网卡被禁用需要管理员才能启用，请用 netfix.cmd 提权重跑'
            } elseif ($Facts.TunNicAdminNeeded) {
                $adminHint = ' —— 已是管理员，但启用后网卡仍未起来，属真实故障'
            }
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡'; State = 'bad'; Detail = "内核说 TUN 开着，网卡实际是 $($Facts.TunNicState)(不一致)$adminHint" })
        }
        # V3.2/F03：TUN 网卡自身的 DNS = fake-ip 是内核主动设的，属正常，
        #   单独记一条 info，免得以后再被当成"网卡 DNS 被污染"。
        if (@($Facts.DnsFakeTun).Count -gt 0) {
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡 DNS'; State = 'info'; Detail = "由内核设定为 fake-ip：$($Facts.DnsFakeTun -join ', ')(正常，不算污染)" })
        }
        if (-not $Facts.ProxyKnown) {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'unknown'; Detail = "读不到系统代理设置：$($Facts.ProxyReason)" })
        } elseif ($Facts.ProxyOn -and $Facts.ProxyOwner -eq 'clash') {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'ok'; Detail = $Facts.ProxyServer })
        } elseif ($Facts.ProxyOn -and $Facts.ProxyOwner -eq 'nano') {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'bad'; Detail = "被 Nano 抢走了($($Facts.ProxyServer))" })
        } elseif ($Facts.ProxyOn) {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'warn'; Detail = "指向了 $($Facts.ProxyServer)(不是 Clash)" })
        } else {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'bad'; Detail = '关着，但越南模式需要指向 Clash' })
        }
    }
    else {
        if (-not $Facts.ClashAlive) {
            $items.Add([pscustomobject]@{ Name = 'GLOBAL 节点'; State = 'skip'; Detail = '内核没在跑(日常模式可以没有 Clash)' })
        } elseif ($Facts.Global -eq 'DIRECT') {
            $items.Add([pscustomobject]@{ Name = 'GLOBAL 节点'; State = 'ok'; Detail = 'DIRECT' })
        } else {
            $items.Add([pscustomobject]@{ Name = 'GLOBAL 节点'; State = 'bad'; Detail = "现在是 $($Facts.Global)，期望 DIRECT" })
        }
        if ($Facts.TunEnable -eq $false) {
            $items.Add([pscustomobject]@{ Name = 'TUN 运行时'; State = 'ok'; Detail = 'enable=False' })
        } elseif (-not $Facts.TunRuntimeKnown) {
            # A11: 内核在跑但 TUN 状态读不到 —— 这是"不知道"，不是"关着"
            if ($Facts.ClashAlive) {
                $items.Add([pscustomobject]@{ Name = 'TUN 运行时'; State = 'unknown'; Detail = "读不到内核 TUN 状态：$($Facts.TunRuntimeReason)" })
            } else {
                $items.Add([pscustomobject]@{ Name = 'TUN 运行时'; State = 'skip'; Detail = '内核没在跑，无法确认 TUN 状态' })
            }
        } else {
            $items.Add([pscustomobject]@{ Name = 'TUN 运行时'; State = 'bad'; Detail = '内核里 TUN 仍开着' })
        }
        if (-not $Facts.TunNicKnown) {
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡'; State = 'unknown'; Detail = "查不到网卡：$($Facts.TunNicReason)" })
        } elseif ($Facts.TunNicUp) {
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡'; State = 'bad'; Detail = "$($Facts.TunNic.Name) 仍是 Up，流量还在被接管" })
        } elseif ($Facts.TunNicState -eq 'absent') {
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡'; State = 'ok'; Detail = '不存在' })
        } else {
            $items.Add([pscustomobject]@{ Name = 'TUN 网卡'; State = 'ok'; Detail = "存在但 $($Facts.TunNicState)(未接管)" })
        }
        if (-not $Facts.ProxyKnown) {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'unknown'; Detail = "读不到系统代理设置：$($Facts.ProxyReason)" })
        } elseif (-not $Facts.ProxyOn) {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'ok'; Detail = '关闭' })
        } elseif ($Facts.ProxyOwner -eq 'clash') {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'bad'; Detail = "仍指向 Clash($($Facts.ProxyServer))" })
        } else {
            $items.Add([pscustomobject]@{ Name = '系统代理'; State = 'warn'; Detail = "开启并指向 $($Facts.ProxyServer)(用户自己的代理，不是 netmode 留下)" })
        }
        if (-not $Facts.DnsKnown) {
            $items.Add([pscustomobject]@{ Name = '网卡 DNS'; State = 'unknown'; Detail = "DNS 没采集全，无法确认：$($Facts.DnsReason)" })
        } elseif (@($Facts.DnsFake).Count -gt 0) {
            $items.Add([pscustomobject]@{ Name = '网卡 DNS'; State = 'bad'; Detail = "物理网卡 DNS 指向 fake-ip: $($Facts.DnsFake -join ', ')" })
        } else {
            $items.Add([pscustomobject]@{ Name = '网卡 DNS'; State = 'ok'; Detail = '无 fake-ip 残留（TUN 网卡自身的 fake-ip DNS 不计入）' })
        }
    }

    # 出口(可选，慢)
    if (-not $SkipEgress) {
        # V3.2/F05：只有调用方显式打了 EgressInjected=$true 标记时才用注入值；
        #   真实采集的 Facts（Get-SystemFacts）即便带空 EgressIp 也必须照常探测 ——
        #   否则 mode.ps1 assert 会永远报「出口未知」。
        $egInjected = $false
        if ($Facts.PSObject.Properties.Name -contains 'EgressInjected') { $egInjected = [bool]$Facts.EgressInjected }
        $eg = $null
        if ($egInjected) {
            if ($Facts.EgressIp) {
                $eg = [pscustomobject]@{ Ip = [string]$Facts.EgressIp; Country = ''; City = ''; Org = ''; Injected = $true }
            }
        } else {
            $mp = Get-ClashPort
            $eg = if ($Target -eq 'vps') { Get-EgressInfo -Port $mp } else { Get-EgressInfo -Port $mp -Bypass }
            if (-not $eg) {
                for ($i = 1; $i -le 2; $i++) {
                    Start-Sleep -Milliseconds 900
                    $eg = if ($Target -eq 'vps') { Get-EgressInfo -Port $mp } else { Get-EgressInfo -Port $mp -Bypass }
                    if ($eg) { break }
                }
            }
        }
        $egText = if ($eg -and $eg.Injected) { "$($eg.Ip)（注入值，未做真实探测）" } else { Format-Egress $eg }
        if (-not $eg) {
            $items.Add([pscustomobject]@{ Name = '实际出口'; State = 'unknown'; Detail = '出口无法确认（探测三次都失败，或调用方未提供）' })
        } elseif ($Target -eq 'vps') {
            if ($eg.Ip -eq $nm.ExpectVn) {
                $items.Add([pscustomobject]@{ Name = '实际出口'; State = 'ok'; Detail = $egText })
            } else {
                $items.Add([pscustomobject]@{ Name = '实际出口'; State = 'bad'; Detail = "不是越南: $egText" })
            }
        } else {
            if ($eg.Ip -eq $nm.ExpectVn) {
                $items.Add([pscustomobject]@{ Name = '实际出口'; State = 'bad'; Detail = "日常模式出口仍是越南($($eg.Ip))" })
            } else {
                $items.Add([pscustomobject]@{ Name = '实际出口'; State = 'ok'; Detail = $egText })
            }
        }
        $Facts.EgressIp = $(if ($eg) { $eg.Ip } else { '' })
        $Facts.EgressNote = $egText
    }

    $bads    = @($items | Where-Object { $_.State -eq 'bad' })
    $unknown = @($items | Where-Object { $_.State -eq 'unknown' })
    $verdict = if ($bads.Count -gt 0) { 'mismatch' } elseif ($unknown.Count -gt 0) { 'unknown' } else { 'verified' }
    $reason  = if ($bads.Count -gt 0) { ($bads | ForEach-Object { "$($_.Name): $($_.Detail)" }) -join ' / ' }
               elseif ($unknown.Count -gt 0) { ($unknown | ForEach-Object { "$($_.Name): $($_.Detail)" }) -join ' / ' }
               else { '' }

    return [pscustomobject]@{
        Verdict = $verdict
        Items   = $items
        Facts   = $Facts
        Reason  = $reason
        Bad     = $bads.Count
        Unknown = $unknown.Count
    }
}

# ---------- 杂项 ----------
function Open-Url {
    param([string]$Url)
    try { Start-Process $Url | Out-Null; return $true } catch { return $false }
}

function Start-ClashVerge {
    $nm = $script:NM
    if (Get-ClashProc | Where-Object { $_.Name -eq 'clash-verge' }) { return $true }
    if (-not (Test-Path $nm.ClashExe)) { return $false }
    try { Start-Process -FilePath $nm.ClashExe | Out-Null } catch { return $false }
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 750
        if (Get-MihomoPipeName) { return $true }
    }
    return $false
}

# ---------- 浏览器 CDP（读检测页分数用）----------
function Get-CdpPage {
    # 列出调试端口下的页面
    param([int]$Port = 9222, [string]$UrlLike = 'ip.net.coffee')
    try {
        $j = curl.exe -s --max-time 4 "http://127.0.0.1:$Port/json" 2>$null | Out-String
        $t = $j | ConvertFrom-Json -ErrorAction Stop
        return @($t | Where-Object { $_.type -eq 'page' -and $_.url -like "*$UrlLike*" })
    } catch { return @() }
}

function Invoke-Cdp {
    # 极简 CDP 调用：连一次、发一条、收一条、断开
    param(
        [Parameter(Mandatory)] [string]$WsUrl,
        [Parameter(Mandatory)] [string]$Method,
        [hashtable]$Params = @{},
        [int]$TimeoutMs = 25000,
        [int]$BufferSize = 400000
    )
    $ws = $null
    try {
        $ws = [System.Net.WebSockets.ClientWebSocket]::new()
        $ct = [System.Threading.CancellationToken]::None
        $ws.ConnectAsync([Uri]$WsUrl, $ct).Wait($TimeoutMs) | Out-Null
        $msg = @{ id = 1; method = $Method; params = $Params } | ConvertTo-Json -Depth 10 -Compress
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($msg)
        $ws.SendAsync([System.ArraySegment[byte]]::new($bytes), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $ct).Wait($TimeoutMs) | Out-Null
        $buf = New-Object byte[] $BufferSize
        $sb = [System.Text.StringBuilder]::new()
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
            $res = $ws.ReceiveAsync([System.ArraySegment[byte]]::new($buf), $ct).Result
            [void]$sb.Append([System.Text.Encoding]::UTF8.GetString($buf, 0, $res.Count))
            if ($res.EndOfMessage) {
                $obj = $sb.ToString() | ConvertFrom-Json -ErrorAction SilentlyContinue
                if ($obj -and $obj.id -eq 1) { return $obj }
                [void]$sb.Clear()
            }
        }
        return $null
    } catch { return $null } finally { if ($ws) { try { $ws.Dispose() } catch {} } }
}

function Get-DetectPageText {
    param([int]$Port = 9222)
    $pg = Get-CdpPage -Port $Port | Select-Object -First 1
    if (-not $pg) { return $null }
    $r = Invoke-Cdp -WsUrl $pg.webSocketDebuggerUrl -Method 'Runtime.evaluate' `
        -Params @{ expression = 'document.body.innerText'; returnByValue = $true }
    if ($r -and $r.result -and $r.result.result) { return [string]$r.result.result.value }
    return $null
}

function Start-DetectChrome {
    # 用专用 profile 以调试端口打开检测页（不改动桌面快捷方式）
    param([int]$Port = 9222, [string]$Url = 'https://ip.net.coffee/claude')
    $cands = @(
        (Join-Path $env:LOCALAPPDATA 'Google\Chrome\Application\chrome.exe'),
        (Join-Path $env:ProgramFiles 'Google\Chrome\Application\chrome.exe'),
        'C:\Program Files (x86)\Google\Chrome\Application\chrome.exe'
    )
    $chrome = $cands | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $chrome) { return $false }
    $prof = $script:NM.ChromeProfile
    $running = @(Get-CimInstance Win32_Process -Filter "Name='chrome.exe'" -ErrorAction SilentlyContinue |
                 Where-Object { $_.CommandLine -like "*$prof*" -and $_.CommandLine -like '*remote-debugging-port*' })
    if ($running.Count -eq 0) {
        $a = @(
            "--user-data-dir=$prof", '--lang=vi', '--accept-lang=vi-VN,vi,en-US,en',
            '--no-first-run', '--no-default-browser-check', "--remote-debugging-port=$Port", $Url
        )
        Start-Process -FilePath $chrome -ArgumentList $a | Out-Null
    }
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        if (Get-CdpPage -Port $Port) { return $true }
    }
    return $false
}
