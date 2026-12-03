#requires -version 7
<#
  netmode / mode.ps1 —— 网络模式切换（阶段 2/3/4 重构版）
  ------------------------------------------------------------
  设计原则：
    1) 只有 Test-ModeAssert 全绿才算切换成功；未验证的切换绝不写 lastVerified
    2) 执行顺序刻意避免「TUN 开 + GLOBAL=DIRECT」死亡组合：
         daily: 先关系统代理 → 再关 TUN(并复核) → 最后才切 GLOBAL=DIRECT
         vps  : 先切 GLOBAL → 再开 TUN(并复核) → 最后设系统代理
       任一步复核不过立刻停手，不进入半成品状态
    3) 回滚分两级：优先恢复到「最后一次验证正常」(lastVerified)，没有才用切换前快照
    4) 回滚只尝试一次，回滚后必须复验，失败就明说失败并指向 rescue
    5) 跨进程互斥：netmode.lock，拿不到锁就不执行也不排队

  模式：
    vps     越南 VPS（GLOBAL=reality + TUN 开 + 系统代理 7897）
    daily   日常直连（系统代理关 + TUN 关 + GLOBAL=DIRECT）
    hys     vps 的备用线路（hysteria2）
    status  只看状态
    toggle  vps <-> daily

  参数：
    -Force  跳过预检阻断（仍然做完整验证与回滚）
    -Json   末尾多打一行结构化结果，供 GUI 解析
#>

param(
    [Parameter(Position = 0)][string]$Action = 'status',
    [switch]$Force,
    [switch]$Json
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\core.ps1')

# -Json 模式只输出一行结构化结果，人类可读输出全部静音（避免 GUI 解析到噪声）
if ($Json) { $script:Quiet = $true }

$nm = $script:NM

# ============================================================
#  快照
# ============================================================
function Get-Snapshot {
    <# 切换前状态。每一步都明确记为 known/unknown，不用 try/catch 静默吞成 $null。 #>
    $snap = [ordered]@{
        At       = (Get-Date).ToString('s')
        Global   = $null
        GlobalOk = $false
        ProxyOn  = $false
        ProxySrv = ''
        TunOn    = $false
        TunOk    = $false
        Desired  = (Get-Desired)
    }
    try { $snap.Global = Get-GlobalNow; $snap.GlobalOk = $true } catch { $snap.GlobalOk = $false }
    $p = Get-SysProxyState
    $snap.ProxyOn  = $p.Enabled
    $snap.ProxySrv = $p.Server
    try {
        $t = Get-TunRuntime
        if ($t) { $snap.TunOn = [bool]$t.Enable; $snap.TunOk = $true }
    } catch { $snap.TunOk = $false }
    # 记录"当时处在什么样的网络环境"：换了 WiFi / 换了网线，旧快照就不该再当安全态用
    $snap.NetEnv = Get-NetEnvSignature
    return [pscustomobject]$snap
}


function Get-LastGoodSnapshot {
    <#
      把 lastVerified 转成一份可回滚的快照。
      审计 A04 指出三个问题，这里逐个解决：
        1) 不得按模式名推算配置 —— 改成读 lastVerified 里当时真实记录的值；
        2) 历史快照会过期 —— 加时间衰减(默认 24 小时)，超时不再当安全态；
        3) 换了网络环境后旧快照不适用 —— 比对网卡名+主网关指纹，不一致就不用。
      返回值多一个 Usable 字段与 Reason，调用方必须据此决定能不能用。
    #>
    param([int]$MaxAgeHours = 24)

    $lv = Get-LastVerified
    if (-not $lv) { return $null }
    $mode = [string]$lv.mode
    if ($mode -ne 'vps' -and $mode -ne 'daily') { return $null }

    $usable = $true
    $reason = ''

    $age = ConvertTo-AgeSeconds -Value $lv.at
    if ($age -ge ($MaxAgeHours * 3600)) {
        $usable = $false
        $reason = "上次验证是 $([int]($age/3600)) 小时前，超过 $MaxAgeHours 小时，不再当作安全态"
    }

    if ($usable) {
        $now = Get-NetEnvSignature
        $then = [string]$lv.netEnv
        if ($then -and $now -and ($then -ne $now)) {
            $usable = $false
            $reason = "网络环境变了（当时 $then / 现在 $now），旧快照不适用"
        }
    }

    return [pscustomobject]@{
        At       = [string]$lv.at
        Global   = [string]$lv.global          # 用真实记录，不按模式名推算
        GlobalOk = [bool]($lv.global)
        ProxyOn  = [bool]($lv.proxy -and $lv.proxy -ne 'off')
        ProxySrv = [string]$lv.proxy
        TunOn    = [bool]$lv.tun
        TunOk    = ($null -ne $lv.tun)
        Desired  = $mode
        Source   = 'lastVerified'
        Usable   = $usable
        Reason   = $reason
        Age      = $age
    }
}

