#requires -version 7
<#
  netmode / repair.ps1 —— 对症修复
  ------------------------------------------------------------
  用法:
    pwsh -File repair.ps1 -Action <动作名>      修一项
    pwsh -File repair.ps1 -FixAll               按体检结果依次修所有 bad 项
    pwsh -File repair.ps1 -List                 列出全部可用动作

  动作分两类:
    免提权 —— 本脚本直接做(切节点/改系统代理/开关 TUN/flush DNS/启动 Clash/改用户注册表)
    需提权 —— 调 lib\elevate.ps1, 由 UAC 授权后执行, 一次只做一件小事

  每个动作都是幂等的, 且改动前把原值写进 logs\repair-<ts>.log
#>

param(
    [string]$Action = '',
    [switch]$FixAll,
    [switch]$Yes,       # C01: 一键修复是实验性功能，必须显式 -Yes 才会真的动手
    [switch]$List
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\core.ps1')

$nm = $script:NM
$script:RepairLog = Join-Path $nm.LogDir ("repair-{0}.log" -f (Get-Date).ToString('yyyyMMdd-HHmmss'))
if (-not (Test-Path $nm.LogDir)) { New-Item -ItemType Directory -Force -Path $nm.LogDir | Out-Null }

function RL {
    param([string]$m)
    Add-Content -Path $script:RepairLog -Value ("[{0}] {1}" -f (Get-Date).ToString('HH:mm:ss'), $m) -Encoding utf8
}

# V3/A10: 不修改网络状态的动作用白名单列出；其余动作在执行期间必须持有全局网络互斥，
# 与 mode.ps1 / rescue.ps1 / GUI 遵守同一协议（同一把 OS 命名 Mutex，跨进程有效）。
$script:ReadOnlyActions = @('open-portal', 'open-ncpa', 'open-clash-gui', 'open-detector', 'rescue')

$ACTIONS = [ordered]@{
    'start-clash'    = @{ Elevate = $false; Desc = '启动 Clash Verge 并等内核管道就绪' }
    'fix-service'    = @{ Elevate = $true;  Desc = '把 clash_verge_service 设为 Automatic 并启动' }
    'flush-dns'      = @{ Elevate = $false; Desc = '清空 DNS 缓存' }
    'reset-nic-dns'  = @{ Elevate = $true;  Desc = '把物理网卡 DNS 恢复成 DHCP 下发（救命动作）' }
    'open-portal'    = @{ Elevate = $false; Desc = '只在拿到真实认证跳转地址时打开认证页；拿不到就如实报告' }
    'open-ncpa'      = @{ Elevate = $false; Desc = '打开网络连接面板' }
    'rescue'         = @{ Elevate = $false; Desc = '启动独立紧急恢复工具（独立窗口，先只读检查）' }
    'chain-vn'       = @{ Elevate = $false; Desc = 'GLOBAL 切到 reality（越南主线路）' }
    'chain-hys'      = @{ Elevate = $false; Desc = 'GLOBAL 切到 hysteria2（越南备用线路）' }
    'tun-on'         = @{ Elevate = $false; Desc = '运行时开启 TUN（免提权、不断线）' }
    'tun-off'        = @{ Elevate = $false; Desc = '运行时关闭 TUN' }
    'proxy-clash'    = @{ Elevate = $false; Desc = '系统代理指向 Clash 7897' }
    'proxy-off'      = @{ Elevate = $false; Desc = '关闭系统代理' }
    'fix-profiles'   = @{ Elevate = $false; Desc = '把 profiles.yaml 重写成最小格式（带备份）' }
    'set-geo'        = @{ Elevate = $false; Desc = '把 HKCU Geo\Nation 设为 251（越南）' }
    'set-tz'         = @{ Elevate = $true;  Desc = '时区设为 +07:00 并禁用 tzautoupdate' }
    'fix-tzupdate'   = @{ Elevate = $true;  Desc = '只禁用 tzautoupdate' }
    'set-doh'        = @{ Elevate = $true;  Desc = '写 Chrome/Edge 的 DoH 策略' }
    'lock-metric'    = @{ Elevate = $true;  Desc = '锁定有线优先（有线 10 / WiFi 60）' }
    'unlock-metric'  = @{ Elevate = $true;  Desc = '把度量恢复成自动' }
    'disable-v6'     = @{ Elevate = $true;  Desc = '在物理网卡上禁用 IPv6 绑定' }
    'open-clash-gui' = @{ Elevate = $false; Desc = '打开 Clash Verge 窗口' }
    'open-detector'  = @{ Elevate = $false; Desc = '打开检测页 ip.net.coffee/claude' }
}

if ($List) {
    Write-Host ''
    foreach ($k in $ACTIONS.Keys) {
        $a = $ACTIONS[$k]
        $tag = if ($a.Elevate) { '[UAC]' } else { '[---]' }
        Write-Host ("  {0} {1,-16} {2}" -f $tag, $k, $a.Desc) -ForegroundColor $(if ($a.Elevate) { 'Yellow' } else { 'Green' })
    }
    Write-Host ''
    return
}

# ---------- 提权桥 ----------
function Invoke-Elevated {
    param([string]$Task, [int]$IfIndex = 0, [int]$IfIndex2 = 0)

    $elev = Join-Path $nm.Root 'lib\elevate.ps1'
    if (-not (Test-Path $elev)) { return [pscustomobject]@{ Ok = $false; Detail = 'elevate.ps1 缺失' } }

    # B03: 每次提权都用唯一的 RunId，结束后只读"这一次"的日志。
    # 旧版按 elevate-<task>-*.log 里最新的那个取结果 —— 只要上一次同任务的日志还在，
    # 这次失败也会被读成成功。那是最坏的一种误报成功。
    # C03：RunId 必须是真正独立的标识。原来用"时间戳+PID"，同一秒内并发 / 同一进程
    # 连续两次调用会撞成同一个名字，日志就分不清是哪一次。改用 GUID。
    $runId = '{0}-{1}' -f (Get-Date).ToString('yyyyMMdd-HHmmss'), ([guid]::NewGuid().ToString('N').Substring(0, 10))
    # C03：路径里可能有空格（用户可能把项目放在 "C:\Users\peter\My Tools\..." 下面）。
    # Start-Process 的 -ArgumentList 是直接拼成命令行的，路径必须自己带引号。
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $elev),
                 '-Task', $Task, '-RunId', $runId, '-LogDir', ('"{0}"' -f $nm.LogDir))
    if ($IfIndex -gt 0)  { $argList += @('-IfIndex', $IfIndex) }
    if ($IfIndex2 -gt 0) { $argList += @('-IfIndex2', $IfIndex2) }

    RL "elevate: task=$Task if=$IfIndex/$IfIndex2 runid=$runId"
    try {
        $p = Start-Process -FilePath 'pwsh' -ArgumentList $argList -Verb RunAs -PassThru -WindowStyle Hidden
    } catch {
        RL "elevate FAILED to launch (UAC 被取消?): $($_.Exception.Message)"
        return [pscustomobject]@{ Ok = $false; Detail = 'UAC 授权未通过或已取消' }
    }
    # 最多等 90 秒, 不无限阻塞调用方(GUI 也不会卡死)
    if (-not $p.WaitForExit(90000)) {
        # C03：超时后不能只是 kill 一下就当它死了。必须先确认它真的结束，
        # 否则那个提权进程可能还在后台改系统设置 —— 而我们会以为它没动过。
        RL 'elevate TIMEOUT after 90s'
        $killed = $false
        try { $p.Kill(); $killed = $p.WaitForExit(5000) } catch { $killed = $false }
        if ($killed) {
            return [pscustomobject]@{ Ok = $false; State = 'fail'; Detail = '提权任务 90 秒未完成，已强制结束（结果未知）' }
        }
        return [pscustomobject]@{ Ok = $false; State = 'unknown'; Detail = "提权任务 90 秒未完成，而且强制结束也没成功（PID $($p.Id) 可能仍在运行）—— 请用任务管理器确认后再操作" }
    }
    $exitCode = $null
    try { $p.Refresh(); $exitCode = $p.ExitCode } catch { }

    $logPath = Join-Path $nm.LogDir ("elevate-{0}-{1}.log" -f $Task, $runId)
    $resultLine = ''
    if (Test-Path $logPath) {
        $resultLine = (Get-Content $logPath -Encoding utf8 | Where-Object { $_ -match 'RESULT:' } | Select-Object -Last 1)
    }
    RL "elevate result: exit=$exitCode log=$logPath line=$resultLine"

    if (-not $resultLine) {
        return [pscustomobject]@{ Ok = $false; State = 'unknown'; Detail = "提权进程结束了，但本次($runId)没有留下结果行（exit=$exitCode）—— 无法确认，按未完成处理" }
    }
    $detail = $resultLine -replace '^.*RESULT:\s*', ''
    if ($resultLine -match 'RESULT:\s*OK') {
        if ($null -eq $exitCode) {
            # C03：日志说 OK，但拿不到退出码 —— 这不是"成功"，是"未验证"。
            return [pscustomobject]@{ Ok = $false; State = 'unknown'; Detail = "日志自称 OK，但拿不到提权进程的退出码 —— 无法验证，按未验证处理（$detail）" }
        }
        if ($exitCode -ne 0) {
            return [pscustomobject]@{ Ok = $false; State = 'fail'; Detail = "日志自称 OK，但提权进程退出码 $exitCode —— 不采信，按失败处理（$detail）" }
        }
        return [pscustomobject]@{ Ok = $true; State = 'ok'; Detail = $detail }
    }
    if ($resultLine -match 'RESULT:\s*SKIP') {
        # 目标全部被跳过（例如所有网卡都是静态 DNS）：这是"没做"，不是"修好了"
        return [pscustomobject]@{ Ok = $false; State = 'skip'; Detail = "本次没有实际改动任何目标（$detail）" }
    }
    return [pscustomobject]@{ Ok = $false; State = 'fail'; Detail = $detail }
}

