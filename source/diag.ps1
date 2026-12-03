#requires -version 7
<#
  netmode / diag.ps1 —— 分层体检
  ------------------------------------------------------------
  用法:
    pwsh -File diag.ps1                 彩色文本报告
    pwsh -File diag.ps1 -Json           机器可读 JSON(给 GUI 用)
    pwsh -File diag.ps1 -Quick          跳过慢探测(出口 curl)
    pwsh -File diag.ps1 -Expect vps     断言目标是越南 VPS 模式
    pwsh -File diag.ps1 -Expect daily   断言目标是日常直连模式

  每个检查项返回: Id / Layer / Name / Status(ok|warn|bad|skip) / Message / Hint / Repair
  Repair 是 repair.ps1 能接的动作名; 空表示只能人工处理。
#>

param(
    [switch]$Json,
    [switch]$Quick,
    [ValidateSet('vps', 'daily', 'auto')][string]$Expect = 'auto'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\core.ps1')

$nm = $script:NM
$results = [System.Collections.Generic.List[object]]::new()

function Add-R {
    param(
        [string]$Id, [string]$Layer, [string]$Name,
        [ValidateSet('ok', 'warn', 'bad', 'skip')][string]$Status,
        [string]$Message, [string]$Hint = '', [string]$Repair = ''
    )
    $results.Add([pscustomobject]@{
        Id = $Id; Layer = $Layer; Name = $Name; Status = $Status
        Message = $Message; Hint = $Hint; Repair = $Repair
    })
}

# 目标模式: 显式指定优先, 否则按 state.json 推断
if ($Expect -eq 'auto') {
    $st = Get-State
    $Expect = if ($st -eq 'vps') { 'vps' } else { 'daily' }
}

# ============ L1 收件 ============
$topo = Get-NetTopology

if ($topo.Primary) {
    Add-R 'ROUTE-DEFAULT' 'L1 收件' '默认路由' 'ok' `
        ("主用 {0} -> {1} (度量 {2})" -f $topo.Primary.Alias, $topo.Primary.NextHop, $topo.Primary.Effective)
} else {
    Add-R 'ROUTE-DEFAULT' 'L1 收件' '默认路由' 'bad' '没有可用的默认路由' '网卡没拿到 DHCP 或没插网线/没连 WiFi' 'open-ncpa'
}

if ($topo.Dual) {
    $detail = ($topo.PhysRoutes | Sort-Object Effective | ForEach-Object { "$($_.Alias)=$($_.Effective)" }) -join ' < '
    $tunNote = ''
    if (@($topo.TunRoutes).Count -gt 0) { $tunNote = "；TUN $($topo.TunRoutes[0].Alias) 已接管全部流量" }
    if ($topo.Tie) {
        Add-R 'ROUTE-DUAL' 'L1 收件' '双默认路由' 'warn' `
            ("两条物理默认路由度量打平: {0}{1}；可能被 WiFi 抢走网线" -f $detail, $tunNote) `
            '需要时点右侧锁定有线优先(有线 10 / WiFi 60)' 'lock-metric'
    } else {
        Add-R 'ROUTE-DUAL' 'L1 收件' '双默认路由' 'ok' `
            ("物理默认路由: {0}，按度量小者优先{1}" -f $detail, $tunNote)
    }
} elseif (@($topo.TunRoutes).Count -gt 0) {
    Add-R 'ROUTE-DUAL' 'L1 收件' '双默认路由' 'ok' ("物理默认路由经 {0}，TUN {1} 已接管全部流量" -f $topo.Primary.Alias, $topo.TunRoutes[0].Alias)
} else {
    Add-R 'ROUTE-DUAL' 'L1 收件' '双默认路由' 'ok' '只有一条默认路由'
}