# ============================================================
#  回滚（阶段 3）
# ============================================================
function Restore-Snapshot {
    param($Snap, [string]$Why = '', [string]$Source = 'before')

    $steps = [System.Collections.Generic.List[object]]::new()
    $failed = 0

    function note($name, $ok, $detail) {
        $steps.Add([pscustomobject]@{ Name = $name; Ok = $ok; Detail = $detail })
        if (-not $ok) { $script:__rbFail++ }
    }
    $script:__rbFail = 0

    Write-Warn2 "回滚到$Source 状态 $Why"

    # 1) TUN 先恢复（TUN 决定流量走向，先摆正它）
    $tunTargetOff = ($Snap.TunOk -and (-not [bool]$Snap.TunOn))
    $tunStillOn   = $false
    if ($Snap.TunOk) {
        try {
            $r = Set-TunRuntime -Enable ([bool]$Snap.TunOn)
            $now = (Get-TunRuntime)
            $real = if ($now) { [bool]$now.Enable } else { $null }
            $want = [bool]$Snap.TunOn
            if ($real -eq $want) {
                note 'TUN' $true ("恢复为 " + $(if($want) { '开' } else { '关' }))
                Write-Step ("TUN 恢复为 " + $(if($want) { '开' } else { '关' }))
            } else {
                note 'TUN' $false "期望 $(if($want){'开'}else{'关'})，实际 $(if($real){'开'}else{'关'})"
                Write-Bad "TUN 回滚不一致: 期望 $(if($want){'开'}else{'关'})，实际 $(if($real){'开'}else{'关'})"
            }
            $tunStillOn = [bool]$real
        } catch {
            note 'TUN' $false $_.Exception.Message
            Write-Bad "TUN 回滚失败: $($_.Exception.Message)"
            $tunStillOn = $true   # 读不到就按"可能还开着"处理，宁保守不冒进
        }
    } else {
        note 'TUN' $false '切换前就没读到 TUN 状态，未尝试恢复'
        $tunStillOn = $true
    }

    # 2) GLOBAL
    # 审计 A04: 回滚必须遵守与正常切换相同的安全约束。
    # 如果目标是"TUN 关 + GLOBAL=DIRECT"，而 TUN 实际没关掉，把 GLOBAL 设成 DIRECT
    # 就等于亲手把流量按直连放出去。这种情况必须跳过，而不是硬着头皮改。
    $skipDec = Test-RollbackGlobalSkip -TunTargetOff $tunTargetOff -TunStillOn $tunStillOn -SnapGlobal ([string]$Snap.Global)
    $skipGlobal = [bool]$skipDec.Skip
    if ($skipGlobal) { Write-Warn2 $skipDec.Reason }
    if ($skipGlobal) {
        note 'GLOBAL' $false 'TUN 未能关闭，跳过「把 GLOBAL 设为 DIRECT」（避免落到 TUN 开 + DIRECT 的组合）'
        Write-Bad 'GLOBAL 回滚已跳过：TUN 关不掉时改 GLOBAL 不安全'
    } elseif ($Snap.GlobalOk -and $Snap.Global) {
        try {
            Set-GlobalNode -Name $Snap.Global
            $now = Get-GlobalNow
            if ($now -eq $Snap.Global) {
                note 'GLOBAL' $true "恢复为 $($Snap.Global)"
                Write-Step "GLOBAL 恢复为 $($Snap.Global)"
            } else {
                note 'GLOBAL' $false "期望 $($Snap.Global)，实际 $now"
                Write-Bad "GLOBAL 回滚不一致: 期望 $($Snap.Global)，实际 $now"
            }
        } catch {
            note 'GLOBAL' $false $_.Exception.Message
            Write-Bad "GLOBAL 回滚失败: $($_.Exception.Message)"
        }
    } else {
        note 'GLOBAL' $false '切换前没读到 GLOBAL，未尝试恢复'
    }

    # 3) 系统代理
    try {
        if ($Snap.ProxyOn) { Set-SysProxyServer -Server $Snap.ProxySrv } else { Set-SysProxyServer -Server 'off' }
        $p = Get-SysProxyState
        $wantOn = [bool]$Snap.ProxyOn
        if ($p.Enabled -eq $wantOn) {
            note '系统代理' $true ($(if ($wantOn) { $Snap.ProxySrv } else { '关闭' }))
            Write-Step ("系统代理恢复为 " + $(if ($wantOn) { $Snap.ProxySrv } else { '关闭' }))
        } else {
            note '系统代理' $false "期望 $(if($wantOn){'开'}else{'关'})，实际 $(if($p.Enabled){'开'}else{'关'})"
            Write-Bad '系统代理回滚不一致'
        }
    } catch {
        note '系统代理' $false $_.Exception.Message
        Write-Bad "系统代理回滚失败: $($_.Exception.Message)"
    }

    # 4) 回滚后复验（阶段3 硬要求：回滚不算完，要重新检查）
    $targetMode = if ($Snap.Desired -eq 'daily') { 'daily' } else { 'vps' }
    $verify = $null
    try { $verify = Test-ModeAssert -Target $targetMode } catch { $verify = $null }

    $allOk = ($script:__rbFail -eq 0)
    $verdict = if ($verify) { $verify.Verdict } else { 'unknown' }

    Write-Host ''
    foreach ($s in $steps) {
        $mark = if ($s.Ok) { '[OK]' } else { '[!!]' }
        $col  = if ($s.Ok) { 'Green' } else { 'Red' }
        Write-Host ("  $mark {0,-10} {1}" -f $s.Name, $s.Detail) -ForegroundColor $col
    }

    if ($allOk -and $verdict -eq 'verified') {
        Write-Ok "回滚完成并复验通过（$targetMode）"
        Write-Ledger -Action 'rollback' -Result 'ok' -Detail ("from=$Source; why=$Why; verify=verified")
    } elseif ($allOk -and $verdict -ne 'verified') {
        Write-Warn2 "设置已还原，但复验没通过（$verdict）: $($verify.Reason)"
        Write-Ledger -Action 'rollback' -Result 'partial' -Detail ("from=$Source; why=$Why; verify=$verdict; $($verify.Reason)")
    } else {
        Write-Bad '回滚未能完全成功 —— 网络可能处于中间状态'
        Write-Bad "失败步骤: " + (($steps | Where-Object { -not $_.Ok } | ForEach-Object { $_.Name }) -join ', ')
        Write-Host ''
        Write-Host '  >>> 请立即运行紧急恢复: ' -ForegroundColor Yellow
        Write-Host ('      ' + (Join-Path $PSScriptRoot 'rescue.cmd')) -ForegroundColor Yellow
        Write-Host '      （或者双击桌面「紧急恢复」）' -ForegroundColor Yellow
        Write-Ledger -Action 'rollback' -Result 'fail' -Detail ("from=$Source; why=$Why; verify=$verdict; failed=" + (($steps | Where-Object { -not $_.Ok } | ForEach-Object { $_.Name }) -join ','))
    }

    return [pscustomobject]@{
        Ok       = ($allOk -and $verdict -eq 'verified')
        Steps    = $steps
        Verdict  = $verdict
        Verify   = $verify
        Source   = $Source
    }
}