function Get-PhysIfIndexes {
    $phys = @(Get-NetAdapter -Physical -ErrorAction SilentlyContinue | Where-Object { $_.Status -eq 'Up' } | Sort-Object ifIndex)
    $a = 0; $b = 0
    if ($phys.Count -ge 1) { $a = [int]$phys[0].ifIndex }
    if ($phys.Count -ge 2) { $b = [int]$phys[1].ifIndex }
    return @($a, $b)
}

# 有线优先: 找出路由表里"非 WiFi 的那张"
function Get-WiredAndWifiIndex {
    $topo = Get-NetTopology
    $wired = $null; $wifi = $null
    foreach ($r in $topo.Routes) {
        $n = $topo.Nics | Where-Object { $_.ifIndex -eq $r.IfIndex } | Select-Object -First 1
        $isWifi = ($r.Alias -match 'WLAN|Wi-Fi|无线') -or ($n -and $n.InterfaceDescription -match 'Wi-Fi|Wireless|MediaTek|Intel\(R\) Wi')
        if ($isWifi) { if (-not $wifi) { $wifi = [int]$r.IfIndex } }
        else { if (-not $wired) { $wired = [int]$r.IfIndex } }
    }
    return @($wired, $wifi)
}

function Set-VergeYamlTun {
    param([bool]$Enable)
    $f = $nm.VergeYaml
    if (-not (Test-Path $f)) { return $false }
    $txt = Get-Content $f -Raw -Encoding utf8
    $new = if ($Enable) { 'enable_tun_mode: true' } else { 'enable_tun_mode: false' }
    if ($txt -match '(?m)^\s*enable_tun_mode:\s*\S+') {
        $txt2 = $txt -replace '(?m)^(\s*)enable_tun_mode:\s*\S+', $new
    } else {
        $txt2 = $txt.TrimEnd() + "`r`n" + $new + "`r`n"
    }
    if ($txt2 -ne $txt) {
        $bak = "$f.bak-" + (Get-Date).ToString('yyyyMMdd-HHmmss')
        Copy-Item $f $bak -Force
        RL "verge.yaml backed up -> $bak"
        Set-Content -Path $f -Value $txt2 -Encoding utf8 -NoNewline
        RL "verge.yaml enable_tun_mode -> $Enable"
    }
    return $true
}