$downNics = @($topo.Nics | Where-Object { $_.Status -ne 'Up' } | Select-Object -ExpandProperty Name)
if ($downNics.Count -eq 0) {
    Add-R 'NIC-STATE' 'L1 收件' '物理网卡' 'ok' (($topo.Nics | ForEach-Object { "$($_.Name)[$($_.LinkSpeed)]" }) -join ' / ')
} else {
    Add-R 'NIC-STATE' 'L1 收件' '物理网卡' 'warn' ("未连接: " + ($downNics -join ', ')) '拔掉的网卡不影响使用'
}

# 网卡 DNS 是否被钉成 fake-ip 地址(教训 1: 这是全断网的唯一根因)
# B02: 不再写死 "以太网"/"WLAN" 两个别名 —— 遍历所有 Up 网卡（含 TUN 自己）。
# 读不到就如实说读不到，不能因为没读到就宣布"没有残留"。
# 2026-12-03 修（误报）：TUN 网卡自己的 198.18.0.2 是内核设的 fake-ip DNS，属正常；
#   教训 1 的事故是**物理网卡**被钉成 198.18.x。两者必须分开算，否则 TUN 一 Up 就报 bad。
$badDns = @()
$tunDns = @()
$dnsAll = Get-AllDnsSetup
if ($dnsAll.Known -eq $false -and @($dnsAll.Items).Count -eq 0) {
    Add-R 'DNS-FAKEIP' 'L1 收件' '网卡 DNS 指向 fake-ip' 'warn' '读不到网卡 DNS 现状，无法判断有没有 fake-ip 残留' $dnsAll.Reason ''
} else {
    foreach ($it in @($dnsAll.Items)) {
        if (-not $it.IsFakeIp) { continue }
        if ($it.IsTun) { $tunDns += ("{0}(ifIndex {1})" -f $it.Alias, $it.IfIndex) }
        else { $badDns += ("{0}(ifIndex {1})" -f $it.Alias, $it.IfIndex) }
    }
    if ($badDns.Count -gt 0) {
        Add-R 'DNS-FAKEIP' 'L1 收件' '网卡 DNS 指向 fake-ip' 'bad' `
            ("{0} 的 DNS 被钉成 198.18.x（Clash 虚拟地址）" -f ($badDns -join ', ')) `
            '内核没接管时这个地址无人应答 -> 全机域名解析失败，关掉 Clash 也救不回。修复只重置"被污染且原本由 DHCP 下发"的网卡，静态 DNS 一律不动' 'reset-nic-dns'
    } elseif ($tunDns.Count -gt 0) {
        Add-R 'DNS-FAKEIP' 'L1 收件' '网卡 DNS 指向 fake-ip' 'ok' `
            ("物理网卡 DNS 都是真实地址；{0} 的 198.18.x 是 TUN 自己按 fake-ip-range 设的，属正常" -f ($tunDns -join ', '))
    } else {
        Add-R 'DNS-FAKEIP' 'L1 收件' '网卡 DNS 指向 fake-ip' 'ok' '所有 Up 网卡的 DNS 都是真实地址（没有 198.18.x 残留）'
    }
}

$dns = Test-DnsResolve
if ($dns.Ok) {
    Add-R 'NET-DNS' 'L1 收件' '域名解析' 'ok' "www.cloudflare.com -> $($dns.Ip)"
} else {
    Add-R 'NET-DNS' 'L1 收件' '域名解析' 'bad' '域名解析失败' '先看 DNS 缓存/网卡 DNS，再确认 Portal 是否通过' 'flush-dns'
}

# ============ 分层探针 + 归因（阶段4 核心修正）============
# 旧逻辑的错：204 探针返回 000 就直接判"校园网掉认证"，于是给出 open-portal 建议。
# 实测反例（2026-11-28 22:04）：TUN 开着 + GLOBAL=DIRECT 时，所有无代理请求被 TUN 抓走又出不去，
# 204 探针必然 000 —— 那不是校园网问题，是隧道把自己堵死了。
# 现在：先分层探测(网关/DNS/TCP/HTTPS/204)，再按证据归因；拿不到证据就说"原因未知"。
$layers = Get-ConnectivityLayers
$cause  = Resolve-EgressCause -Layers $layers

$portalName = switch ($cause.Verdict) {
    'ok'             { '校园网认证' }
    'portal'         { '校园网认证' }
    'portal-suspect' { '校园网认证(疑似)' }
    'tunnel'         { '连通异常(隧道残留)' }
    'physical'       { '连通异常(物理链路)' }
    'dns'            { '连通异常(DNS)' }
    'tcp'            { '连通异常(TCP)' }
    'tls'            { '连通异常(TLS)' }
    default          { '连通异常(原因未知)' }
}
$portalStatus = switch ($cause.Verdict) {
    'ok'             { 'ok' }
    'portal-suspect' { 'warn' }
    default          { 'bad' }
}
$portalRepair = switch ($cause.Verdict) {
    'ok'      { '' }
    'portal'  { 'open-portal' }
    'physical'{ 'open-ncpa' }
    'dns'     { 'flush-dns' }
    default   { 'rescue' }
}
$portalHint = $cause.Suggest
if (-not $portalHint) { $portalHint = '' }
# 只有在真的拿到认证跳转地址时，才把地址写进提示（不许拿无意义的 204 探针地址冒充认证页）
if ($cause.Verdict -eq 'portal' -and $layers.Redirect) { $portalHint = "认证页: $($layers.Redirect)；$portalHint" }
Add-R 'NET-PORTAL' 'L1 收件' $portalName $portalStatus $cause.Detail $portalHint $portalRepair

# 分层结果一行展示（供人肉眼核对归因依据）
$layerLine = '网关 {0} | DNS {1} | TCP {2} | HTTPS {3} | 204 {4}' -f `
    $(if ($layers.GatewayIp) { "$($layers.GatewayIp) $($layers.Gateway)" } else { $layers.Gateway }),
    $(if ($layers.DnsIp) { "$($layers.DnsIp) $($layers.Dns)" } else { $layers.Dns }),
    $layers.Tcp, $layers.HttpsCode, $layers.CaptiveCode
Add-R 'CONN-LAYERS' 'L1 收件' '分层探测' $(if ($cause.Verdict -eq 'ok') { 'ok' } else { 'warn' }) $layerLine $(if ($cause.Verdict -eq 'ok') { '' } else { "归因: $($cause.Verdict) @ $($cause.Layer)" }) ''

# 内核说 TUN 开着，但系统里网卡没在接管 —— 这就是 D-01/D-12 的不一致
$tunRt = $null
try { $tunRt = Get-TunRuntime } catch {}
$tunNic = @(Get-TunNic)
$tunNicUp = @($tunNic | Where-Object { $_.Status -eq 'Up' }).Count -gt 0
if ($tunRt) {
    if ($tunRt.Enable -and -not $tunNicUp) {
        $nicState = if ($tunNic.Count -gt 0) { [string]$tunNic[0].Status } else { '不存在' }
        Add-R 'TUN-CONSIST' 'L2 代理' 'TUN 一致性' 'bad' ("内核 TUN=开，但网卡 {0}（不一致，可能导致流量被黑洞）" -f $nicState) '先切一次日常再切回越南，让内核重建网卡；仍不一致就跑 rescue.cmd' 'rescue'
    } elseif ((-not $tunRt.Enable) -and $tunNicUp) {
        Add-R 'TUN-CONSIST' 'L2 代理' 'TUN 一致性' 'bad' '内核 TUN=关，但网卡仍 Up（流量仍被接管）' '先跑 rescue.cmd 清掉残留网卡' 'rescue'
    } else {
        Add-R 'TUN-CONSIST' 'L2 代理' 'TUN 一致性' 'ok' ("内核 TUN={0}，网卡 {1}，一致" -f $(if ($tunRt.Enable) { '开' } else { '关' }), $(if ($tunNicUp) { 'Up' } else { '未接管' }))
    }
}


# IPv6 默认路由(可能绕过代理)
$v6 = @()
try { $v6 = @(Get-NetRoute -DestinationPrefix '::/0' -ErrorAction SilentlyContinue) } catch {}
if ($v6.Count -gt 0) {
    Add-R 'V6-DEFAULT' 'L1 收件' 'IPv6 默认路由' 'warn' ("存在 {0} 条 IPv6 默认路由" -f $v6.Count) 'IPv6 通常不走代理，能出 v6 时可能绕过出口，导致检测页看到国内 v6 地址' 'disable-v6'
} else {
    Add-R 'V6-DEFAULT' 'L1 收件' 'IPv6 默认路由' 'ok' '无 IPv6 默认路由'
}

# ============ L2 代理组件 ============
$svc = Get-ServiceSnapshot $nm.ServiceName
if (-not $svc.Exists) {
    Add-R 'SVC-CLASH' 'L2 代理' 'Clash 服务' 'bad' 'clash_verge_service 不存在' 'Clash Verge 安装不完整，需要重装' 'open-clash-gui'
} elseif ($svc.Status -eq 'Running' -and $svc.StartType -eq 'Auto') {
    Add-R 'SVC-CLASH' 'L2 代理' 'Clash 服务' 'ok' "Running / $($svc.StartType)"
} else {
    Add-R 'SVC-CLASH' 'L2 代理' 'Clash 服务' 'bad' ("{0} / {1}" -f $svc.Status, $svc.StartType) `
        '必须 Running + Automatic。Stopped 时内核降级为 Sidecar(无 SYSTEM 权限)，TUN 会被自动关掉' 'fix-service'
}

$procs = Get-ClashProc
if ($procs.Count -gt 0) {
    Add-R 'PROC-CLASH' 'L2 代理' 'Clash 进程' 'ok' (($procs | ForEach-Object { "$($_.Name)#$($_.Id)" }) -join ' ')
} else {
    Add-R 'PROC-CLASH' 'L2 代理' 'Clash 进程' 'bad' 'Clash Verge 完全没在跑' '切越南模式必须它活着' 'start-clash'
}

$pipe = Get-MihomoPipeName
if ($pipe) {
    $global = $null
    try { $global = Get-GlobalNow } catch {}
    if ($global) {
        Add-R 'API-PIPE' 'L2 代理' '内核 API' 'ok' "管道 $pipe · GLOBAL = $global"
    } else {
        Add-R 'API-PIPE' 'L2 代理' '内核 API' 'bad' "管道 $pipe 存在但读不到 GLOBAL" '内核启动异常，重启 Clash Verge' 'start-clash'
    }
} else {
    Add-R 'API-PIPE' 'L2 代理' '内核 API' 'bad' '找不到 verge-mihomo 管道' '内核没跑或还在启动中' 'start-clash'
}

$mp = Get-ClashPort
if (Test-PortListen $mp) {
    Add-R 'PORT-MIXED' 'L2 代理' '混合端口' 'ok' "$mp 监听中"
} else {
    Add-R 'PORT-MIXED' 'L2 代理' '混合端口' 'bad' "$mp 没有监听" '内核在跑但端口没开，重启内核' 'start-clash'
}

$prof = Get-ProfilesYamlHealth
if ($prof.Ok) {
    Add-R 'CFG-PROFILE' 'L2 代理' 'profiles.yaml' 'ok' '最小格式，可正常加载'
} else {
    Add-R 'CFG-PROFILE' 'L2 代理' 'profiles.yaml' 'bad' $prof.Reason '带多余字段会导致 "profiles.yaml was not loaded"，然后全直连、出口变中国' 'fix-profiles'
}

$tunRt = Get-TunRuntime
$stackCfg = Get-ClashSetting 'stack'
if ($tunRt) {
    $stackBad = ($tunRt.Stack -and $tunRt.Stack -notin @('gvisor', 'system', 'mixed'))
    if ($stackBad) {
        Add-R 'CFG-TUNSTACK' 'L2 代理' 'TUN stack' 'warn' "运行时 stack = $($tunRt.Stack)" '非 gvisor/system/mixed 的取值会被静默忽略并用默认值，实测能用就别动'
    } else {
        Add-R 'CFG-TUNSTACK' 'L2 代理' 'TUN stack' 'ok' "stack = $($tunRt.Stack)"
    }
    $wantTun = ($Expect -eq 'vps')
    if ($tunRt.Enable -eq $wantTun) {
        Add-R 'TUN-RUNTIME' 'L2 代理' 'TUN 状态' 'ok' ("TUN 已{0}（与 {1} 模式一致）" -f $(if ($tunRt.Enable) { '开' } else { '关' }), $Expect)
    } else {
        Add-R 'TUN-RUNTIME' 'L2 代理' 'TUN 状态' 'warn' `
            ("TUN 当前{0}，{1} 模式期望{2}" -f $(if ($tunRt.Enable) { '开' } else { '关' }), $Expect, $(if ($wantTun) { '开' } else { '关' })) `
            '越南模式要 TUN 开(终端也走代理)；日常模式 TUN 关(真正走本地网速)' $(if ($wantTun) { 'tun-on' } else { 'tun-off' })
    }
} else {
    Add-R 'TUN-RUNTIME' 'L2 代理' 'TUN 状态' 'skip' '内核不可达，读不到 TUN 状态'
}

$tunNic = Get-TunNic
if ($tunRt -and $tunRt.Enable) {
    if ($tunNic -and @($tunNic | Where-Object { $_.Status -eq 'Up' }).Count -gt 0) {
        Add-R 'TUN-NIC' 'L2 代理' 'TUN 网卡' 'ok' (($tunNic | ForEach-Object { "$($_.Name)=$($_.Status)" }) -join ' ')
    } else {
        Add-R 'TUN-NIC' 'L2 代理' 'TUN 网卡' 'bad' 'TUN 声称开启但没有 Up 的 TUN 网卡' '内核没权限建网卡(多半是服务没跑)，先修服务' 'fix-service'
    }
} else {
    Add-R 'TUN-NIC' 'L2 代理' 'TUN 网卡' 'skip' 'TUN 关闭中，不需要网卡'
}

# ============ L3 通道与出口 ============
$tcpOk = Test-Tcp -Target $nm.VpsHost -Port $nm.VpsTcpPort -TimeoutMs 3500
if ($tcpOk) {
    Add-R 'VN-TCP' 'L3 通道' 'VPS reality 端口' 'ok' ("{0}:{1} TCP 可达" -f $nm.VpsHost, $nm.VpsTcpPort)
} else {
    Add-R 'VN-TCP' 'L3 通道' 'VPS reality 端口' 'bad' ("{0}:{1} TCP 不可达" -f $nm.VpsHost, $nm.VpsTcpPort) '校园网封端口 / VPS 挂了 / 本机出网断了。这一项不通就不要切越南模式' ''
}

Add-R 'VN-UDP' 'L3 通道' 'Hysteria2 端口' 'skip' ("{0}:{1} UDP" -f $nm.VpsHost, $nm.VpsUdpPort) 'UDP 无法用连接测试判定，只能用实际出口反推（reality 挂了再试 hys）'

$egressClash = $null; $egressRoute = $null
if (-not $Quick) {
    $egressClash = Get-EgressInfo -Port $mp
    $egressRoute = Get-EgressInfo -Port $mp -Bypass
}

if ($Quick) {
    Add-R 'EGRESS-CLASH' 'L3 通道' '经 Clash 出口' 'skip' '快速模式未探测'
    Add-R 'EGRESS-ROUTE' 'L3 通道' '不经代理出口' 'skip' '快速模式未探测'
    Add-R 'EGRESS-VN' 'L3 通道' '出口是否越南' 'skip' '快速模式未探测'
} else {
    if ($egressClash) { Add-R 'EGRESS-CLASH' 'L3 通道' '经 Clash 出口' 'ok' (Format-Egress $egressClash) }
    else { Add-R 'EGRESS-CLASH' 'L3 通道' '经 Clash 出口' 'bad' '经 7897 探测失败' '内核没通，先修 L2' 'start-clash' }

    if ($egressRoute) { Add-R 'EGRESS-ROUTE' 'L3 通道' '不经代理出口' 'ok' (Format-Egress $egressRoute) }
    else { Add-R 'EGRESS-ROUTE' 'L3 通道' '不经代理出口' 'bad' '直连探测失败' '本机出网有问题，看 L1' '' }

    if ($Expect -eq 'vps') {
        if ($egressClash -and $egressClash.Ip -eq $nm.ExpectVn) {
            Add-R 'EGRESS-VN' 'L3 通道' '出口是否越南' 'ok' ("$($egressClash.Ip)  Hanoi/VNPT 家宽 —— 达标")
        } elseif ($egressClash) {
            Add-R 'EGRESS-VN' 'L3 通道' '出口是否越南' 'bad' ("出口是 $($egressClash.Ip) $($egressClash.Country)/$($egressClash.City)") 'reality 线路没通，换 hysteria2 备用线路' 'chain-hys'
        } else {
            Add-R 'EGRESS-VN' 'L3 通道' '出口是否越南' 'bad' '无法判定出口'
        }
    } else {
        if ($egressRoute -and $egressRoute.Ip -eq $nm.ExpectVn) {
            Add-R 'EGRESS-VN' 'L3 通道' '出口是否越南' 'warn' "日常模式但出口还是 $($egressRoute.Ip)" 'TUN 还开着或在走代理，关掉 TUN 才是真正日常' 'tun-off'
        } elseif ($egressRoute) {
            Add-R 'EGRESS-VN' 'L3 通道' '出口是否越南' 'ok' ("日常模式出口 $($egressRoute.Ip) $($egressRoute.Country) —— 符合预期")
        } else {
            Add-R 'EGRESS-VN' 'L3 通道' '出口是否越南' 'skip' '直连不通，无法判定'
        }
    }
}

# 系统代理归属
$proxy = Get-SysProxyState
$ownerText = switch ($proxy.Owner) {
    'nano' { 'Nano 客户端' } 'clash' { 'Clash Verge' } 'none' { '无' } default { $proxy.Owner }
}
if ($Expect -eq 'vps') {
    if ($proxy.Enabled -and $proxy.Owner -eq 'clash') {
        Add-R 'PROXY-OWNER' 'L3 通道' '系统代理归属' 'ok' "已开 -> $($proxy.Server) [Clash Verge]"
    } elseif (-not $proxy.Enabled) {
        Add-R 'PROXY-OWNER' 'L3 通道' '系统代理归属' 'warn' '系统代理关着（靠 TUN 也能出，但浏览器行为会不一致）' 'TUN 开着时可以先不管' 'proxy-clash'
    } else {
        Add-R 'PROXY-OWNER' 'L3 通道' '系统代理归属' 'bad' "被 $ownerText 占着 -> $($proxy.Server)" 'Nano 会抢系统代理；切越南模式前要在 Nano 里关掉它的系统代理开关' 'proxy-clash'
    }
} else {
    if (-not $proxy.Enabled) {
        Add-R 'PROXY-OWNER' 'L3 通道' '系统代理归属' 'ok' '已关闭（日常直连）'
    } elseif ($proxy.Owner -eq 'nano') {
        Add-R 'PROXY-OWNER' 'L3 通道' '系统代理归属' 'ok' "由 Nano 接管 -> $($proxy.Server)（日常用 Nano 线路）"
    } else {
        Add-R 'PROXY-OWNER' 'L3 通道' '系统代理归属' 'warn' "仍指向 $($proxy.Server) [$ownerText]" '日常模式建议关掉，否则走的是代理不是本地网' 'proxy-off'
    }
}

# Nano 与第三方虚拟网卡
# 历史证据：<THIRD_PARTY_IP>（新加坡 G-Core）曾成为出口，用户确认那是 Nano 的节点；
# 该 IP 不在任何持久化配置里，属 Nano 运行期接管系统代理 / 走自己 TAP 网卡的瞬时现象。
$nano = Get-NanoInfo
$tapUp = @(Get-NetAdapter -IncludeHidden -ErrorAction SilentlyContinue |
    Where-Object { $_.Status -eq 'Up' -and $_.InterfaceDescription -match 'TAP-Windows|AnyConnect Virtual|WireGuard|OpenVPN' })
$nanoMsg = if ($nano.Ok) { "Nano 正在运行 (PID $($nano.Id))" } else { 'Nano 未运行' }
if ($tapUp.Count -gt 0) {
    $nanoMsg += '；虚拟网卡 Up: ' + (($tapUp | ForEach-Object { $_.Name }) -join ', ')
}
if ($Expect -eq 'vps') {
    if ($nano.Ok -or $tapUp.Count -gt 0) {
        Add-R 'NANO-STATE' 'L3 通道' 'Nano / 虚拟网卡' 'warn' $nanoMsg 'Nano 会抢系统代理或走自己的 TAP 网卡；越南模式要绝对干净的出口就先把它退掉' ''
    } else {
        Add-R 'NANO-STATE' 'L3 通道' 'Nano / 虚拟网卡' 'ok' 'Nano 未运行，也没有第三方虚拟网卡接管流量'
    }
} else {
    Add-R 'NANO-STATE' 'L3 通道' 'Nano / 虚拟网卡' 'ok' $nanoMsg
}

# ============ L4 环境一致性 ============
$env4 = Get-EnvSnapshot
if ($env4.TimeZone -eq $nm.ExpectTz) {
    Add-R 'ENV-TZ' 'L4 环境' '时区' 'ok' "$($env4.TimeZone) (+07:00)"
} else {
    Add-R 'ENV-TZ' 'L4 环境' '时区' 'bad' "当前 $($env4.TimeZone)" '检测页会看时区与出口国是否一致' 'set-tz'
}

if ($env4.TzAutoUpdate.StartType -eq 'Disabled') {
    Add-R 'ENV-TZUPDATE' 'L4 环境' '时区自动更新' 'ok' 'tzautoupdate 已禁用（必要）'
} else {
    Add-R 'ENV-TZUPDATE' 'L4 环境' '时区自动更新' 'bad' ("tzautoupdate = $($env4.TzAutoUpdate.StartType)/$($env4.TzAutoUpdate.Status)") '必须在开机时抢在它之前禁用，否则 Windows 会按国内网络改回北京时间' 'fix-tzupdate'
}

if ($env4.GeoNation -eq $nm.ExpectGeo) {
    Add-R 'ENV-GEO' 'L4 环境' '区域代码' 'ok' ("Geo\Nation = {0} (越南)" -f $env4.GeoNation)
} else {
    Add-R 'ENV-GEO' 'L4 环境' '区域代码' 'warn' ("Geo\Nation = {0}" -f $env4.GeoNation) '检测页的区域项会不一致' 'set-geo'
}

if ($env4.Culture -match '^en-') {
    Add-R 'ENV-CULTURE' 'L4 环境' '系统文化' 'ok' "$($env4.Culture)（UI 语言 zh-CN 是有意保留）"
} else {
    Add-R 'ENV-CULTURE' 'L4 环境' '系统文化' 'warn' "当前 $($env4.Culture)" '注意：已经装好的中文字体包会随文化设置漂移，动了要重新调'
}

if ($env4.CjkFonts.Count -eq 0) {
    Add-R 'ENV-FONT' 'L4 环境' '中文字体残留' 'ok' 'C:\Windows\Fonts 已无中文字体'
} else {
    Add-R 'ENV-FONT' 'L4 环境' '中文字体残留' 'warn' ("C:\Windows\Fonts 仍有 {0} 个: {1}" -f $env4.CjkFonts.Count, (($env4.CjkFonts | Select-Object -First 4) -join ',')) '字体包已卸载，这些文件要重启才彻底消失'
}

$dohOk = $true
foreach ($k in $env4.Doh.Keys) {
    $v = $env4.Doh[$k]
    if (-not $v -or $v.Mode -ne 'secure') { $dohOk = $false }
}
if ($dohOk) {
    Add-R 'ENV-DOH' 'L4 环境' '浏览器 DoH' 'ok' 'Chrome / Edge 均为 secure + cloudflare'
} else {
    Add-R 'ENV-DOH' 'L4 环境' '浏览器 DoH' 'warn' 'DoH 策略不完整' '检测页的 DNS 项可能因此扣分' 'set-doh'
}

# ============ 汇总 ============
$bad  = @($results | Where-Object { $_.Status -eq 'bad' })
$warn = @($results | Where-Object { $_.Status -eq 'warn' })
$okN  = @($results | Where-Object { $_.Status -eq 'ok' }).Count

if ($Json) {
    [pscustomobject]@{
        expect  = $Expect
        at      = (Get-Date).ToString('s')
        summary = [pscustomobject]@{
            ok = $okN; warn = $warn.Count; bad = $bad.Count
            healthy = ($bad.Count -eq 0)
        }
        items = $results
    } | ConvertTo-Json -Depth 5
    return
}

Write-Host ''
Write-Host '  ============================================================' -ForegroundColor DarkCyan
Write-Host "    netmode 体检  ·  目标模式: $Expect" -ForegroundColor White
Write-Host '  ============================================================' -ForegroundColor DarkCyan

$layer = ''
foreach ($r in $results) {
    if ($r.Layer -ne $layer) {
        $layer = $r.Layer
        Write-Host ''
        Write-Host "  --- $layer ---" -ForegroundColor DarkCyan
    }
    $tag = switch ($r.Status) {
        'ok'   { '[OK] '; } 'warn' { '[??] '; } 'bad' { '[!!] '; } 'skip' { '[--] '; }
    }
    $color = switch ($r.Status) {
        'ok' { 'Green' } 'warn' { 'Yellow' } 'bad' { 'Red' } 'skip' { 'DarkGray' }
    }
    Write-Host ("  $tag{0,-22} {1}" -f $r.Name, $r.Message) -ForegroundColor $color
    if ($r.Hint -and $r.Status -in @('warn', 'bad')) {
        Write-Host ("       -> $($r.Hint)") -ForegroundColor DarkGray
    }
}

Write-Host ''
$line = "  汇总: ok=$okN  warn=$($warn.Count)  bad=$($bad.Count)"
if ($bad.Count -eq 0) { Write-Host $line -ForegroundColor Green; Write-Host '  => 结构层面健康。最终以 https://ip.net.coffee/claude 实际打开为准' -ForegroundColor Green }
else { Write-Host $line -ForegroundColor Red; Write-Host ("  => 需要处理的: " + (($bad | ForEach-Object { $_.Name }) -join ', ')) -ForegroundColor Red }
Write-Host ''

Write-Ledger -Action "diag:$Expect" -Result $(if ($bad.Count -eq 0) { 'ok' } else { 'bad' }) -Detail ("ok=$okN warn=$($warn.Count) bad=$($bad.Count)")