# ============================================================
#  预检（阶段 4：分层归因，不拿 000 直接判校园网）
# ============================================================
function Invoke-Preflight {
    param([ValidateSet('vps', 'daily')][string]$Target)

    $issues = [System.Collections.Generic.List[object]]::new()

    Write-Step '分层探测...'
    $L = Get-ConnectivityLayers
    $cause = Resolve-EgressCause -Layers $L

    switch ($cause.Verdict) {
        'ok' {
            Write-Ok '204 探针干净通行'
        }
        'portal' {
            Write-Warn2 $cause.Detail
            $issues.Add([pscustomobject]@{ Level = 'warn'; Text = $cause.Detail; Repair = 'open-portal'; Redirect = $cause.Redirect })
        }
        'portal-suspect' {
            Write-Warn2 $cause.Detail
            $issues.Add([pscustomobject]@{ Level = 'warn'; Text = $cause.Detail; Repair = '' })
        }
        'tunnel' {
            # 隧道残留不算阻断 —— 切换本身往往就能修好它
            Write-Warn2 $cause.Detail
            $issues.Add([pscustomobject]@{ Level = 'warn'; Text = $cause.Detail; Repair = 'rescue' })
        }
        'physical' {
            Write-Bad $cause.Detail
            $issues.Add([pscustomobject]@{ Level = 'block'; Text = $cause.Detail; Repair = 'open-ncpa' })
        }
        'dns' {
            Write-Bad $cause.Detail
            $issues.Add([pscustomobject]@{ Level = 'block'; Text = $cause.Detail; Repair = 'flush-dns' })
        }
        'tcp' {
            Write-Bad $cause.Detail
            $issues.Add([pscustomobject]@{ Level = 'block'; Text = $cause.Detail; Repair = 'rescue' })
        }
        'tls' {
            Write-Warn2 $cause.Detail
            $issues.Add([pscustomobject]@{ Level = 'warn'; Text = $cause.Detail; Repair = 'rescue' })
        }
        default {
            # unknown: 原因不明时**不阻断**用户操作，只如实告知
            Write-Warn2 ("原因不明的连通异常: " + $cause.Detail)
            $issues.Add([pscustomobject]@{ Level = 'warn'; Text = $cause.Detail; Repair = 'rescue' })
        }
    }

    if ($Target -eq 'vps') {
        if (-not (Get-MihomoPipeName)) {
            Write-Step 'Clash 内核没在跑，尝试拉起...'
            if (Start-ClashVerge) { Write-Ok 'Clash Verge 已拉起' }
            else { $issues.Add([pscustomobject]@{ Level = 'block'; Text = 'Clash Verge 起不来(内核 30 秒内未就绪)'; Repair = 'start-clash' }) }
        }
        $svc = Get-ServiceSnapshot $nm.ServiceName
        if ($svc.Status -ne 'Running' -or $svc.StartType -ne 'Auto') {
            $issues.Add([pscustomobject]@{ Level = 'warn'; Text = "clash_verge_service = $($svc.Status)/$($svc.StartType)（应为 Running/Automatic）"; Repair = 'fix-service' })
        }
        if (-not (Test-Tcp -Target $nm.VpsHost -Port $nm.VpsTcpPort -TimeoutMs 3500)) {
            $issues.Add([pscustomobject]@{ Level = 'warn'; Text = "VPS $($nm.VpsHost):$($nm.VpsTcpPort) 不可达（线路可能不通）"; Repair = '' })
        }
    } else {
        # 日常模式不要求 Clash
        if (-not (Get-MihomoPipeName)) {
            $issues.Add([pscustomobject]@{ Level = 'info'; Text = 'Clash 没在跑 —— 日常模式不需要它，会自动跳过内核相关步骤'; Repair = '' })
        }
    }

    return [pscustomobject]@{ Issues = $issues; Layers = $L; Cause = $cause }
}