function Repair-FixProfiles {
    $p = $nm.ProfilesYaml
    if (-not (Test-Path $p)) { return [pscustomobject]@{ Ok = $false; Detail = 'profiles.yaml 不存在' } }

    $txt = Get-Content $p -Raw -Encoding utf8
    # 抓出现有 profile 条目(uid/type/name/file), 丢掉其它一切字段
    $blocks = [regex]::Matches($txt, '(?s)-\s*uid:\s*(\S+)(.*?)(?=\n\s*-\s*uid:|\z)')
    if ($blocks.Count -eq 0) { return [pscustomobject]@{ Ok = $false; Detail = '解析不到任何 profile 条目, 不敢重写' } }

    $lines = @('items:')
    $firstUid = ''
    foreach ($b in $blocks) {
        $uid  = $b.Groups[1].Value.Trim()
        $rest = $b.Groups[2].Value
        $name = (([regex]::Match($rest, '(?m)^\s*name:\s*(.+)$')).Groups[1].Value).Trim().Trim("'").Trim('"')
        $file = (([regex]::Match($rest, '(?m)^\s*file:\s*(.+)$')).Groups[1].Value).Trim().Trim("'").Trim('"')
        $type = (([regex]::Match($rest, '(?m)^\s*type:\s*(.+)$')).Groups[1].Value).Trim().Trim("'").Trim('"')
        if (-not $type) { $type = 'local' }
        if (-not $firstUid) { $firstUid = $uid }
        $lines += "  - uid: $uid"
        $lines += "    type: $type"
        if ($name) { $lines += "    name: $name" }
        if ($file) { $lines += "    file: $file" }
    }
    $cur = ([regex]::Match($txt, '(?m)^\s*current:\s*(\S+)')).Groups[1].Value.Trim()
    if (-not $cur) { $cur = $firstUid }
    $out = @("current: $cur") + $lines

    $bak = "$p.bak-" + (Get-Date).ToString('yyyyMMdd-HHmmss')
    Copy-Item $p $bak -Force
    RL "profiles.yaml backed up -> $bak"
    Set-Content -Path $p -Value ($out -join "`r`n") -Encoding utf8
    RL ("profiles.yaml rewritten: current={0} items={1}" -f $cur, $blocks.Count)
    return [pscustomobject]@{ Ok = $true; Detail = "已重写 $($blocks.Count) 个条目, current=$cur" }
}