# ============================================================
#  切换
# ============================================================
function Set-Mode {
    param([ValidateSet('vps', 'daily', 'hys')][string]$Mode)

    $result = [ordered]@{
        Requested  = $Mode
        Verdict    = 'unknown'
        Steps      = @()
        Reason     = ''
        Rollback   = $null
        Egress     = ''
        NeedsAdmin = $false
        At         = (Get-Date).ToString('s')
    }
    # V3.2/F04：记录本次切换是否因为权限不足而未能完成关键步骤。
    #   「权限不足导致失败」必须能被上层（GUI / repair / 用户）看到并区分，
    #   不能和"网络真有问题"混在一个笼统的失败里。
    $script:LastNeedsAdmin = $false

    # --- 0. 互斥（OS 命名 Mutex，dev 与 prod 共用同一把） ---
    if (-not (Enter-NetLock -Owner "mode:$Mode" -WaitMs 2500)) {
        $lk = Get-NetLock
        if ($lk.Known) {
            Write-Bad "另一个操作正在进行中（$($lk.Owner) / PID $($lk.Pid) / $($lk.Age) 秒前开始）"
        } else {
            Write-Bad '另一个操作正在改网络（拿不到互斥锁，但读不到是谁）'
        }
        Write-Step '为避免两个进程同时改网络，本次不执行，也没有排队。'
        Write-Ledger -Action "mode:$Mode" -Result 'busy' -Detail ("lock held" + $(if ($lk.Known) { " by $($lk.Owner)/$($lk.Pid)" } else { '' }))
        $result.Verdict = 'busy'
        $result.Reason = $(if ($lk.Known) { "被 $($lk.Owner) 占用" } else { '被其他进程占用（身份未知）' })
        $result.NeedsAdmin = [bool]$script:LastNeedsAdmin
        return $result
    }
    $snapBefore = $null

    # 整个切换事务用一个 try 包住: 中途任何未捕获异常都会走到下面的 catch
    try {
        $target = if ($Mode -eq 'hys') { 'vps' } else { $Mode }
        $node   = switch ($Mode) { 'vps' { $nm.NodeVps } 'hys' { $nm.NodeAlt } default { 'DIRECT' } }
        $mp     = Get-ClashPort

        Write-Host ''
        Write-Info2 "目标: $Mode$(if ($node -ne 'DIRECT') { "  (GLOBAL=$node)" })"

        # V3.2 / F04：先把"当前权限能不能干完这件事"说清楚，别等中途失败才报。
        #   只读部分（预检、快照、探测）不需要管理员，照常跑；
        #   但 vps 模式下"把被禁用的隧道网卡重新启用"必须管理员，
        #   这是 2026-12-03 用普通权限切 VPS、PATCH 返回 200 却完全没接管的原因。
        $isAdmin = Test-NmAdmin
        if (-not $isAdmin) {
            $needAdminHint = $false
            if ($target -eq 'vps') {
                $q = Get-TunNicQuery
                if ($q.Known -and @($q.Items | Where-Object { $_.Status -eq 'Disabled' }).Count -gt 0) { $needAdminHint = $true }
                if (-not $q.Known) { $needAdminHint = $true }
            }
            if ($needAdminHint) {
                Write-Warn2 '当前不是管理员身份。'
                Write-Step '  需要管理员的步骤: 启用被禁用的隧道网卡(Meta)、重建 TUN 之后补启网卡。'
                Write-Step '  不需要管理员的步骤: 预检、快照、改 GLOBAL、改系统代理、关 TUN。'
                Write-Step "  如果下面这步失败了，右键以管理员身份运行 $($nm.Root)\netfix.cmd 再试。"
            } else {
                Write-Info2 '当前是普通权限；本次切换预计不需要管理员。'
            }
        }

        # --- 1. 预检 ---
        Write-Step '预检...'
        $pre = Invoke-Preflight -Target $target
        $blocks = @($pre.Issues | Where-Object { $_.Level -eq 'block' })
        $warns  = @($pre.Issues | Where-Object { $_.Level -eq 'warn' })
        foreach ($w in $warns)  { Write-Warn2 $w.Text }
        foreach ($b in $blocks) { Write-Bad  $b.Text }

        if ($blocks.Count -gt 0 -and -not $Force) {
            Write-Host ''
            Write-Bad '预检判定连物理链路都有问题，切换解决不了，本次不切。系统状态保持原样。'
            foreach ($b in $blocks) { Write-Step ("原因: " + $b.Text) }
            Write-Step '确认仍要尝试请加 -Force'
            Write-Ledger -Action "mode:$Mode" -Result 'blocked' -Detail (($blocks | ForEach-Object { $_.Text }) -join ' / ')
            $result.Verdict = 'blocked'
            $result.Reason = (($blocks | ForEach-Object { $_.Text }) -join ' / ')
            $result.NeedsAdmin = [bool]$script:LastNeedsAdmin
            return $result
        }

        # --- 2. 快照 ---
        $snapBefore = Get-Snapshot
        $snapGood   = Get-LastGoodSnapshot
        Write-Step ("切换前: GLOBAL={0} proxy={1} tun={2}" -f
            $(if ($snapBefore.GlobalOk) { $snapBefore.Global } else { '读不到' }),
            $(if ($snapBefore.ProxyOn) { $snapBefore.ProxySrv } else { 'off' }),
            $(if (-not $snapBefore.TunOk) { '读不到' } elseif ($snapBefore.TunOn) { 'on' } else { 'off' }))
        if ($snapGood -and $snapGood.Usable) {
            Write-Step "上次验证正常的状态: $($snapGood.Desired) ($($snapGood.At))"
        } elseif ($snapGood) {
            Write-Warn2 "有历史验证记录但不可用: $($snapGood.Reason)"
        } else {
            Write-Step '没有历史验证正常的状态可回溯'
        }

        $t0 = Get-Date
        $steps = [System.Collections.Generic.List[object]]::new()
        $stop = $false
        $stopReason = ''

        # --- 3. 执行（顺序刻意避开死亡组合） ---
        if ($target -eq 'vps') {
            # vps: GLOBAL -> TUN -> 系统代理
            try {
                Set-GlobalNode -Name $node
                $g = Get-GlobalNow
                if ($g -ne $node) { throw "GLOBAL 设置后复核不符(现在 $g)" }
                $steps.Add([pscustomobject]@{ Name = 'GLOBAL'; Ok = $true; Detail = "-> $node" })
                Write-Ok "内核 GLOBAL -> $node"
            } catch {
                $steps.Add([pscustomobject]@{ Name = 'GLOBAL'; Ok = $false; Detail = $_.Exception.Message })
                Write-Bad "内核切换失败: $($_.Exception.Message)"
                $stop = $true; $stopReason = 'GLOBAL 设置失败'
            }

            if (-not $stop) {
                try {
                    $r = Set-TunRuntime -Enable $true
                    $t = Get-TunRuntime
                    if (-not $t -or -not $t.Enable) { throw "TUN 开关返回 HTTP $($r.Status)，但复核仍是关闭" }
                    $steps.Add([pscustomobject]@{ Name = 'TUN'; Ok = $true; Detail = "开 (stack=$($t.Stack))" })
                    Write-Ok 'TUN 已开(运行时, 免重启)'
                } catch {
                    $steps.Add([pscustomobject]@{ Name = 'TUN'; Ok = $false; Detail = $_.Exception.Message })
                    Write-Bad "TUN 开启失败: $($_.Exception.Message)"
                    $stop = $true; $stopReason = 'TUN 开不了（越南模式无意义）'
                }
            }

            # V3.2 / F01：隧道网卡就绪检查（本轮新增）
            #   「内核说 TUN 开着」≠「Windows 里有张隧道网卡在 Up」。
            #   2026-12-03 的事故就是在这里断的：用户为救网络手工 Disable 了 Meta，
            #   之后切回 VPS，PATCH /configs 返回 200、内核里 tun.enable=true、
            #   旧代码据此报"TUN 已开"，但 Meta 一直是 Disabled —— 流量根本没被接管，
            #   结果只有系统代理那条路在走，GUI 又显示模式不一致。
            #   现在：先看网卡实际状态；Disabled 就尝试 Enable（需管理员）；
            #   起不来就先关后开重建一次；还是不行就明确失败并回滚，绝不报成功。
            if (-not $stop) {
                try {
                    $tunRt = Get-TunRuntime
                    $devName = if ($tunRt) { [string]$tunRt.Device } else { '' }
                    $nic = Repair-TunNic -Device $devName -WaitMs 9000
                    # 防御：万一将来有人在 Repair-TunNic 里漏了一句 $null = ，
                    #   这里拿到的是数组，`if ($nic.Ok)` 会退化成「非空 = 成功」。
                    #   取最后一个元素（函数真正的 return）把结论拉回可判定形态。
                    if ($nic -is [array]) { $nic = @($nic)[-1] }
                    if ($nic.Ok) {
                        $d = if ($nic.Actions -and $nic.Actions.Count -gt 0) { $nic.Actions -join ' → ' } else { '无需处理' }
                        $steps.Add([pscustomobject]@{ Name = '隧道网卡'; Ok = $true; Detail = "$($nic.Nic.Name)=Up ($d)" })
                        Write-Ok "隧道网卡已就绪: $($nic.Nic.Name) = Up（$d）"
                        foreach ($a in @($nic.Actions)) { Write-Step "  · $a" }
                    } else {
                        $steps.Add([pscustomobject]@{ Name = '隧道网卡'; Ok = $false; Detail = $nic.Reason })
                        if ($nic.NeedsAdmin) {
                            $script:LastNeedsAdmin = $true
                            Write-Bad "隧道网卡没起来：$($nic.Reason)"
                            Write-Warn2 '这一步需要管理员权限。请用下面任一入口重试：'
                            Write-Info2 "  · 右键「以管理员身份运行」 $($nm.Root)\netfix.cmd"
                            Write-Info2 "  · 或 $($nm.Root)\rescue-admin.cmd（紧急恢复，全部以管理员执行）"
                            $stopReason = '隧道网卡未就绪（需要管理员权限）'
                        } else {
                            Write-Bad "隧道网卡没起来：$($nic.Reason)"
                            $stopReason = '隧道网卡未就绪'
                        }
                        $stop = $true
                    }
                } catch {
                    $stop = $true
                    if (-not (@($steps | Where-Object { $_.Name -eq '隧道网卡' }).Count -gt 0)) {
                        $steps.Add([pscustomobject]@{ Name = '隧道网卡'; Ok = $false; Detail = $_.Exception.Message })
                    }
                    if (-not $stopReason) { $stopReason = '隧道网卡未就绪' }
                    Write-Bad "TUN 开了但流量没被接管: $($_.Exception.Message)"
                }
            }

            if (-not $stop) {
                try {
                    Set-SysProxyServer -Server "http://127.0.0.1:$mp"
                    $p = Get-SysProxyState
                    if (-not $p.Enabled) { throw '写入后系统代理仍是关闭' }
                    $steps.Add([pscustomobject]@{ Name = '系统代理'; Ok = $true; Detail = "http://127.0.0.1:$mp" })
                    Write-Ok "系统代理 -> http://127.0.0.1:$mp"
                } catch {
                    $steps.Add([pscustomobject]@{ Name = '系统代理'; Ok = $false; Detail = $_.Exception.Message })
                    Write-Bad "系统代理设置失败: $($_.Exception.Message)"
                    $stop = $true; $stopReason = '系统代理设置失败'
                }
            }
        }
        else {
            # daily: 系统代理 -> TUN(关+复核) -> GLOBAL=DIRECT
            # 关键顺序：必须先把 TUN 关掉并确认，才允许把 GLOBAL 切成 DIRECT。
            # 否则一旦 TUN 关不掉，就会停在「TUN 开 + GLOBAL=DIRECT」死亡组合上。
            try {
                Set-SysProxyServer -Server 'off'
                $p = Get-SysProxyState
                if ($p.Enabled) { throw '写入后系统代理仍是开启' }
                $steps.Add([pscustomobject]@{ Name = '系统代理'; Ok = $true; Detail = '关闭' })
                Write-Ok '系统代理已关'
            } catch {
                $steps.Add([pscustomobject]@{ Name = '系统代理'; Ok = $false; Detail = $_.Exception.Message })
                Write-Bad "系统代理关闭失败: $($_.Exception.Message)"
                $stop = $true; $stopReason = '系统代理关不掉'
            }

            if (-not $stop) {
                if (Get-MihomoPipeName) {
                    try {
                        $r = Set-TunRuntime -Enable $false
                        # 关 TUN 必须复核两次：内核说关 + 网卡真的不接管
                        $t = Get-TunRuntime
                        if (-not $t) { throw '关 TUN 后读不到内核运行时状态' }
                        if ($t.Enable) { throw '内核里 TUN 仍是开启状态' }
                        $nic = @(Get-TunNic)
                        $nicUp = @($nic | Where-Object { $_.Status -eq 'Up' }).Count -gt 0
                        if ($nicUp) {
                            $tries = 0
                            for ($i = 0; $i -lt 3; $i++) { Start-Sleep -Milliseconds 700; $tries++; $nicUp = @(Get-TunNic | Where-Object { $_.Status -eq 'Up' }).Count -gt 0; if (-not $nicUp) { break } }
                        }
                        if ($nicUp) { throw "内核已关 TUN，但隧道网卡仍为 Up（等了 $tries 次）" }
                        $steps.Add([pscustomobject]@{ Name = 'TUN'; Ok = $true; Detail = '关闭并复核网卡未接管' })
                        Write-Ok 'TUN 已关(真正走本地网)'
                    } catch {
                        $steps.Add([pscustomobject]@{ Name = 'TUN'; Ok = $false; Detail = $_.Exception.Message })
                        Write-Bad "TUN 关闭失败: $($_.Exception.Message)"
                        Write-Step '已停止后续步骤 —— 不把 GLOBAL 设成 DIRECT，避免「TUN 开 + DIRECT」这种必断组合。'
                        $stop = $true; $stopReason = 'TUN 关不掉（已止损，未进入死亡组合）'
                    }
                } else {
                    $steps.Add([pscustomobject]@{ Name = 'TUN'; Ok = $true; Detail = '内核没跑，本来就没有 TUN' })
                    Write-Step '内核没在跑，跳过 TUN'
                }
            }

            if (-not $stop) {
                try {
                    Set-GlobalNode -Name 'DIRECT'
                    $g = Get-GlobalNow
                    if ($g -ne 'DIRECT') { throw "GLOBAL 设置后复核不符(现在 $g)" }
                    $steps.Add([pscustomobject]@{ Name = 'GLOBAL'; Ok = $true; Detail = '-> DIRECT' })
                    Write-Ok '内核 GLOBAL -> DIRECT'
                } catch {
                    $steps.Add([pscustomobject]@{ Name = 'GLOBAL'; Ok = $false; Detail = $_.Exception.Message })
                    Write-Bad "GLOBAL 设 DIRECT 失败: $($_.Exception.Message)"
                    $stop = $true; $stopReason = 'GLOBAL 设 DIRECT 失败'
                }
            }
        }

        # --- 4. 中断处理：不写 lastVerified，回滚到安全态 ---
        if ($stop) {
            Write-Host ''
            Write-Bad "切换中止: $stopReason"
            $rb = Restore-Snapshot -Snap $snapBefore -Why "($stopReason)" -Source '切换前'
            $failSaved = $false
            try { $failSaved = [bool](Save-Failure -Mode $Mode -Reason $stopReason) } catch { $failSaved = $false }
            if (-not $failSaved) { Write-Warn2 '失败信息写入 state.json 失败（不影响网络状态）' }
            Write-Ledger -Action "mode:$Mode" -Result 'aborted' -Detail ("$stopReason; rollback=" + $(if ($rb.Ok) { 'ok' } else { 'fail' }))
            $result.Verdict = 'aborted'
            $result.Reason = $stopReason
            $result.Steps = $steps
            $result.Rollback = $rb
            $result.NeedsAdmin = [bool]$script:LastNeedsAdmin
            return $result
        }

        # --- 5. 断言验证（唯一成功判据） ---
        Write-Host ''
        Write-Step '复核（GLOBAL / TUN / 网卡 / 系统代理 / DNS / 出口）...'
        $verify = Test-ModeAssert -Target $target
        foreach ($it in $verify.Items) {
            $col = switch ($it.State) { 'ok' { 'Green' } 'bad' { 'Red' } 'warn' { 'Yellow' } default { 'DarkGray' } }
            $mk  = switch ($it.State) { 'ok' { '[OK]' } 'bad' { '[!!]' } 'warn' { '[??]' } default { '[--]' } }
            Write-Host ("  $mk {0,-10} {1}" -f $it.Name, $it.Detail) -ForegroundColor $col
        }

        $elapsed = [int](((Get-Date) - $t0).TotalMilliseconds)
        $result.Steps = $steps
        $result.Egress = $verify.Facts.EgressIp

        if ($verify.Verdict -eq 'verified') {
            # 审计 A05: 网络切换成功 ≠ 状态记录成功，这两件事必须分开报。
            $persisted = $false
            try { $persisted = [bool](Save-Verified -Mode $target -Facts $verify.Facts) } catch { $persisted = $false }

            Write-Host ''
            if ($persisted) {
                if ($target -eq 'vps') {
                    Write-Host '  越南模式已就绪（已验证）' -ForegroundColor Green
                    Write-Step '验证页面: https://ip.net.coffee/claude'
                } else {
                    Write-Host '  日常直连已就绪（已验证）' -ForegroundColor Green
                }
                Write-Ledger -Action "mode:$Mode" -Result 'ok' -Egress $verify.Facts.EgressIp -Detail ("verified; {0} ms" -f $elapsed)
                $result.Verdict = 'verified'
            } else {
                Write-Ok '网络已切换并通过全部断言'
                Write-Warn2 '但状态文件写入失败 —— 网络是好的，只是记录没存下来'
                Write-Host '  → 界面会显示"未知"，这属于记录丢失，不是网络故障' -ForegroundColor DarkGray
                Write-Host '  → 常见原因: state.json 被占用 / 目录不可写 / 磁盘满' -ForegroundColor DarkGray
                Write-Ledger -Action "mode:$Mode" -Result 'verified-not-persisted' -Egress $verify.Facts.EgressIp -Detail '网络验证通过，状态持久化失败'
                $result.Verdict = 'verified-not-persisted'
                $result.Reason = '网络验证通过，但状态持久化失败（网络可用）'
            }
            $result.NeedsAdmin = [bool]$script:LastNeedsAdmin
            return $result
        }

        # --- 6. 验证不过：回滚（优先 lastVerified，其次切换前） ---
        Write-Host ''
        Write-Bad "验证未通过($($verify.Verdict)): $($verify.Reason)"

        $rbSnap = $null
        $rbSource = ''
        if ($snapGood -and $snapGood.Usable -and $snapGood.Desired -ne $target) {
            $rbSnap = $snapGood; $rbSource = '上次验证正常'
        } elseif ($snapBefore.Desired -and $snapBefore.Desired -ne $target) {
            $rbSnap = $snapBefore; $rbSource = '切换前'
        } else {
            # 回滚目标就是刚才失败的那个模式 —— 再切一次没有意义
            $rbSnap = $null; $rbSource = ''
        }

        if ($rbSnap) {
            $rb = Restore-Snapshot -Snap $rbSnap -Why "($($verify.Reason))" -Source $rbSource
            $result.Rollback = $rb
        } else {
            Write-Warn2 '没有可回滚的目标（切换前状态与目标相同或未知），保持现状不动。'
            Write-Host '  >>> 若网络异常请运行紧急恢复: ' -ForegroundColor Yellow
            Write-Host ('      ' + (Join-Path $PSScriptRoot 'rescue.cmd')) -ForegroundColor Yellow
            $rb = $null
        }

        $failSaved2 = $false
        try { $failSaved2 = [bool](Save-Failure -Mode $Mode -Reason $verify.Reason) } catch { $failSaved2 = $false }
        if (-not $failSaved2) { Write-Warn2 '失败信息写入 state.json 失败（不影响网络状态）' }
        Write-Ledger -Action "mode:$Mode" -Result 'verify-failed' -Detail ("$($verify.Verdict); $($verify.Reason); rollback=" + $(if ($rb -and $rb.Ok) { 'ok' } else { 'fail-or-skip' }))
        $result.Verdict = $verify.Verdict
        $result.Reason = $verify.Reason
        $result.NeedsAdmin = [bool]$script:LastNeedsAdmin
        return $result
    } catch {
        # 审计 A09: 事务中途抛未捕获异常时，不能只靠 finally 放锁就走人。
        # 这里做三件事：复核实际状态 → 尝试回到切换前 → 给人工入口。
        $err = $_.Exception.Message
        Write-Host ''
        Write-Bad "切换过程中出现未预期的异常: $err"
        $result.Verdict = 'exception'
        $result.Reason = $err

        try {
            $facts = Get-SystemFacts
            Write-Step ("异常后的实际状态: GLOBAL={0} TUN={1} 网卡={2} 系统代理={3}" -f
                $facts.Global,
                $(if ($facts.TunEnable) { '开' } else { '关' }),
                $facts.TunNicState,
                $(if ($facts.ProxyOn) { $facts.ProxyServer } else { 'off' }))
        } catch {
            Write-Warn2 '连实际状态都读不出来（内核可能已经不响应）'
        }

        if ($snapBefore) {
            Write-Step '尝试恢复到切换前的状态...'
            try {
                $rb = Restore-Snapshot -Snap $snapBefore -Why "(未预期异常: $err)" -Source '切换前'
                $result.Rollback = $rb
            } catch {
                Write-Bad "回滚本身也失败了: $($_.Exception.Message)"
            }
        }

        Write-Ledger -Action "mode:$Mode" -Result 'exception' -Detail $err
        Write-Host ''
        Write-Host '  >>> 如果网络不正常，运行紧急恢复（不依赖 Clash、不需要 Clash 在跑）:' -ForegroundColor Yellow
        Write-Host ('      ' + (Join-Path $PSScriptRoot 'rescue.cmd')) -ForegroundColor Yellow
        $result.NeedsAdmin = [bool]$script:LastNeedsAdmin
        return $result
    } finally {
        Exit-NetLock
    }
}