# ---------- 执行 ----------
function Invoke-Repair {
    param([string]$Name)

    if (-not $ACTIONS.Contains($Name)) {
        Write-Bad "未知动作: $Name（用 -List 看全部）"
        return [pscustomobject]@{ Ok = $false; Detail = '未知动作' }
    }
    Write-Step "执行: $Name"
    RL "== action: $Name"

    # A10: 修改类动作先拿锁；拿不到就如实拒绝，不排队、不硬来
    $needsLock = ($Name -notin $script:ReadOnlyActions)
    if ($needsLock) {
        if (-not (Enter-NetLock -Owner "repair:$Name" -WaitMs 2500)) {
            $lk = Get-NetLock
            $who = if ($lk.Known) { "$($lk.Owner) / PID $($lk.Pid)" } else { '身份未知' }
            Write-Bad "另一个操作正在改网络（占用者: $who），本次不执行"
            RL "== action: $Name refused (lock held by $who)"
            return [pscustomobject]@{ Ok = $false; Detail = "被其他操作占用，未执行（$who）" }
        }
    }

    try {
    $r = switch ($Name) {

        'start-clash' {
            $ok = Start-ClashVerge
            [pscustomobject]@{ Ok = $ok; Detail = if ($ok) { 'Clash Verge 已启动，内核管道就绪' } else { '启动失败或 30 秒内内核没就绪' } }
        }

        'fix-service' { Invoke-Elevated -Task 'fix-service' }

        'flush-dns' {
            # B07: 原生命令失败时不抛异常，只把退出码放进 $LASTEXITCODE。
            $global:LASTEXITCODE = 0
            & ipconfig /flushdns | Out-Null
            $fc = $global:LASTEXITCODE
            RL "ipconfig /flushdns exit=$fc"
            if ($fc -ne 0) {
                [pscustomobject]@{ Ok = $false; Detail = "ipconfig /flushdns 退出码 $fc —— 缓存没清成功" }
            } else {
                [pscustomobject]@{ Ok = $true; Detail = 'DNS 缓存已清空（退出码 0）' }
            }
        }

        'reset-nic-dns' {
            # B02: 只对"确实被 fake-ip 网段污染"的网卡动手，并指名具体 ifIndex。
            # 旧版把物理网卡列表整批传下去 —— 即使没有任何污染也会重置，
            # 等于用批量重置掩盖了"根本不需要动"这件事，还可能覆盖用户手工配置的 DNS。
            $polluted = @()
            try {
                $dns = Get-AllDnsSetup
                if ($dns.Known -eq $false -and @($dns.Items).Count -eq 0) {
                    RL "reset-nic-dns: DNS 枚举失败，不敢猜目标"
                    return [pscustomobject]@{ Ok = $false; Detail = "读不到网卡 DNS 现状（$($dns.Reason)）—— 没有做任何修改" }
                }
                # 2026-12-03 修：必须排除 IsTun —— TUN 网卡的 198.18.0.2 是内核按
                # fake-ip-range 自己设的，重置它等于把正在工作的 TUN 的 DNS 打掉，
                # 反而制造"内核没接管"的假象。本动作只针对被污染的**物理**网卡。
                $polluted = @($dns.Items | Where-Object { $_.IsFakeIp -and -not $_.IsTun } | ForEach-Object { [int]$_.IfIndex } | Where-Object { $_ -gt 0 } | Select-Object -Unique)
            } catch {
                RL "reset-nic-dns: 探测失败 $($_.Exception.Message)"
                $polluted = @()
            }
            if ($polluted.Count -eq 0) {
                [pscustomobject]@{ Ok = $false; Detail = '没有网卡被指向 198.18.x / 198.19.x，不需要重置 DNS（本动作什么都没做）' }
            } else {
                $i1 = [int]$polluted[0]
                $i2 = if ($polluted.Count -gt 1) { [int]$polluted[1] } else { 0 }
                RL "reset-nic-dns targets: $($polluted -join ',')"
                Invoke-Elevated -Task 'reset-nic-dns' -IfIndex $i1 -IfIndex2 $i2
            }
        }

        'open-portal' {
            # 阶段4 修正：只有拿到真实认证跳转地址才打开页面。
            # 拿不到就明确报告"无法确认认证页"，绝不拿 204 探针地址 www 冒充（旧版会打开
            # http://connect.rom.miui.com/generate_204，那是个返回 204 的空端点，打开没有任何意义，
            # 却让台账记成 OK —— 这就是"误报成功"的来源）。
            $layers = Get-ConnectivityLayers
            $cause  = Resolve-EgressCause -Layers $layers
            if ($cause.Verdict -eq 'portal' -and $layers.Redirect) {
                $okOpen = Open-Url $layers.Redirect
                [pscustomobject]@{ Ok = $okOpen; Detail = "已打开认证页 $($layers.Redirect)（登录完请再体检一次确认）" }
            } elseif ($cause.Verdict -eq 'portal-suspect') {
                [pscustomobject]@{ Ok = $false; Detail = '204 探针被拦截但拿不到跳转地址 —— 无法确认是校园网认证，没有打开任何页面。请手动用浏览器访问任意 http 站点观察' }
            } elseif ($cause.Verdict -eq 'tunnel') {
                [pscustomobject]@{ Ok = $false; Detail = "这不是校园网问题（$($cause.Detail)），请用 rescue 动作" }
            } else {
                [pscustomobject]@{ Ok = $false; Detail = "当前不是校园网认证问题（归因: $($cause.Verdict)），没有打开任何页面。$($cause.Detail)" }
            }
        }

        'rescue' {
            # 调独立紧急恢复工具（只读检查模式，真正执行由用户决定）
            $rescue = Join-Path $PSScriptRoot 'rescue.ps1'
            if (-not (Test-Path $rescue)) {
                [pscustomobject]@{ Ok = $false; Detail = "找不到紧急恢复工具: $rescue" }
            } else {
                # B01: 这里必须真的只读 —— 传 -CheckOnly，不再只是嘴上说说。
                $p = Start-Process -FilePath 'pwsh' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-NoExit', '-File', $rescue, '-CheckOnly') -PassThru -ErrorAction SilentlyContinue
                [pscustomobject]@{ Ok = [bool]$p; Detail = "已在独立窗口启动紧急恢复的【只读检查】（PID $($p.Id)）—— 它不会改任何设置。看清状态后想要真正修复，请自己运行 rescue-admin.cmd run" }
            }
        }

        'open-ncpa' { [pscustomobject]@{ Ok = (Open-Url 'ncpa.cpl'); Detail = '已打开网络连接' } }

        'chain-vn' {
            try { Set-GlobalNode -Name $nm.NodeVps; [pscustomobject]@{ Ok = $true; Detail = "GLOBAL -> $($nm.NodeVps)" } }
            catch { [pscustomobject]@{ Ok = $false; Detail = $_.Exception.Message } }
        }

        'chain-hys' {
            try { Set-GlobalNode -Name $nm.NodeAlt; [pscustomobject]@{ Ok = $true; Detail = "GLOBAL -> $($nm.NodeAlt)" } }
            catch { [pscustomobject]@{ Ok = $false; Detail = $_.Exception.Message } }
        }

        'tun-on' {
            try {
                $r2 = Set-TunRuntime -Enable $true
                Set-VergeYamlTun -Enable $true | Out-Null
                $t = Get-TunRuntime
                [pscustomobject]@{ Ok = ($r2.Status -in @(200, 204) -and $t.Enable); Detail = "HTTP $($r2.Status); 运行时 TUN=$($t.Enable)" }
            } catch { [pscustomobject]@{ Ok = $false; Detail = $_.Exception.Message } }
        }

        'tun-off' {
            try {
                $r2 = Set-TunRuntime -Enable $false
                Set-VergeYamlTun -Enable $false | Out-Null
                $t = Get-TunRuntime
                [pscustomobject]@{ Ok = ($r2.Status -in @(200, 204) -and -not $t.Enable); Detail = "HTTP $($r2.Status); 运行时 TUN=$($t.Enable)" }
            } catch { [pscustomobject]@{ Ok = $false; Detail = $_.Exception.Message } }
        }

        'proxy-clash' {
            $mp = Get-ClashPort
            Set-SysProxyServer -Server "http://127.0.0.1:$mp"
            $s = Get-SysProxyState
            [pscustomobject]@{ Ok = ($s.Enabled -and $s.Owner -eq 'clash'); Detail = "ProxyEnable=$([int]$s.Enabled) Owner=$($s.Owner)" }
        }

        'proxy-off' {
            Set-SysProxyServer -Server 'off'
            $s = Get-SysProxyState
            [pscustomobject]@{ Ok = (-not $s.Enabled); Detail = "ProxyEnable=$([int]$s.Enabled)" }
        }

        'fix-profiles' { Repair-FixProfiles }

        'set-geo' {
            try {
                Set-ItemProperty -Path 'HKCU:\Control Panel\International\Geo' -Name Nation -Value '251' -ErrorAction Stop
                $g = (Get-ItemProperty 'HKCU:\Control Panel\International\Geo').Nation
                [pscustomobject]@{ Ok = ($g -eq 251); Detail = "Geo\Nation = $g" }
            } catch { [pscustomobject]@{ Ok = $false; Detail = $_.Exception.Message } }
        }

        'set-tz'       { Invoke-Elevated -Task 'set-tz' }
        'fix-tzupdate' { Invoke-Elevated -Task 'fix-tzupdate' }
        'set-doh'      { Invoke-Elevated -Task 'set-doh' }

        'lock-metric' {
            $idx = Get-WiredAndWifiIndex
            if (-not $idx[0] -or -not $idx[1]) {
                [pscustomobject]@{ Ok = $false; Detail = '找不到「有线 + WiFi」两张同时在线网卡, 无法锁定' }
            } else {
                Invoke-Elevated -Task 'lock-metric' -IfIndex $idx[0] -IfIndex2 $idx[1]
            }
        }

        'unlock-metric' {
            $idx = Get-PhysIfIndexes
            Invoke-Elevated -Task 'unlock-metric' -IfIndex $idx[0] -IfIndex2 $idx[1]
        }

        'disable-v6' {
            $idx = Get-WiredAndWifiIndex
            if (-not $idx[0]) { [pscustomobject]@{ Ok = $false; Detail = '没有 Up 的物理网卡' } }
            else { Invoke-Elevated -Task 'disable-v6' -IfIndex $idx[0] -IfIndex2 $idx[1] }
        }

        'open-clash-gui' {
            [pscustomobject]@{ Ok = (Start-ClashVerge); Detail = 'Clash Verge 已拉起（或本来就在跑）' }
        }

        'open-detector' {
            [pscustomobject]@{ Ok = (Open-Url 'https://ip.net.coffee/claude'); Detail = '已打开检测页' }
        }
    }

    if ($r.Ok) { Write-Ok $r.Detail } else { Write-Bad $r.Detail }
    RL ("result: {0} | {1}" -f $(if ($r.Ok) { 'OK' } else { 'FAIL' }), $r.Detail)
    Write-Ledger -Action "repair:$Name" -Result $(if ($r.Ok) { 'ok' } else { 'fail' }) -Detail $r.Detail
    return $r
    } finally {
        # A10: 无论成功失败还是中途抛异常，锁都要还回去
        if ($needsLock) { Exit-NetLock }
    }
}

# ---------- 主逻辑 ----------
Write-Host ''
Write-Host '  ============================================' -ForegroundColor DarkCyan
Write-Host '    netmode  ·  修复' -ForegroundColor White
Write-Host '  ============================================' -ForegroundColor DarkCyan

if ($FixAll -and -not $Yes) {
    # C01：还没过真实验收之前，一键修复按"实验性功能"处理 —— 默认不执行。
    # 它会连续改动多份系统设置；在真实断网/回滚/权限这些场景没实测过之前，
    # 让它默认可用等于把风险交给运气。要跑就显式加 -Yes。
    Write-Host ''
    Write-Bad '一键修复（FixAll）目前是实验性功能，默认不执行。'
    Write-Host '  它会在一次流程里连续改动多份系统设置，而"真实断网 / 回滚失败 / 权限不足"' -ForegroundColor DarkGray
    Write-Host '  这些场景还没有实测过。要运行请显式加 -Yes：' -ForegroundColor DarkGray
    Write-Host '      pwsh -File repair.ps1 -FixAll -Yes' -ForegroundColor Cyan
    Write-Host '  或者更稳的做法：在界面上逐个点单项修复（每一项都能单独看结果）。' -ForegroundColor DarkGray
    Write-Host ''
    return
}

if ($FixAll) {
    # B06: 一键修复的整体一致性。三条硬规矩:
    #  1) 只自动跑"确定安全"的动作白名单。时区 / 地区 / 浏览器策略 / IPv6 / 网卡度量 /
    #     来源未知的 DNS 一律不自动改，只列出来让用户自己决定。
    #  2) 全程持有网络互斥 —— 修复流程中间不允许别的入口插进来改网络。
    #  3) 每做完一步就重新体检一次。那一步没把问题修好，就停下，不在同一件事上反复加码。
    $autoAllowed = @('start-clash', 'fix-service', 'flush-dns', 'reset-nic-dns',
                     'chain-vn', 'chain-hys', 'proxy-clash', 'proxy-off',
                     'tun-on', 'tun-off', 'open-portal')
    $manualOnly  = @('set-tz', 'fix-tzupdate', 'set-geo', 'set-doh',
                     'lock-metric', 'unlock-metric', 'disable-v6', 'fix-profiles')

    if (-not (Enter-NetLock -Owner 'repair:fixall' -WaitMs 2500)) {
        $lk = Get-NetLock
        $who = if ($lk.Known) { "$($lk.Owner) / PID $($lk.Pid)" } else { '身份未知' }
        Write-Bad "另一个操作正在改网络（$who），一键修复没有开始，也没有排队"
        return
    }

    $diagScript = Join-Path $nm.Root 'diag.ps1'
    # C01: 每次决策都要基于"最新"的体检结果，而不是开始时的那一份列表。
    # 返回全部 health 项（不只是 bad），这样才能区分 ok / warn / unknown / bad。
    $getItems = {
        param([string]$DiagPath)
        try {
            $t = (& pwsh -NoProfile -ExecutionPolicy Bypass -File $DiagPath -Json -Quick) | Out-String
            $o = $t | ConvertFrom-Json
            $items = @($o.items)
            if ($items.Count -eq 0) { return $null }
            return ,$items
        } catch { return $null }
    }

    try {
        $items = & $getItems $diagScript
        if ($null -eq $items) { Write-Bad '体检结果读不出来，一键修复不启动（不猜）'; return }

        $badNow    = @($items | Where-Object { $_.Status -eq 'bad' })
        $warnNow   = @($items | Where-Object { $_.Status -eq 'warn' })
        $unkNow    = @($items | Where-Object { $_.Status -eq 'unknown' -or $_.Status -eq 'skip' })
        if ($badNow.Count -eq 0) {
            Write-Ok ("体检没有 bad 项，不需要修（warn {0} 项 / 未知 {1} 项 只是不阻断，不代表已恢复）" -f $warnNow.Count, $unkNow.Count)
            return
        }

        Write-Step ("发现 {0} 个 bad 项" -f $badNow.Count)

        $manual = @($badNow | Where-Object { (-not $_.Repair) -or ($_.Repair -in $manualOnly) -or ($_.Repair -notin $autoAllowed) })
        if ($manual.Count -gt 0) {
            Write-Host ''
            Write-Warn2 '下面这些不会自动做（涉及系统环境，或无法安全地自动执行），请你自己在界面上逐个确认:'
            foreach ($m in $manual) {
                Write-Host ("    - {0} → {1}" -f $m.Name, $(if ($m.Repair) { $m.Repair } else { '需人工判断' })) -ForegroundColor DarkYellow
            }
        }

        # C01: 不用初始列表跑到底。每一轮都重新体检，只处理"此刻仍然 bad"的第一项。
        #   - 已经恢复的项自然不会再出现在 bad 里 → 跳过
        #   - 同一动作最多尝试 2 次，之后放弃（防止无限循环）
        #   - 体检读不出来 / 状态 unknown 增加 → 立即停手
        $maxRounds = 6
        $tried = @{}
        $round = 0
        while ($round -lt $maxRounds) {
            $round++
            $cur = & $getItems $diagScript
            if ($null -eq $cur) {
                Write-Warn2 '重新体检失败（读不到结果）—— 自动修复停止，剩下的请人工处理'
                break
            }
            $todo = @($cur | Where-Object { $_.Status -eq 'bad' -and $_.Repair -in $autoAllowed })
            if ($todo.Count -eq 0) {
                Write-Ok '当前已经没有"可自动修复的 bad 项"了'
                break
            }
            $b = $todo[0]
            $act = $b.Repair
            $n = if ($tried.ContainsKey($act)) { [int]$tried[$act] } else { 0 }
            if ($n -ge 2) {
                Write-Warn2 ("「{0}」已经试过 {1} 次仍然 bad —— 停下，不再重复同一个动作" -f $b.Name, $n)
                break
            }
            $tried[$act] = $n + 1

            Write-Host ''
            Write-Host ("  >> [{0}/{1}] {2}  ({3})" -f $round, $maxRounds, $b.Name, $act) -ForegroundColor Cyan
            $r = Invoke-Repair -Name $act | Select-Object -Last 1
            if (-not $r -or -not $r.Ok) {
                $why = if ($r) { $r.Detail } else { '无返回' }
                Write-Warn2 ("这一项没有成功（{0}）—— 停手，不沿着这条线继续加码" -f $why)
                break
            }

            # 关键动作后必须重新确认实际状态，而不是假设它生效了
            $after = & $getItems $diagScript
            if ($null -eq $after) {
                Write-Warn2 '修复后重新体检失败（读不到结果），后面的自动修复停止'
                break
            }
            $same = @($after | Where-Object { $_.Name -eq $b.Name })
            $st = if ($same.Count -gt 0) { [string]$same[0].Status } else { 'missing' }
            switch ($st) {
                'ok'      { Write-Ok ("「{0}」现在是 ok" -f $b.Name) }
                'warn'    { Write-Warn2 ('「{0}」现在只是 warn，不是 ok —— 别把不那么糟当成修好了' -f $b.Name); break }
                'unknown' { Write-Warn2 ("「{0}」状态变成 unknown（测不出来）—— 停手，先弄清真实状态" -f $b.Name); $round = $maxRounds }
                default   { Write-Warn2 ("「{0}」执行完仍然是 {1} —— 自动修复在此停下" -f $b.Name, $st); $round = $maxRounds }
            }
            if ($st -eq 'ok') { }
            elseif ($st -eq 'warn') { continue }
        }

        if ($round -ge $maxRounds) { Write-Warn2 ("已经跑了 {0} 轮，达到上限就停 —— 剩下的请人工处理" -f $maxRounds) }

        Write-Host ''
        Write-Step '修复结束，重新体检:'
        & pwsh -NoProfile -ExecutionPolicy Bypass -File $diagScript
    } finally {
        Exit-NetLock
    }
    return
}

if (-not $Action) {
    Write-Host '  用法: repair.ps1 -Action <动作> | -FixAll | -List' -ForegroundColor Yellow
    Write-Host ''
    foreach ($k in $ACTIONS.Keys) {
        $a = $ACTIONS[$k]
        $tag = if ($a.Elevate) { '[UAC]' } else { '[---]' }
        Write-Host ("  {0} {1,-16} {2}" -f $tag, $k, $a.Desc) -ForegroundColor $(if ($a.Elevate) { 'Yellow' } else { 'Green' })
    }
    Write-Host ''
    return
}

Invoke-Repair -Name $Action | Out-Null