# ============================================================
#  状态显示（阶段 2：五态明确区分）
# ============================================================
function Show-Status {
    Write-Host ''
    $facts = Get-SystemFacts
    $desired = Get-Desired
    $lv = Get-LastVerified
    $lf = Get-LastFailure
    $lk = Get-NetLock

    # --- 五态判定 ---
    $stateText = '未知'
    $stateColor = 'DarkGray'
    if ($lk.Locked) {
        $stateText = "切换中（$($lk.Owner) / PID $($lk.Pid) / $($lk.Age) 秒前开始）"
        $stateColor = 'Yellow'
    } elseif (-not $desired) {
        $stateText = '未知（没有状态文件或已损坏）'
        $stateColor = 'DarkGray'
    } else {
        $target = if ($desired -eq 'daily') { 'daily' } else { 'vps' }
        $v = Test-ModeAssert -Target $target
        if ($v.Verdict -eq 'verified') {
            $stateText = "已验证（$desired）"
            $stateColor = 'Green'
        } elseif ($v.Verdict -eq 'mismatch') {
            $stateText = "不一致（期望 $desired，实际不符）"
            $stateColor = 'Red'
        } else {
            $stateText = "无法确认（期望 $desired，出口探测不出结果）"
            $stateColor = 'Yellow'
        }
        if ($lf -and $lf.at) {
            Write-Info2 ("最近一次失败      : " + $lf.at + "  " + $lf.reason)
        }
        if ($v.Bad -gt 0) {
            Write-Info2 ("不符项            : " + (($v.Items | Where-Object { $_.State -eq 'bad' } | ForEach-Object { "$($_.Name)($($_.Detail))" }) -join '; '))
        }
    }

    Write-Info2 ("当前状态          : " + $stateText)
    Write-Info2 ("期望模式          : " + $(if ($desired) { $desired } else { '未知' }))
    Write-Info2 ("上次验证正常      : " + $(if ($lv) { "$($lv.mode) @ $($lv.at) 出口 $($lv.egress)" } else { '无' }))
    Write-Info2 ("Clash GLOBAL      : " + $(if ($facts.Global) { $facts.Global } else { '读不到' }))
    Write-Info2 ("TUN 运行时        : " + $(if ($null -eq $facts.TunEnable) { '读不到' } elseif ($facts.TunEnable) { "开 (stack=$($facts.TunStack))" } else { '关' }))
    Write-Info2 ("TUN 网卡          : " + $(switch ($facts.TunNicState) { 'absent' { '不存在' } 'Up' { "Up（正在接管流量）" } default { $facts.TunNicState } }))
    Write-Info2 ("系统代理          : " + $(if ($facts.ProxyOn) { "$($facts.ProxyServer)  [$($facts.ProxyOwner)]" } else { '关闭' }))
    Write-Info2 ("网卡 DNS          : " + $(if (@($facts.DnsFake).Count -gt 0) { "⚠ fake-ip 残留: $($facts.DnsFake -join ', ')" } else { '正常' }) + $(if (@($facts.DnsAll).Count -gt 0) { "  ($((@($facts.DnsAll) | ForEach-Object { "$($_.Alias)=$($_.Servers -join '/')" }) -join '; '))" } else { '' }))
    $nano = Get-NanoInfo
    Write-Info2 ("Nano              : " + $(if ($nano.Ok) { "运行中 PID $($nano.Id) 端口 $($nano.Port)" } else { '未运行' }))

    $live = Get-LiveEgress
    Write-Host ''
    Write-Host ('  => 浏览器实际出口: ' + (Format-Egress $live)) -ForegroundColor White
    Write-Host ('  状态             : ' + $stateText) -ForegroundColor $stateColor
    Write-Host ''
}

# ============================================================
#  主逻辑
# ============================================================
Write-Host ''
if (-not $script:Quiet) {
    Write-Host '  ============================================' -ForegroundColor DarkCyan
    Write-Host '    netmode  ·  一键网络模式' -ForegroundColor White
    Write-Host '  ============================================' -ForegroundColor DarkCyan
}

$ok = $true
$outcome = $null
try {
    switch ($Action.ToLower()) {
        'vps'    { $outcome = Set-Mode 'vps' }
        'vn'     { $outcome = Set-Mode 'vps' }
        'hys'    { $outcome = Set-Mode 'hys' }
        'daily'  { $outcome = Set-Mode 'daily' }
        'direct' { $outcome = Set-Mode 'daily' }
        'off'    { $outcome = Set-Mode 'daily' }
        'normal' { $outcome = Set-Mode 'daily' }
        'nano'   { $outcome = Set-Mode 'daily'; Write-Step '注: 日常模式已改为纯直连，不再接管 Nano 的系统代理' }
        'status' { Show-Status }
        'assert' {
            # 只做断言、不改任何东西。GUI 拿它更新五态显示。
            $d = Get-Desired
            $t = if ($d -eq 'daily') { 'daily' } else { 'vps' }
            $v = Test-ModeAssert -Target $t
            $outcome = [ordered]@{
                Verdict = $v.Verdict
                Reason  = $v.Reason
                Egress  = $v.Facts.EgressIp
                Steps   = @()
                Rollback = $null
                Desired = $d
                Target  = $t
                Bad     = @($v.Items | Where-Object { $_.State -eq 'bad' } | ForEach-Object { "$($_.Name): $($_.Detail)" })
                NeedsAdmin = [bool]$v.Facts.TunNicAdminNeeded
            }
        }
        'toggle' {
            # 用真实事实决定往哪边切，不看 state.json
            $facts = Get-SystemFacts
            $cur = if (-not $facts.ClashAlive) { 'daily' }
                   elseif ($facts.Global -eq 'DIRECT') { 'daily' }
                   else { 'vps' }
            Write-Step "按当前事实判断，现在是 $cur"
            $outcome = if ($cur -eq 'vps') { Set-Mode 'daily' } else { Set-Mode 'vps' }
        }
        default {
            Write-Host '  用法: mode.ps1 vps | daily | direct | hys | toggle | status [-Force] [-Json]' -ForegroundColor Yellow
            Show-Status
        }
    }
} catch {
    Write-Bad "未预料的异常: $($_.Exception.Message)"
    Write-Step $_.ScriptStackTrace
    Write-Ledger -Action "mode:$Action" -Result 'error' -Detail $_.Exception.Message
    $ok = $false
}

if ($outcome) {
    $ok = ($outcome.Verdict -in @('verified', 'aborted', 'blocked', 'unknown')) # blocked/aborted 不算崩溃，但退出码非0
    if ($outcome.Verdict -eq 'verified') { $ok = $true } else { $ok = $false }
}

if ($Json) {
    $payload = if ($outcome) {
        [ordered]@{
            action  = $Action
            verdict = $outcome.Verdict
            reason  = $outcome.Reason
            egress  = $outcome.Egress
            desired = $outcome.Desired
            target  = $outcome.Target
            bad     = @($outcome.Bad)
            steps   = @($outcome.Steps)
            needsAdmin = [bool]$outcome.NeedsAdmin
            rollback = $(if ($outcome.Rollback) { [ordered]@{ ok = $outcome.Rollback.Ok; verdict = $outcome.Rollback.Verdict; source = $outcome.Rollback.Source } } else { $null })
        }
    } else {
        [ordered]@{ action = $Action; verdict = 'status-only' }
    }
    Write-Output ('NETMODE_RESULT ' + ($payload | ConvertTo-Json -Depth 5 -Compress))
}

if (-not $ok) { exit 1 }
