#requires -version 7
<#
    rescue.ps1 — 独立紧急直连恢复工具（netmode 阶段1 / P0）
    ============================================================================
    设计原则（逐条对应任务书阶段1要求）：
      1. 独立：不 dot-source lib\core.ps1，不调 Clash API，不联网，不读 state.json
      2. 离线可用：只用 Windows 本地命令与 .NET
      3. 不依赖状态文件：所有判断来自实时系统事实
      4. 无预检阻断：任何探测失败都只报告，不阻止后续步骤
      5. 可重复执行：全部步骤幂等
      6. 不误伤：只动 Meta 隧道网卡；物理网卡与第三方 VPN 网卡一律在保护名单
      7. 不覆盖静态 DNS：只在检测到 198.18.* 污染时才重置，且先备份原值
      8. 分开报告：本地操作结果 / 互联网连通结果 分开给结论
      9. 不虚构认证页：拿不到真实 redirect 就不打开任何地址
    ============================================================================
    用法：
      pwsh -File rescue.ps1                 交互式（免提权部分直接做，需要管理员时提示）
      pwsh -File rescue.ps1 -CheckOnly      只检查，不改任何东西（最安全）
      pwsh -File rescue.ps1 -Yes            不询问，直接执行免提权步骤
      pwsh -File rescue.ps1 -Sim <场景>     Mock 测试（不碰真实系统）
      pwsh -File rescue.ps1 -ListSim        列出所有 Mock 场景
    管理员步骤（禁用 Meta 网卡、重置网卡 DNS）请用 rescue-admin.cmd 启动。
#>
[CmdletBinding()]
param(
    [switch]$CheckOnly,
    [switch]$Yes,
    [string]$Sim,
    [switch]$ListSim,
    [string]$LogDir = (Join-Path $PSScriptRoot 'logs')
)

$ErrorActionPreference = 'Continue'
# 输出编码：被 Start-Process 重定向到文件时，默认编码会把中文写成 ?，
# 救援记录就变成天书（V3 行为测试 B-12 暴露）。统一钉成 UTF-8。
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
# V3/A01+A10: 与 mode.ps1 / repair.ps1 / GUI 使用同一把 OS 命名互斥。
# 这个工具不 dot-source core.ps1（离线独立性），所以这里自带一份最小实现，
# 但锁名必须与 core.ps1 的 $script:NM.MutexName 完全一致，否则等于没有互斥。
$script:MutexName = 'Global\netmode-netcfg-mutex'
$script:MutexHandle = $null
$script:HoldMutex = $false

# C05: 默认只读。这个脚本是"救网络"用的，被人直接 -File 跑一次就动手改网络，
# 恰恰是最危险的情况。所以默认一律只读；只有显式 -Yes 才允许真正修改。
# -Sim 是 Mock，不碰真实系统，不在此列。
if ((-not $Yes) -and (-not $Sim)) { $CheckOnly = $true }

$script:Results = [System.Collections.Generic.List[object]]::new()
$script:LocalDirty = $false       # 本地做过修改
$script:NeedAdmin = [System.Collections.Generic.List[string]]::new()
$script:SimMode = [bool]$Sim
$script:Ts = Get-Date -Format 'yyyyMMdd-HHmmss'
# V3.2/F03：TUN 网卡自己的 fake-ip DNS（正常现象），由 Get-PollutedDns 填充，只用于报告展示
$script:TunSelfDns = @()

# ============================ 输出层 ============================
function W-Head([string]$t) { Write-Host ''; Write-Host "== $t ==" -ForegroundColor Cyan }
function W-Ok([string]$t)   { Write-Host "  [OK]   $t" -ForegroundColor Green }
function W-Bad([string]$t)  { Write-Host "  [FAIL] $t" -ForegroundColor Red }
function W-Warn([string]$t) { Write-Host "  [WARN] $t" -ForegroundColor Yellow }
function W-Skip([string]$t) { Write-Host "  [SKIP] $t" -ForegroundColor DarkGray }
function W-Info([string]$t) { Write-Host "  [INFO] $t" -ForegroundColor Gray }
function W-Pin([string]$t)  { Write-Host "         $t" -ForegroundColor DarkGray }

function Add-Result {
    param([string]$Step, [string]$Status, [string]$Detail, [string]$Action = '')
    $script:Results.Add([pscustomobject]@{
        Step = $Step; Status = $Status; Detail = $Detail; Action = $Action; At = (Get-Date -Format 'HH:mm:ss')
    })
    switch ($Status) {
        'ok'   { W-Ok   "$Step — $Detail" }
        'fail' { W-Bad  "$Step — $Detail" }
        'warn' { W-Warn "$Step — $Detail" }
        'skip' { W-Skip "$Step — $Detail" }
        default { W-Info "$Step — $Detail" }
    }
    if ($Action) { W-Pin "动作: $Action" }
}

# ============================ 提权状态 ============================
function Test-Admin {
    if ($script:SimMode) { return $false }
    try {
        $id = [Security.Principal.WindowsIdentity]::GetCurrent()
        $p  = [Security.Principal.WindowsPrincipal]::new($id)
        return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    } catch { return $false }
}

# ============================ 状态采集（唯一系统读取入口，可 Mock） ============================
function Get-RescueState {
    <#
      返回一个纯数据对象，所有判断都基于它。
      -Sim 时从模拟表取，完全不碰真实系统 —— 这是 Mock 测试的基础。
    #>
    if ($script:SimMode) {
        $d = Get-SimData -Name $Sim
        if (-not $d) { throw "未知模拟场景: $Sim（用 -ListSim 查看）" }
        $d.IsAdmin = (Test-Admin)
        return $d
    }

    $adm = Test-Admin
    # C05：每一次查询都要能区分"查到了什么"和"查不出来"。
    # 把"查询失败"当成"关闭 / 不存在 / 直连"，是这个工具最容易被信任的一类假象。
    $adaptersOk = $true
    $adapters = @()
    try {
        $adapters = @(Get-NetAdapter -IncludeHidden -ErrorAction Stop |
            Select-Object Name, InterfaceDescription, Status, ifIndex, MacAddress)
    } catch { $adaptersOk = $false }

    $dnsOk = $true
    $dns = @()
    try {
        $dns = @(Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction Stop |
            Select-Object InterfaceAlias, InterfaceIndex, @{n='Servers';e={ @($_.ServerAddresses) }})
    } catch { $dnsOk = $false }

    $routesOk = $true
    $routes = @()
    try {
        $routes = @(Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
            Select-Object InterfaceAlias, ifIndex, NextHop, RouteMetric, RouteStore)
    } catch { $routesOk = $false }

    $sys = $null
    $sysOk = $true
    try { $sys = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop } catch { $sysOk = $false }

    # netsh 输出必须真的出现已知字样，才算"查到了"；空输出不等于 Direct access
    $winhttp = ''
    $winhttpOk = $false
    try {
        $winhttp = (netsh winhttp show proxy 2>&1 | Out-String)
        if ($winhttp -match 'Direct access|Proxy Server|代理服务器') { $winhttpOk = $true }
    } catch { }

    [pscustomobject]@{
        IsAdmin       = $adm
        Adapters      = $adapters
        AdaptersKnown = $adaptersOk
        Dns           = $dns
        DnsKnown      = $dnsOk
        Routes        = $routes
        RoutesKnown   = $routesOk
        SysProxy      = [pscustomobject]@{
            Enable = if ($null -ne $sys.ProxyEnable) { [int]$sys.ProxyEnable } else { $null }
            Server = if ($null -ne $sys.ProxyServer) { [string]$sys.ProxyServer } else { '' }
            Known  = $sysOk
        }
        WinHttp       = $winhttp
        WinHttpKnown  = $winhttpOk
        Procs         = @(Get-Process clash-verge, verge-mihomo, nano -ErrorAction SilentlyContinue | Select-Object Name, Id)
        Net           = (Get-NetProbe)
    }
}

function Get-NetProbe {
    <# 分层连通性探测，每层独立，任一层失败不影响其它层 #>
    $r = [ordered]@{
        Gateway = $null; GatewayIp = ''; DnsResolve = $null; DnsIp = ''
        Tcp443 = $null; Https = $null; HttpsCode = ''; Probe204 = ''; CaptiveUrl = ''
        Probes = $null
    }
    # 1 物理网关
    try {
        $gw = Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
              Where-Object { $_.InterfaceAlias -notmatch 'Meta|Tunnel|Loopback' } |
              Sort-Object { (Get-NetIPInterface -InterfaceIndex $_.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).InterfaceMetric } |
              Select-Object -First 1 -ExpandProperty NextHop
        if ($gw) {
            $r.GatewayIp = $gw
            $r.Gateway = Test-Connection -TargetName $gw -Count 1 -Quiet -TimeoutSeconds 2 -ErrorAction SilentlyContinue
        }
    } catch { }
    # 2 DNS 解析（用系统解析器，不指定服务器）
    try {
        $h = Resolve-DnsName -Name 'www.cloudflare.com' -Type A -DnsOnly:$false -ErrorAction Stop -QuickTimeout |
             Where-Object { $_.IPAddress } | Select-Object -First 1
        if ($h) { $r.DnsIp = $h.IPAddress; $r.DnsResolve = $true } else { $r.DnsResolve = $false }
    } catch { $r.DnsResolve = $false }
    # 3 TCP 443
    try {
        $c = [System.Net.Sockets.TcpClient]::new()
        $t = $c.ConnectAsync('104.16.124.96', 443)
        $r.Tcp443 = $t.Wait(4000)
        $c.Dispose()
    } catch { $r.Tcp443 = $false }
    # 4 HTTPS 端到端
    $o = $null
    try {
        $o = curl.exe -s -o NUL -w '%{http_code}' --max-time 8 https://www.cloudflare.com/cdn-cgi/trace --noproxy '*' 2>&1
        $r.HttpsCode = ("$o").Trim()
        $r.Https = ($r.HttpsCode -eq '200')
    } catch { $r.Https = $false }
    # 4b A08: cloudflare 不通时再补两个探针，避免"单站误判整体断网"
    #     反过来，cloudflare 已经通了就不再打多余请求。
    $r.Probes = [ordered]@{ Cloudflare = [bool]$r.Https; MsftConnect = $null; Baidu = $null }
    if (-not $r.Https) {
        foreach ($pair in @(
            @('MsftConnect', 'http://www.msftconnecttest.com/connecttest.txt'),
            @('Baidu',       'http://www.baidu.com')
        )) {
            try {
                $c2 = ("$(curl.exe -s -o NUL -w '%{http_code}' --max-time 6 --noproxy '*' $pair[1] 2>&1)").Trim()
                $r.Probes[$pair[0]] = ($c2 -match '^[23]\d\d$')
            } catch { $r.Probes[$pair[0]] = $false }
        }
    }
    # 5 204 探针（区分「通」「不通」；不据此判断认证状态）
    try {
        $raw = curl.exe -s -D - -o NUL --max-time 8 http://connect.rom.miui.com/generate_204 --noproxy '*' 2>&1
        $code = ([regex]::Match(($raw | Out-String), 'HTTP/\d(?:\.\d)?\s+(\d{3})')).Groups[1].Value
        $loc  = ([regex]::Match(($raw | Out-String), '(?im)^location:\s*(\S+)')).Groups[1].Value
        $r.Probe204 = $code
        if ($loc) { $r.CaptiveUrl = $loc }
    } catch { $r.Probe204 = '' }
    [pscustomobject]$r
}

# ============================ 保护名单 ============================
# 绝不允许本工具禁用的网卡特征（物理网卡 / 已知第三方 VPN / 虚拟化平台）
$script:ProtectedDescPattern = 'Realtek|Intel\(R\)|MediaTek|Qualcomm|Broadcom|Wireless|Wi-Fi|WiFi|Ethernet|AnyConnect|TAP-Windows|OpenVPN|WireGuard|Hyper-V|VMware|VirtualBox|Loopback|Bluetooth'
# V3/A06: 本工具只处理「能确认归属」的隧道网卡。
# V2 用 'wintun' 泛匹配 —— 但 Wintun 是微软的通用 TUN 驱动，WireGuard、Tailscale、
# Cloudflare WARP 等第三方 VPN 都会创建 wintun 网卡，泛匹配会误伤别人的 VPN。
# 现在分两类：
#   Owned   —— 名字/描述明确是本项目用的 Clash/mihomo TUN（Meta / Meta Tunnel），才允许禁用
#   Suspect  —— 看起来是 wintun 隧道但无法确认归属，只报告，绝不动手
$script:MetaMatchPattern = '^Meta$|Meta Tunnel|mihomo'
$script:WintunSuspectPattern = 'wintun|tunnel|tap|tun'

function Test-ProtectedAdapter {
    param($Adapter)
    if (-not $Adapter) { return $true }
    if ($Adapter.InterfaceDescription -match $script:ProtectedDescPattern) { return $true }
    return $false
}

function Get-MetaAdapters {
    <# 只返回「能确认属于本项目」的隧道网卡（A06） #>
    param($State)
    @($State.Adapters | Where-Object {
        ($_.Name -eq 'Meta') -or
        ($_.InterfaceDescription -match 'Meta Tunnel') -or
        ($_.InterfaceDescription -match 'mihomo') -or
        ($_.Name -match 'mihomo')
    } | Where-Object { -not (Test-ProtectedAdapter $_) })
}

function Get-SuspectAdapters {
    <#
      疑似隧道网卡但归属不明（A06）。
      这些可能是我们自己的，也可能是 WireGuard/Tailscale/WARP 等别人的 —— 一律只报告。
    #>
    param($State)
    $owned = @(Get-MetaAdapters -State $State | ForEach-Object { $_.ifIndex })
    @($State.Adapters | Where-Object {
        ($_.ifIndex -notin $owned) -and
        (-not (Test-ProtectedAdapter $_)) -and
        (($_.InterfaceDescription -match $script:WintunSuspectPattern) -or ($_.Name -match $script:WintunSuspectPattern)) -and
        ($_.Status -in @('Up', 'Connected'))
    })
}

function Get-DnsOrigin {
    <#
      V3/A07: 判断某张网卡的 DNS 是「DHCP 下发」还是「用户手工设置」。
      仅凭 DNS 地址本身无法区分（198.18.0.2 也可能是用户自己填的），所以查注册表里
      Tcpip\Parameters\Interfaces\{GUID} 的 NameServer / DhcpNameServer：
        NameServer 有值      → static（用户手工设的，绝不动）
        DhcpNameServer 有值  → dhcp  （路由器下发的，可以重置回 DHCP）
        两者都读不到         → unknown（不自动重置，只报告 + 给手动命令）
    #>
    param([int]$InterfaceIndex)
    $r = [pscustomobject]@{ Origin = 'unknown'; NameServer = ''; DhcpNameServer = ''; Reason = '' }
    try {
        $ad = Get-NetAdapter -InterfaceIndex $InterfaceIndex -ErrorAction Stop
        $guid = $ad.InterfaceGuid
        if (-not $guid) { $r.Reason = '拿不到网卡 GUID'; return $r }
        $key = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$guid"
        if (-not (Test-Path $key)) { $r.Reason = '注册表项不存在'; return $r }
        $ns = (Get-ItemProperty -Path $key -Name NameServer -ErrorAction SilentlyContinue).NameServer
        $dn = (Get-ItemProperty -Path $key -Name DhcpNameServer -ErrorAction SilentlyContinue).DhcpNameServer
        $r.NameServer = [string]$ns
        $r.DhcpNameServer = [string]$dn
        if ($ns -and $ns.Trim()) { $r.Origin = 'static' }
        elseif ($dn -and $dn.Trim()) { $r.Origin = 'dhcp' }
        else { $r.Reason = '注册表里两个值都没有' }
    } catch {
        $r.Reason = "读取失败: $($_.Exception.Message)"
    }
    return $r
}

function Get-KnownGoodDns {
    <#
      A07: 找「已知可信的原始 DNS」。只认本项目历史上真的记下来过的原始值，
      不去猜、不去查公网、不写死任何地址。
      来源：netmode-backups\*\snapshot-before.json 里的 Dns 字段（dev 与 prod 两处都找）。
    #>
    param([int]$InterfaceIndex, [string]$Alias)
    $roots = @(
        (Join-Path $PSScriptRoot '..\netmode-backups'),
        (Join-Path $env:USERPROFILE 'netmode-backups')
    )
    foreach ($root in $roots) {
        if (-not (Test-Path $root)) { continue }
        $files = @(Get-ChildItem -Path $root -Filter 'snapshot-before.json' -Recurse -ErrorAction SilentlyContinue |
                   Sort-Object LastWriteTime -Descending)
        foreach ($f in $files) {
            try {
                $j = Get-Content $f.FullName -Raw -Encoding utf8 | ConvertFrom-Json
                $list = @($j.Dns)
                foreach ($d in $list) {
                    if ($null -eq $d) { continue }
                    $srv = @($d.Servers | Where-Object { $_ })
                    if ($srv.Count -eq 0) { continue }
                    $hit = ($d.InterfaceIndex -eq $InterfaceIndex) -or ($Alias -and $d.InterfaceAlias -eq $Alias)
                    if ($hit -and -not ($srv | Where-Object { $_ -match '^198\.1[89]\.' })) {
                        return [pscustomobject]@{ Known = $true; Servers = $srv; Source = $f.FullName }
                    }
                }
            } catch { }
        }
    }
    return [pscustomobject]@{ Known = $false; Servers = @(); Source = '' }
}

function Test-TunAlias {
    <# V3.2/F03：判断某个网卡别名是不是本项目管理的 Clash TUN 隧道网卡。
       只认名字：Meta / Clash / Mihomo / Tun 开头（与 lib\core.ps1 的 Get-AllDnsSetup 同一套规则）。
       注意 Get-DnsClientServerAddress 不返回网卡描述，所以这里只能靠别名。 #>
    param([string]$Alias)
    if (-not $Alias) { return $false }
    return [bool]($Alias -match '^(Meta|Clash|Mihomo|Tun)')
}

function Get-PollutedDns {
    <# 返回 DNS 被指向 fake-ip 网段（198.18.0.0/15）的**物理/用户**网卡，并标注来源（A07）
       V3.2/F03 修正：TUN 网卡（Meta 等）自身的 198.18.0.2 是 mihomo 按 fake-ip-range 主动设的，
       属于 TUN 正常工作的必要条件，绝不能被当成"用户手工污染"去重置 —— 重置了 TUN 就废了。
       这类网卡单独收集到 $script:TunSelfDns，仅供报告展示，不进入待修列表。 #>
    param($State)
    $out = @()
    $tunSelf = @()
    foreach ($d in @($State.Dns)) {
        $srv = @($d.Servers | Where-Object { $_ })
        if (-not ($srv | Where-Object { $_ -match '^198\.1[89]\.' })) { continue }
        if (Test-TunAlias -Alias $d.InterfaceAlias) {
            $tunSelf += [pscustomobject]@{
                InterfaceAlias = $d.InterfaceAlias
                InterfaceIndex = $d.InterfaceIndex
                Servers        = $srv
            }
            continue
        }
        $org = if ($script:SimMode) {
            [pscustomobject]@{ Origin = 'unknown'; NameServer = ''; DhcpNameServer = ''; Reason = '模拟模式不查注册表' }
        } else {
            Get-DnsOrigin -InterfaceIndex $d.InterfaceIndex
        }
        $good = if ($script:SimMode) { [pscustomobject]@{ Known = $false; Servers = @(); Source = '' } }
                else { Get-KnownGoodDns -InterfaceIndex $d.InterfaceIndex -Alias $d.InterfaceAlias }
        $out += [pscustomobject]@{
            InterfaceAlias = $d.InterfaceAlias
            InterfaceIndex = $d.InterfaceIndex
            Servers        = $srv
            Origin         = $org.Origin
            OriginReason   = $org.Reason
            KnownGood      = $good.Known
            KnownGoodDns   = $good.Servers
            KnownGoodSrc   = $good.Source
        }
    }
    $script:TunSelfDns = @($tunSelf)
    @($out)
}

# ============================ 执行层（DryRun / Sim 时只记录不执行） ============================
function Invoke-Action {
    param(
        [string]$Step,
        [string]$Describe,
        [scriptblock]$Script,
        [switch]$NeedsAdmin
    )
    # 权限不足优先判断：即使是模拟模式，也要如实反映"这一步真跑会需要管理员"
    if ($NeedsAdmin -and -not $script:IsAdminNow) {
        $script:NeedAdmin.Add($Describe)
        $suffix = if ($script:SimMode) { '（模拟）' } else { '' }
        Add-Result -Step $Step -Status 'skip' -Detail "需要管理员权限$suffix`: $Describe" -Action '请用 rescue-admin.cmd 重新运行'
        return $false
    }
    if ($script:SimMode) {
        Add-Result -Step $Step -Status 'skip' -Detail "[模拟] $Describe" -Action '模拟模式不执行'
        return $true
    }
    if ($CheckOnly) {
        Add-Result -Step $Step -Status 'skip' -Detail "[只检查] 待执行: $Describe" -Action '未执行（-CheckOnly）'
        return $true
    }
    try {
        # B07: 原生命令（netsh / ipconfig / reg 等）失败时不会抛 PowerShell 异常，
        # 只把退出码放在 $LASTEXITCODE 里。先清零再跑，跑完看它 —— 不能只看"没抛异常"。
        $global:LASTEXITCODE = 0
        $out = & $Script 2>&1
        $code = $global:LASTEXITCODE
        $txt = ("$out" -replace '\s+', ' ').Trim()
        if ($null -ne $code -and $code -ne 0) {
            Add-Result -Step $Step -Status 'fail' -Detail "$Describe — 命令退出码 $code（未生效）" -Action $(if ($txt) { $txt } else { '无输出' })
            return $false
        }
        if ($null -eq $code) {
            # 整段没有原生命令（纯 PowerShell），没有退出码可看 —— 如实标注，
            # 而不是假装验证过。
            Add-Result -Step $Step -Status 'ok' -Detail $Describe -Action $(if ($txt) { $txt } else { '完成，无输出（无原生命令，未验证退出码）' })
        } else {
            Add-Result -Step $Step -Status 'ok' -Detail $Describe -Action $(if ($txt) { $txt } else { '完成，无输出；退出码 0' })
        }
        $script:LocalDirty = $true
        return $true
    } catch {
        Add-Result -Step $Step -Status 'fail' -Detail "$Describe — 异常: $($_.Exception.Message)"
        return $false
    }
}

# ============================ 步骤实现 ============================
function Enter-RescueMutex {
    param([int]$WaitMs = 3000)
    try {
        if (-not $script:MutexHandle) {
            $script:MutexHandle = [System.Threading.Mutex]::new($false, $script:MutexName)
        }
        $got = $script:MutexHandle.WaitOne($WaitMs)
        if ($got) { $script:HoldMutex = $true }
        return [bool]$got
    } catch [System.Threading.AbandonedMutexException] {
        # 上一个持有者异常退出（进程被杀），OS 已把锁交给我们
        $script:HoldMutex = $true
        return $true
    } catch {
        return $false
    }
}

function Exit-RescueMutex {
    if (-not $script:HoldMutex) { return }
    try { $script:MutexHandle.ReleaseMutex() } catch { }
    $script:HoldMutex = $false
}

function Get-RescueLockOwner {
    <# 读 netmode.lock.info.json 只是为了让提示里能写出"是谁在改"，读不到也不影响判断。 #>
    $cands = @(
        (Join-Path $PSScriptRoot 'netmode.lock.info.json'),
        (Join-Path $PSScriptRoot '..\netmode\netmode.lock.info.json')
    )
    foreach ($f in $cands) {
        if (Test-Path $f) {
            try {
                $j = Get-Content $f -Raw -Encoding utf8 | ConvertFrom-Json
                return [pscustomobject]@{ Known = $true; Owner = [string]$j.owner; Pid = [int]$j.pid }
            } catch { }
        }
    }
    return [pscustomobject]@{ Known = $false; Owner = ''; Pid = 0 }
}

function Step-PauseAutoRepair {
    <#
      V3/A01 重写。
      V2 这一段的毛病：只看守夜状态 + 列一下进程，然后把"请你自己关掉 GUI"当成"已经暂停"。
      那不是暂停，那是许愿。现在改为基于 OS 互斥的真实判定：
        - 只读模式（-CheckOnly / -Sim）：不抢锁，只报告谁在占用（只读不会和别人打架）
        - 真实运行：必须先拿到互斥锁。拿不到就如实说"现在有任务正在改网络"，
          并给出用户可控的三条路（等 / 强制 / 退出），绝不无差别杀进程。
    #>
    param($State)

    W-Head 'S1 暂停本项目的自动修复任务'

    # 1) 守夜状态（只读探测 dev 与 prod 两处，不写死生产路径）
    $watchOn = $null
    if ($script:SimMode -and $null -ne $State.PSObject.Properties['WatchOn']) {
        $watchOn = [bool]$State.WatchOn
    } else {
        foreach ($wf in @((Join-Path $PSScriptRoot 'watch-state.json'),
                          (Join-Path $PSScriptRoot '..\netmode\watch-state.json'))) {
            if (Test-Path $wf) {
                try { $watchOn = [bool](Get-Content $wf -Raw | ConvertFrom-Json).on } catch { $watchOn = $null }
                break
            }
        }
    }
    if ($watchOn -eq $true) {
        Add-Result -Step 'S1-watch' -Status 'warn' -Detail '守夜（自动守卫）处于开启状态' -Action '建议先在 GUI 里把「守夜」关掉；本工具不会去改 GUI 的状态文件'
    } elseif ($watchOn -eq $false) {
        Add-Result -Step 'S1-watch' -Status 'ok' -Detail '守夜已关闭'
    } else {
        Add-Result -Step 'S1-watch' -Status 'ok' -Detail '未发现守夜状态文件（视为未启用）'
    }

    # 2) 真正的互斥协调
    $isReadOnly = ($CheckOnly -or $script:SimMode)
    if ($isReadOnly) {
        $busy = -not (Enter-RescueMutex -WaitMs 0)
        # 只读模式：这把锁只用来"瞬时判断有没有人在改"，探到结果就立刻还回去。
        # 只读检查若长期占着锁，用户想看状态反而会挡住真正的修复操作。
        Exit-RescueMutex
        if ($busy) {
            $owner = Get-RescueLockOwner
            Add-Result -Step 'S1-lock' -Status 'warn' -Detail '现在有另一个任务在改网络（只读模式不抢锁，但读到的状态可能正在变化）' `
                -Action $(if ($owner.Known) { "占用者: $($owner.Owner) / PID $($owner.Pid)" } else { '占用者身份未知（信息文件读不到，但锁确实是别人持有）' })
        } else {
            Add-Result -Step 'S1-lock' -Status 'ok' -Detail '当前没有其他任务在改网络'
        }
        return
    }

    # 真实运行：必须拿到锁才能继续
    if (Enter-RescueMutex -WaitMs 3000) {
        Add-Result -Step 'S1-lock' -Status 'ok' -Detail '已取得网络互斥锁 —— 在本次恢复结束前，别的入口不可能同时改网络' -Action '锁由本进程持有到退出'
        return
    }
    $owner = Get-RescueLockOwner
    $who = if ($owner.Known) { "$($owner.Owner) / PID $($owner.Pid)" } else { '身份未知' }
    # B09: 本工具没有 -Force，也不应该有 —— 一个能跳过安全锁的开关，等于把互斥做成摆设。
    # 拿不到锁就如实中止；出路只有"等它结束"或"只看不动"。
    Add-Result -Step 'S1-lock' -Status 'fail' -Detail "拿不到网络互斥锁 —— 现在有任务正在改网络（占用者: $who）" `
        -Action '请二选一：(1) 关掉 GUI / 等当前操作跑完后重跑本工具； (2) 只想看清当前状态就用 -CheckOnly（只读，不抢锁也不改任何东西）'
    $script:AbortByLock = $true
}

function Step-SysProxy {
    param($State)
    W-Head 'S2 关闭系统代理（含 WinHTTP）'
    if ($null -ne $State.SysProxy.Known -and -not $State.SysProxy.Known) {
        # 读不到注册表 ≠ 代理是开着的，也 ≠ 代理是关的。不知道就不动。
        Add-Result -Step 'S2a' -Status 'unknown' -Detail '读注册表失败，无法确认系统代理是开还是关' `
            -Action '本工具没有改任何代理设置。请人工查看：设置 → 网络和 Internet → 代理'
    } elseif ($State.SysProxy.Enable -eq 1) {
        $old = "ProxyEnable=1 Server=$($State.SysProxy.Server)"
        $null = Invoke-Action -Step 'S2a' -Describe "关闭 HKCU 系统代理（原值 $old）" -Script {
            $k = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
            Set-ItemProperty -Path $k -Name ProxyEnable -Value 0 -Type DWord -Force
            # 不删 ProxyServer，只清空启用位；保留原值便于用户自己回填
            # 通知 wininet 刷新
            if (-not ('NmWinInet' -as [type])) {
                Add-Type -Namespace NmWinInet -Name Api -MemberDefinition @'
[DllImport("wininet.dll", SetLastError=true)]
public static extern bool InternetSetOption(IntPtr hInternet, int dwOption, IntPtr lpBuffer, int dwBufferLength);
'@
            }
            [void][NmWinInet.Api]::InternetSetOption([IntPtr]::Zero, 39, [IntPtr]::Zero, 0)  # SETTINGS_CHANGED
            [void][NmWinInet.Api]::InternetSetOption([IntPtr]::Zero, 37, [IntPtr]::Zero, 0)  # REFRESH
            'ProxyEnable=0, wininet 已刷新'
        }
    } else {
        Add-Result -Step 'S2a' -Status 'ok' -Detail '系统代理本来就是关闭的（ProxyEnable=0）'
    }
    # WinHTTP
    if ($null -ne $State.WinHttpKnown -and -not $State.WinHttpKnown) {
        Add-Result -Step 'S2b' -Status 'unknown' -Detail 'netsh 输出无法识别，无法判断 WinHTTP 是否配了代理' `
            -Action '本工具没有重置 WinHTTP。请人工运行：netsh winhttp show proxy'
    } elseif ($State.WinHttp -match 'Proxy Server\(s\)\s*:\s*(\S+)') {
        $null = Invoke-Action -Step 'S2b' -Describe "重置 WinHTTP 代理（原为 $($matches[1])）" -Script {
            netsh winhttp reset proxy | Out-String
        }
    } else {
        Add-Result -Step 'S2b' -Status 'ok' -Detail 'WinHTTP 未配置代理（Direct access）'
    }
}

function Step-MetaNic {
    param($State)
    W-Head 'S3 处理残留的 Meta 隧道网卡'
    if ($null -ne $State.AdaptersKnown -and -not $State.AdaptersKnown) {
        # 网卡列表都读不出来，就不能说"没有残留网卡"。
        Add-Result -Step 'S3' -Status 'unknown' -Detail '读取网卡列表失败，无法判断有没有残留的 Meta 隧道网卡' `
            -Action '本工具没有动任何网卡。请人工查看：ncpa.cpl'
        return
    }
    $metas = Get-MetaAdapters -State $State
    if ($metas.Count -eq 0) {
        Add-Result -Step 'S3' -Status 'ok' -Detail '没有检测到 Meta 隧道网卡'
        return
    }
    foreach ($m in $metas) {
        $desc = "网卡 '$($m.Name)' ($($m.InterfaceDescription)) ifIndex=$($m.ifIndex) 状态=$($m.Status)"
        if (Test-ProtectedAdapter $m) {
            Add-Result -Step 'S3' -Status 'warn' -Detail "$desc 命中保护名单，不动它" -Action '这是物理网卡或已知第三方 VPN，本工具没有权限也不应该动'
            continue
        }
        switch -Regex ([string]$m.Status) {
            '^Up$' {
                $null = Invoke-Action -Step "S3-$($m.Name)" -NeedsAdmin -Describe "禁用处于 Up 状态的 $desc" -Script {
                    Disable-NetAdapter -Name $m.Name -Confirm:$false -ErrorAction Stop
                    Start-Sleep -Milliseconds 800
                    # 重读失败也是一种结果，不能顺手当成"禁用成功"
                    $re = Get-NetAdapter -Name $m.Name -ErrorAction Stop
                    $s = $re.Status
                    if ($s -eq 'Up') { throw "禁用后状态仍为 Up" }
                    if ($s -ne 'Disabled') { throw "禁用后状态为 $s（既不是 Up 也不是 Disabled）—— 结果无法确认" }
                    "已禁用，当前状态=$s"
                }
            }
            '^Disabled$' {
                Add-Result -Step "S3-$($m.Name)" -Status 'ok' -Detail "$desc — 已经禁用，无需处理"
            }            '^Disconnected$' {
                Add-Result -Step "S3-$($m.Name)" -Status 'ok' -Detail "$desc — 已断开，不接管流量"
            }
            default {
                Add-Result -Step "S3-$($m.Name)" -Status 'warn' -Detail "$desc — 状态未知，未做处理" -Action '人工确认后再决定'
            }
        }
    }

    # A06: 归属不明的隧道网卡 —— 只报告，绝不动手
    $suspect = @(Get-SuspectAdapters -State $State)
    if ($suspect.Count -gt 0) {
        Add-Result -Step 'S3-other' -Status 'warn' `
            -Detail "发现 $($suspect.Count) 张无法确认归属的隧道网卡（可能是 WireGuard / Tailscale / WARP 等）" `
            -Action ((($suspect | ForEach-Object { "$($_.Name)[$($_.Status)]" }) -join ', ') + ' —— 本工具不会禁用它们；若确认是你的其它 VPN，请自行关闭')
    }

    # V3.2/F02/F03：把"现在禁用"和"以后要切回 VPS"这两件事讲清楚。
    #   紧急恢复把 Meta 禁用之后，这个状态本身是对的（直连就该没有接管网卡），
    #   但用户下一步通常要切回 VPS 模式 —— 那一步必须由管理员重新启用网卡，
    #   否则内核报 TUN 开着、网卡还是 Disabled，就是 2026-12-03 那次故障。
    $disabled = @($metas | Where-Object { [string]$_.Status -eq 'Disabled' })
    if ($disabled.Count -gt 0) {
        $names = ($disabled | ForEach-Object { $_.Name }) -join ', '
        if (Test-Admin) {
            Add-Result -Step 'S3-note' -Status 'info' `
                -Detail "隧道网卡 $names 目前处于禁用状态。这对『日常直连』是正确的（没有程序接管流量）" `
                -Action "下次切回 VPS 模式时，netmode 会自动把它重新启用（当前已是管理员，可以直接切）"
        } else {
            Add-Result -Step 'S3-note' -Status 'info' `
                -Detail "隧道网卡 $names 目前处于禁用状态。这对『日常直连』是正确的（没有程序接管流量）" `
                -Action ("下次切回 VPS 模式时，必须由管理员重新启用它，否则会出现『内核说 TUN 开着、网卡还是 Disabled』。" +
                         "普通权限下这一步必然失败：请用 $($PSScriptRoot)\netfix.cmd 提权后再执行切换")
        }
    }
}

function Step-DnsCache {
    param($State)
    W-Head 'S4 清理 DNS 缓存'
    $null = Invoke-Action -Step 'S4' -Describe 'Clear-DnsClientCache + ipconfig /flushdns' -Script {
        Clear-DnsClientCache -ErrorAction SilentlyContinue
        (ipconfig /flushdns | Out-String).Trim()
    }
}

function Step-NicDns {
    param($State)
    W-Head 'S5 检查并重置被污染的网卡 DNS'
    $bad = @(Get-PollutedDns -State $State)
    # V3.2/F03：先把"TUN 网卡自己的 fake-ip DNS"讲明白，避免把它误判成污染。
    if (@($script:TunSelfDns).Count -gt 0) {
        foreach ($t in @($script:TunSelfDns)) {
            W-Info "网卡 '$($t.InterfaceAlias)' 的 DNS = $((@($t.Servers) | Where-Object {$_}) -join ', ') —— 这是 Clash 内核给 TUN 网卡设的 fake-ip 地址，属于 TUN 正常工作的必要条件，不是污染，本工具不会碰它"
        }
    }
    if ($bad.Count -eq 0) {
        # 报告当前 DNS 现状，明确"没有动过"
        $shown = ($State.Dns | Where-Object { @($_.Servers).Count -gt 0 } |
                  ForEach-Object { "$($_.InterfaceAlias)=$((@($_.Servers) | Where-Object {$_}) -join '/')" }) -join '; '
        Add-Result -Step 'S5' -Status 'ok' -Detail '没有网卡被指向 fake-ip 网段（198.18.x / 198.19.x）' -Action "当前 DNS: $shown（未做任何修改）"
        return
    }
    foreach ($b in $bad) {
        $servers = (@($b.Servers) | Where-Object { $_ }) -join ', '

        # ---- A07: 先判来源，再决定动不动手 ----
        switch ($b.Origin) {
            'static' {
                Add-Result -Step "S5-$($b.InterfaceAlias)" -Status 'warn' `
                    -Detail "网卡 '$($b.InterfaceAlias)' 的 DNS 是用户手工设置的（$servers），现在是 fake-ip 地址" `
                    -Action ('这是静态配置，本工具不会替你改。请自行执行：netsh interface ip set dns name="' + $b.InterfaceAlias + '" static <你想要的DNS>')
                continue
            }
            'dhcp' {
                # B05: 上面那份判断是"采集状态那一刻"的。真动手之前必须重读一次 ——
                # 网卡身份或 DNS 在查询与操作之间可能已经变了（用户手动改了、别的程序改了、
                # 或者 DHCP 自己续约了）。已经不再指向 fake-ip 就什么都不做，绝不覆盖。
                if ($b.KnownGood) {
                    $kg = ($b.KnownGoodDns | Where-Object { $_ }) -join ','
                    $null = Invoke-Action -Step "S5-$($b.InterfaceAlias)" -NeedsAdmin `
                        -Describe "把网卡 '$($b.InterfaceAlias)' 的 DNS 恢复成本项目记录过的原始值 $kg（当前被指向 $servers）" -Script {
                            $live = @((Get-DnsClientServerAddress -InterfaceIndex $b.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop).ServerAddresses | Where-Object { $_ })
                            $still = @($live | Where-Object { $_ -like '198.18.*' -or $_ -like '198.19.*' }).Count -gt 0
                            if (-not $still) {
                                "动手前重读: DNS 已不再指向 fake-ip（当前 $($live -join ',')），跳过，不覆盖"
                            } else {
                                Set-DnsClientServerAddress -InterfaceIndex $b.InterfaceIndex -ServerAddresses @($b.KnownGoodDns) -ErrorAction Stop
                                Start-Sleep -Milliseconds 500
                                $now = @((Get-DnsClientServerAddress -InterfaceIndex $b.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses | Where-Object { $_ })
                                "已写入原始值，重读确认: " + $(if ($now.Count) { ($now -join ',') } else { '(空)' })
                            }
                        }
                } else {
                    $null = Invoke-Action -Step "S5-$($b.InterfaceAlias)" -NeedsAdmin `
                        -Describe "把网卡 '$($b.InterfaceAlias)' 的 DNS 重置为 DHCP 下发（当前被指向 $servers）" -Script {
                            $live = @((Get-DnsClientServerAddress -InterfaceIndex $b.InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop).ServerAddresses | Where-Object { $_ })
                            $still = @($live | Where-Object { $_ -like '198.18.*' -or $_ -like '198.19.*' }).Count -gt 0
                            if (-not $still) {
                                "动手前重读: DNS 已不再指向 fake-ip（当前 $($live -join ',')），跳过，不覆盖"
                            } else {
                                # 重置为 DHCP 下发，不写入任何固定地址 —— 教训1：绝不把 DNS 钉成单一虚拟地址
                                Set-DnsClientServerAddress -InterfaceIndex $b.InterfaceIndex -ResetServerAddresses -ErrorAction Stop
                                Start-Sleep -Milliseconds 500
                                $now = @((Get-DnsClientServerAddress -InterfaceIndex $b.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue).ServerAddresses | Where-Object { $_ })
                                "重置为 DHCP，重读确认: " + $(if ($now.Count) { ($now -join ',') } else { '(空，等待 DHCP 下发)' })
                            }
                        }
                }
            }
            default {
                Add-Result -Step "S5-$($b.InterfaceAlias)" -Status 'warn' `
                    -Detail "网卡 '$($b.InterfaceAlias)' 的 DNS 指向 fake-ip（$servers），但无法判断它原本是 DHCP 还是你手工设的" `
                    -Action (("原因: " + $(if ($b.OriginReason) { $b.OriginReason } else { '来源未知' }) + '。为不覆盖你自己的配置，本工具没有改动它；确认要重置为 DHCP 请手动执行：netsh interface ip set dns name="' + $b.InterfaceAlias + '" source=dhcp'))
            }
        }
    }
}

function Step-Routes {
    param($State)
    W-Head 'S6 检查路由表'
    $all = @($State.Routes)
    if ($all.Count -eq 0) {
        Add-Result -Step 'S6' -Status 'fail' -Detail '没有任何默认路由 —— 物理网络可能已断开'
        return
    }
    $phys = @($all | Where-Object { $_.InterfaceAlias -notmatch 'Meta|Tunnel' })
    $tun  = @($all | Where-Object { $_.InterfaceAlias -match 'Meta|Tunnel' })
    Add-Result -Step 'S6' -Status 'ok' -Detail "默认路由共 $($all.Count) 条：物理 $($phys.Count) 条、隧道 $($tun.Count) 条" `
        -Action (($all | ForEach-Object { "$($_.InterfaceAlias)→$($_.NextHop)" }) -join ' | ')
    if ($phys.Count -eq 0) {
        Add-Result -Step 'S6-phys' -Status 'fail' -Detail '没有物理默认路由，流量无处可去' -Action '检查网线 / WiFi 是否连着'
    }
}

function Get-RescueVerdict {
    <#
      V3/A08: 把"有没有恢复"拆成用户要求区分的七件事，每件单独给结论，
      不再用单个 Cloudflare 探针一票判定。
        1 本地配置已恢复   —— 本次是否真的改动过（以及改了哪些）
        2 日常直连状态     —— 系统代理是否已关闭（直连的前提）
        3 DNS 可用         —— 系统解析器能否解析出公网地址且不是 fake-ip
        4 部分互联网可达   —— 至少一个探针拿到 2xx/3xx
        5 HTTPS 端到端成功 —— cloudflare trace 拿到 200
        6 校园网认证状态   —— 是否有真实重定向证据（不能凭 000 猜）
        7 未知             —— 以上都不成立时的诚实结论
    #>
    param($State)
    $n = $State.Net
    $localOps = @($script:LocalDirty)
    $didModify = (-not $CheckOnly) -and (-not $script:SimMode) -and [bool]$script:LocalDirty

    $dnsOk = [bool]$n.DnsResolve -and -not ([string]$n.DnsIp -match '^198\.1[89]\.')
    $probeList = @()
    if ($n.Probes) {
        foreach ($k in $n.Probes.Keys) { if ($n.Probes[$k]) { $probeList += $k } }
    }
    if ($n.Https) { $probeList = @('Cloudflare') + @($probeList | Where-Object { $_ -ne 'Cloudflare' }) }
    $anyReach = ($probeList.Count -gt 0)
    $proxyOn = ($State.SysProxy.Enable -eq 1)
    $portalUrl = [string]$n.CaptiveUrl
    $portalSusp = (-not $n.Https) -and ("$($n.Probe204)" -match '^3\d\d$') -and (-not $portalUrl)

    $verdict = if ($n.Https -and $dnsOk -and -not $proxyOn) { 'direct-ok' }
               elseif ($n.Https -and $proxyOn) { 'https-via-proxy' }
               elseif ($anyReach) { 'partial' }
               elseif ($n.Gateway -eq $true -and -not $dnsOk) { 'dns-down' }
               elseif ($n.Gateway -eq $false) { 'physical-down' }
               elseif ($portalUrl -or $portalSusp) { 'portal' }
               else { 'unknown' }

    [pscustomobject]@{
        Verdict      = $verdict
        DidModify    = $didModify
        LocalConfig  = $(if ($didModify) { 'restored' } elseif ($CheckOnly -or $script:SimMode) { 'not-checked' } else { 'nothing-to-do' })
        DirectState  = $(if ($proxyOn) { 'via-proxy' } else { 'direct' })
        DnsOk        = $dnsOk
        DnsIp        = [string]$n.DnsIp
        AnyReach     = $anyReach
        ReachProbes  = ($probeList -join ',')
        HttpsOk      = [bool]$n.Https
        PortalKnown  = [bool]$portalUrl
        PortalUrl    = $portalUrl
        PortalSuspect= $portalSusp
        Probe204     = [string]$n.Probe204
        GatewayOk    = $n.Gateway
    }
}

function Step-Verify {
    param($State)
    W-Head 'S7 实际连通性验证（分层）'
    $n = $State.Net
    # V3.2/F03：判断"解析出 fake-ip"到底正常不正常，必须先知道现在有没有东西在接管流量。
    #   有 TUN 网卡 Up → fake-ip 是正常的（内核代答）；
    #   没有任何接管 → 解析出 fake-ip 反而是坏消息（残留的 DNS 指向了一个没人应答的地址）。
    $tunUp = @(Get-MetaAdapters -State $State | Where-Object { [string]$_.Status -eq 'Up' }).Count -gt 0
    # 网关
    if ($null -eq $n.Gateway) {
        Add-Result -Step 'S7-gw' -Status 'warn' -Detail '无法确定网关（没有物理默认路由）'
    } elseif ($n.Gateway) {
        Add-Result -Step 'S7-gw' -Status 'ok' -Detail "物理网关 $($n.GatewayIp) 可达"
    } else {
        Add-Result -Step 'S7-gw' -Status 'fail' -Detail "物理网关 $($n.GatewayIp) 不可达" -Action '先确认网线/WiFi；若在学校网，可能要先连上 WiFi'
    }
    # DNS —— 分成"查询是否成功"和"结果是否符合当前接管状态"两件事说
    $dnsIsFake = [bool]($n.DnsIp -match '^198\.1[89]\.')
    if ($n.DnsResolve) {
        if ($dnsIsFake -and $tunUp) {
            Add-Result -Step 'S7-dns' -Status 'ok' `
                -Detail "域名解析成功，得到 fake-ip（www.cloudflare.com → $($n.DnsIp)）—— 当前有隧道网卡在接管流量，这是 TUN 模式下的正常结果，不代表污染" `
                -Action '判断是否真的能上网，要看下面的 HTTPS / 204 两层，不能只看这一条'
        } elseif ($dnsIsFake) {
            Add-Result -Step 'S7-dns' -Status 'warn' `
                -Detail "域名解析成功，但得到的是 fake-ip（www.cloudflare.com → $($n.DnsIp)），而当前没有任何隧道网卡在接管流量" `
                -Action ('解析结果和接管状态不一致：这个地址只有 Clash 在代答时才有意义，现在很可能无人应答。' +
                         '请检查物理网卡 DNS 是否被指向 198.18.x（S5 会列出来），以及 Clash 内核是否在跑')
        } else {
            Add-Result -Step 'S7-dns' -Status 'ok' -Detail "域名解析正常（www.cloudflare.com → $($n.DnsIp)，真实公网地址）"
        }
    } else {
        Add-Result -Step 'S7-dns' -Status 'fail' -Detail '域名解析失败' -Action '可能是 DNS 被污染或上游不可达'
    }
    # TCP —— TUN 在工作时握手由 mihomo 本地代答，"连上了"并不等于公网可达
    if ($n.Tcp443) {
        Add-Result -Step 'S7-tcp' -Status 'ok' `
            -Detail "TCP 443 连接成功$(if ($tunUp) { '（注意：隧道在接管，这次握手可能是 Clash 本地代答的）' } else { '' })" `
            -Action $(if ($tunUp) { '它只能说明"有程序应答了握手"，不能证明公网可达；真正的判据是 HTTPS 层' } else { '' })
    } else {
        Add-Result -Step 'S7-tcp' -Status 'fail' -Detail 'TCP 443 连接失败' -Action '链路层或出口被阻'
    }
    # HTTPS
    if ($n.Https) { Add-Result -Step 'S7-https' -Status 'ok' -Detail "HTTPS 端到端成功（HTTP $($n.HttpsCode)）" }
    else { Add-Result -Step 'S7-https' -Status 'fail' -Detail "HTTPS 未通（返回 $($n.HttpsCode)）" -Action 'TLS 握手或证书被干扰' }
    # 204 探针 —— 只用来判断「能不能上网」，不据此判断认证状态
    switch ("$($n.Probe204)") {
        '204' { Add-Result -Step 'S7-204' -Status 'ok' -Detail '204 探针返回 204（未被劫持）' }
        '000' { Add-Result -Step 'S7-204' -Status 'warn' -Detail '204 探针无响应' -Action '注意：000 只说明这次 HTTP 请求没成，可能是完全断网、TUN 干扰、DNS 未解析、也可能被劫持 —— 不能据此断定校园网掉认证' }
        ''    { Add-Result -Step 'S7-204' -Status 'warn' -Detail '204 探针未取得状态码' -Action '同上，原因未知，不要直接归因于认证' }
        default {
            if ($n.Probe204 -match '^3\d\d$') {
                Add-Result -Step 'S7-204' -Status 'warn' -Detail "204 探针返回 $($n.Probe204)（疑似被重定向）" -Action $(if ($n.CaptiveUrl) { "真实认证页: $($n.CaptiveUrl)" } else { '未取得真实重定向地址，本工具不会凭猜测打开任何页面' })
            } else {
                Add-Result -Step 'S7-204' -Status 'info' -Detail "204 探针返回 $($n.Probe204)"
            }
        }
    }
    # A08: 多探针（只有 cloudflare 失败时才补探，避免多余请求）
    if ($n.Probes) {
        # 未探测（null）不等于失败 —— cloudflare 通了就不再打多余请求
        $pl = @($n.Probes.Keys | ForEach-Object {
            $val = $n.Probes[$_]
            "$_=$(if ($null -eq $val) { '未探测' } elseif ($val) { 'ok' } else { 'fail' })"
        }) -join ' '
        $anyOk = @($n.Probes.Keys | Where-Object { $n.Probes[$_] }).Count -gt 0
        Add-Result -Step 'S7-probes' -Status $(if ($anyOk) { 'ok' } else { 'fail' }) `
            -Detail "多探针: $pl" `
            -Action $(if ($anyOk -and -not $n.Https) { '个别目标可达但 cloudflare 不通 —— 属于部分可达，不是彻底断网' } elseif (-not $anyOk) { '所有探针都失败' } else { '' })
    }

    # V3.2/F03：把四层分开结账。三层含义必须分清，不许合并成一个"网通不通"。
    #   ①链路层   = 我能碰到网关/上游（只说明线通了）
    #   ②解析层   = 域名能变成地址（且这个结果是否符合当前接管状态）
    #   ③承载层   = 谁在替流量跑腿（TUN / 系统代理 / 都没有），以及它此刻是否活着
    #   ④端到端   = 真有一个外部服务器回了我 200
    W-Head 'S7x 分层结论'
    $lay1 = if ($n.Gateway) { '通' } elseif ($null -eq $n.Gateway) { '未知' } else { '不通' }
    $lay2 = if (-not $n.DnsResolve) { '解析失败' } elseif ($dnsIsFake -and $tunUp) { "解析成功(fake-ip，与接管状态相符)" } elseif ($dnsIsFake) { "解析成功(fake-ip，但没人接管，不成立)" } else { '解析成功(真实地址)' }
    $lay3 = if ($tunUp) { 'TUN 网卡在接管' } elseif ($n.SysProxy) { "系统代理指向 $($n.SysProxy)" } else { '没有 TUN、没有系统代理（纯直连）' }
    $lay4 = if ($n.Https) { "端到端成功(HTTP $($n.HttpsCode))" } else { "端到端失败(返回 $($n.HttpsCode))" }
    Add-Result -Step 'S7x-1' -Status $(if ($lay1 -eq '通') { 'ok' } elseif ($lay1 -eq '未知') { 'warn' } else { 'fail' }) -Detail "链路层: $lay1"
    Add-Result -Step 'S7x-2' -Status $(if ($n.DnsResolve -and ($lay2 -notmatch '不成立')) { 'ok' } elseif ($n.DnsResolve) { 'warn' } else { 'fail' }) -Detail "解析层: $lay2"
    Add-Result -Step 'S7x-3' -Status 'info' -Detail "承载层: $lay3"
    Add-Result -Step 'S7x-4' -Status $(if ($n.Https) { 'ok' } else { 'fail' }) -Detail "端到端: $lay4"
    if (-not $n.Https) {
        W-Pin '结论只能写到这里：上面四层里，凡是显示"通/成功"的，只代表那层通了。'
        W-Pin '在端到端这一层没有成功之前，任何"是校园网掉认证""是 DNS 坏了""是 Clash 坏了"的说法都属于猜测。'
    }
}

function Step-PortalHint {
    param($State)
    W-Head 'S8 校园网认证提示'
    $n = $State.Net
    $needAuth = ($n.Probe204 -match '^3\d\d$') -or ($n.CaptiveUrl -ne '')
    if ($needAuth) {
        if ($n.CaptiveUrl) {
            Add-Result -Step 'S8' -Status 'warn' -Detail '检测到重定向，可能需要在校园网认证页登录' -Action "认证页: $($n.CaptiveUrl)"
            W-Pin '（复制上面的地址到浏览器打开并登录；本工具不会自动打开，也不会替你填账号）'
        } else {
            Add-Result -Step 'S8' -Status 'warn' -Detail '疑似需要认证，但没有拿到真实重定向地址' -Action '请手动在浏览器里打开任意 http 网站，让它跳到认证页'
        }
        W-Pin '提示：打开认证页 ≠ 认证成功。登录后请再跑一次本工具的验证。'
    } elseif ($n.Https) {
        Add-Result -Step 'S8' -Status 'ok' -Detail '网络已通，无需认证'
    } else {
        Add-Result -Step 'S8' -Status 'warn' -Detail '目的不明：既没有重定向证据，网络也没通' -Action '原因未知。请按 S7 的失败项逐个排查，不要在没有证据时归因于"校园网掉认证"'
    }
}

# ============================ 结论（分开报告） ============================
function Show-Verdict {
    param($State)
    W-Head '结论（分项，不合并成一个"成功"）'
    $v = Get-RescueVerdict -State $State

    # 一、本地配置
    switch ($v.LocalConfig) {
        'restored'      { Write-Host '  【本地配置】已恢复：本次确实改动过设置（见上方 S2~S5 的执行记录）' -ForegroundColor Green }
        'nothing-to-do' { Write-Host '  【本地配置】没有需要改动的东西（本来就没残留）' -ForegroundColor Green }
        default         { Write-Host '  【本地配置】未检查（只检查/模拟模式）' -ForegroundColor DarkGray }
    }
    if ($script:NeedAdmin.Count -gt 0) {
        Write-Host "  【需要管理员】$($script:NeedAdmin.Count) 项没能执行：" -ForegroundColor Yellow
        $script:NeedAdmin | ForEach-Object { Write-Host "     - $_" -ForegroundColor DarkGray }
        Write-Host '     → 右键以管理员身份运行 rescue-admin.cmd 再跑一次' -ForegroundColor Yellow
    }

    # 二、日常直连状态
    if ($v.DirectState -eq 'direct') {
        Write-Host '  【直连状态】系统代理已关闭（直连）' -ForegroundColor Green
    } else {
        Write-Host '  【直连状态】系统代理仍开着 —— 若 Clash 已退出，这会让浏览器彻底上不了网' -ForegroundColor Yellow
    }

    # 三、DNS
    if ($v.DnsOk) {
        Write-Host "  【DNS】可用，解析到 $($v.DnsIp)" -ForegroundColor Green
    } else {
        Write-Host "  【DNS】不可用或仍返回 fake-ip（$($v.DnsIp)）" -ForegroundColor Red
    }

    # 四、部分互联网可达
    if ($v.AnyReach) {
        Write-Host "  【部分可达】是：$($v.ReachProbes)" -ForegroundColor Green
    } else {
        Write-Host '  【部分可达】否：所有探针都没成功' -ForegroundColor Red
    }

    # 五、HTTPS 端到端
    if ($v.HttpsOk) {
        Write-Host '  【HTTPS】端到端成功（cloudflare trace 返回 200）' -ForegroundColor Green
    } else {
        Write-Host "  【HTTPS】未成功（tls/证书/出口被干扰，或链路不通）" -ForegroundColor Red
    }

    # 六、校园网认证
    if ($v.PortalKnown) {
        Write-Host "  【校园网认证】有真实重定向证据 → 大概率需要登录：$($v.PortalUrl)" -ForegroundColor Yellow
        Write-Host '     （打开认证页 ≠ 认证成功；登录后再跑一次本工具）' -ForegroundColor DarkGray
    } elseif ($v.PortalSuspect) {
        Write-Host '  【校园网认证】探针被重定向但拿不到认证地址 —— 疑似，不足以断定' -ForegroundColor Yellow
    } else {
        Write-Host '  【校园网认证】没有重定向证据，不要归因于认证' -ForegroundColor DarkGray
    }

    # 七、总结（诚实）
    Write-Host ''
    $summary = switch ($v.Verdict) {
        'direct-ok'       { '已恢复：直连 + DNS 正常 + HTTPS 端到端成功' }
        'https-via-proxy' { 'HTTPS 能通，但走的是系统代理（不是直连）——请确认 Clash 是否还活着' }
        'partial'         { '部分恢复：有的目标能通、有的不能，属部分可达，不是完全断网' }
        'dns-down'        { '未恢复：网关通但 DNS 挂了（最可能是 DNS 仍指向 fake-ip）' }
        'physical-down'   { '未恢复：物理网关都不通 —— 先确认网线/WiFi 与校园网连接，本地设置再改也没用' }
        'portal'          { '未恢复：有认证证据，请先登录校园网' }
        default           { '原因未知：本地探测没有给出明确结论，请逐条看上面七项' }
    }
    $color = if ($v.Verdict -eq 'direct-ok') { 'Green' } elseif ($v.Verdict -eq 'partial') { 'Yellow' } else { 'Red' }
    Write-Host "  【结论】$summary" -ForegroundColor $color
    Write-Host ''
    Write-Host '  说明：本地配置恢复 ≠ 互联网恢复。上面七项各自独立，不要只看最后一行。' -ForegroundColor DarkGray
}

function Save-RescueLog {
    param($State)
    if ($script:SimMode) { return }
    try {
        if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Path $LogDir -Force | Out-Null }
        $p = Join-Path $LogDir "rescue-$($script:Ts).log"
        $lines = @(
            "rescue.ps1 运行记录  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')",
            "CheckOnly=$CheckOnly  Yes=$Yes  Admin=$(Test-Admin)",
            "主机: $env:COMPUTERNAME  用户: $env:USERNAME",
            ''
        )
        $lines += $script:Results | ForEach-Object { "[$($_.At)] $($_.Status.PadRight(4)) $($_.Step.PadRight(10)) $($_.Detail)$(if($_.Action){" | $($_.Action)"})" }
        $lines += ''
        $lines += '--- 网卡 ---'
        $lines += $State.Adapters | ForEach-Object { "$($_.Name) | $($_.InterfaceDescription) | $($_.Status) | if=$($_.ifIndex)" }
        $lines += '--- DNS ---'
        $lines += $State.Dns | ForEach-Object { "$($_.InterfaceAlias) | $((@($_.Servers) | Where-Object {$_}) -join ',')" }
        $lines += '--- 路由 ---'
        $lines += $State.Routes | ForEach-Object { "$($_.InterfaceAlias) → $($_.NextHop) metric=$($_.RouteMetric)" }
        $lines | Set-Content $p -Encoding utf8
        W-Pin "日志已写: $p"
    } catch { W-Warn "写日志失败: $($_.Exception.Message)" }
}

# ============================ 主流程 ============================
function Invoke-Rescue {
    Write-Host ''
    Write-Host '=====================================================' -ForegroundColor Cyan
    Write-Host '  紧急直连恢复工具  rescue.ps1' -ForegroundColor Cyan
    Write-Host "  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')  模式: $(if($CheckOnly){'只检查'}elseif($Sim){"模拟($Sim)"}else{'执行'})" -ForegroundColor Cyan
    Write-Host '  独立运行：不需要 Clash、不联网、不读 state.json' -ForegroundColor DarkCyan
    Write-Host '=====================================================' -ForegroundColor Cyan

    $script:SimMode = [bool]$Sim
    $state = Get-RescueState
    $script:IsAdminNow = [bool]$state.IsAdmin
    if ($state.IsAdmin) { W-Info '当前以管理员身份运行' } else { W-Info '当前不是管理员：涉及网卡/DNS 的步骤会跳过并提示' }

    # S1 必须在锁协调之后才有意义：S1 自己负责拿锁/判断能不能继续
    Step-PauseAutoRepair -State $state

    if ($script:AbortByLock) {
        # A01: 拿不到互斥锁 = 现在有别的任务正在改网络。此时继续操作只会互相覆盖。
        # 这里明确中止（不静默继续、也不假装成功），并告诉用户下一步怎么做。
        Write-Host ''
        Write-Host '  已中止：没有取得网络互斥锁，本次不做任何修改。' -ForegroundColor Red
        Write-Host '  原因见上面 S1-lock 的提示。退出码 2（表示"因并发占用而中止"）。' -ForegroundColor DarkGray
        Save-RescueLog -State $state
        exit 2
    }

    # B05: 上面那份 $state 是"拿到锁之前"采的。拿到锁的这段时间里网络可能已经被
    # 前一个任务改动过 —— 拿旧状态做决定等于拿过期地图找路。这里重采一次，
    # 后续所有步骤一律用这一份。
    if (-not ($CheckOnly -or $script:SimMode)) {
        # C04：拿锁前的快照可能已经过时（等锁这几秒里别人可能刚改过网络）。
        # 重采失败时**不能**继续拿旧快照去动手 —— 那是拿过期地图改现场。
        $fresh = $null
        try { $fresh = Get-RescueState } catch { $fresh = $null }
        if ($null -ne $fresh) {
            $state = $fresh
            $script:IsAdminNow = [bool]$state.IsAdmin
            Add-Result -Step 'S1-state' -Status 'ok' -Detail '已取得互斥锁，重新采集了实际状态（后续判断基于这一份）'
        } else {
            Add-Result -Step 'S1-state' -Status 'fail' -Detail '取得锁后重新采集状态失败，无法确认当前真实状态' `
                -Action '已停止全部自动修改。下面只把取锁前的只读快照列出来，供你人工判断。'
            $script:AbortByStaleState = $true
        }
    }

    try {
        if ($script:AbortByStaleState) {
            # C04：状态不可信时，只输出只读结论，一个修改步骤都不执行。
            Step-Routes   -State $state
            Step-Verify   -State $state
            Show-Verdict  -State $state
            Save-RescueLog -State $state
            Write-Host ''
            Write-Host '  已按"状态不可确认"处理：没有修改任何设置。' -ForegroundColor Yellow
            Write-Host '  建议先关掉其它 netmode 窗口，再重跑一次 rescue.cmd（默认只读检查）。' -ForegroundColor DarkGray
            return
        }
        Step-SysProxy       -State $state
        Step-MetaNic        -State $state
        Step-DnsCache       -State $state
        Step-NicDns         -State $state
        # 重置 DNS/禁网卡后必须重新采集一次状态，否则验证用的是旧数据
        if ((-not $CheckOnly) -and (-not $script:SimMode) -and $script:LocalDirty) {
            W-Info '设置已改动，重新采集实际状态…'
            Start-Sleep -Milliseconds 700
            $state = Get-RescueState
        }
        Step-Routes  -State $state
        Step-Verify  -State $state
        Step-PortalHint -State $state
        Show-Verdict -State $state
        Save-RescueLog -State $state
        Write-Host ''
        Write-Host '完成。可以重复运行本工具。' -ForegroundColor Cyan
    } finally {
        # A01: 无论中间怎么退出（异常/提前 return），锁都必须还回去，
        # 否则别的入口会被永久挡在门外 —— 那比不修更糟。
        Exit-RescueMutex
    }
}

# ============================ 模拟数据集（Mock 测试用，绝不碰真实系统） ============================
function Get-SimData {
    param([string]$Name)
    $phys = @(
        [pscustomobject]@{ Name='以太网'; InterfaceDescription='Realtek Gaming 2.5GbE Family Controller'; Status='Up'; ifIndex=14; MacAddress='AA:BB:CC:00:00:01' },
        [pscustomobject]@{ Name='WLAN'; InterfaceDescription='MediaTek Wi-Fi 6E MT7922 160MHz Wireless LAN Card'; Status='Up'; ifIndex=6; MacAddress='AA:BB:CC:00:00:02' }
    )
    $dnsGood = @(
        [pscustomobject]@{ InterfaceAlias='以太网'; InterfaceIndex=14; Servers=@('114.114.114.114','<LAN_DNS>') },
        [pscustomobject]@{ InterfaceAlias='WLAN'; InterfaceIndex=6; Servers=@('114.114.114.114') }
    )
    $dnsBad = @(
        [pscustomobject]@{ InterfaceAlias='以太网'; InterfaceIndex=14; Servers=@('198.18.0.2') },
        [pscustomobject]@{ InterfaceAlias='WLAN'; InterfaceIndex=6; Servers=@('198.18.0.2') }
    )
    $routesGood = @(
        [pscustomobject]@{ InterfaceAlias='以太网'; ifIndex=14; NextHop='<CAMPUS_GATEWAY>'; RouteMetric=0; RouteStore='ActiveStore' },
        [pscustomobject]@{ InterfaceAlias='WLAN'; ifIndex=6; NextHop='172.24.0.1'; RouteMetric=0; RouteStore='ActiveStore' }
    )
    $metaUp   = [pscustomobject]@{ Name='Meta'; InterfaceDescription='Meta Tunnel'; Status='Up'; ifIndex=5; MacAddress='' }
    $metaDown = [pscustomobject]@{ Name='Meta'; InterfaceDescription='Meta Tunnel'; Status='Disabled'; ifIndex=5; MacAddress='' }
    $netOk    = [pscustomobject]@{ Gateway=$true; GatewayIp='<CAMPUS_GATEWAY>'; DnsResolve=$true; DnsIp='104.16.124.96'; Tcp443=$true; Https=$true; HttpsCode='200'; Probe204='204'; CaptiveUrl='' }
    $netDead  = [pscustomobject]@{ Gateway=$true; GatewayIp='<CAMPUS_GATEWAY>'; DnsResolve=$false; DnsIp=''; Tcp443=$false; Https=$false; HttpsCode='000'; Probe204='000'; CaptiveUrl='' }
    $netGwOff = [pscustomobject]@{ Gateway=$false; GatewayIp='<CAMPUS_GATEWAY>'; DnsResolve=$false; DnsIp=''; Tcp443=$false; Https=$false; HttpsCode='000'; Probe204='000'; CaptiveUrl='' }
    $netPortal= [pscustomobject]@{ Gateway=$true; GatewayIp='<CAMPUS_GATEWAY>'; DnsResolve=$true; DnsIp='10.10.10.10'; Tcp443=$false; Https=$false; HttpsCode='000'; Probe204='302'; CaptiveUrl='http://<CAMPUS_PORTAL>/portal/login' }
    $proxyOn  = [pscustomobject]@{ Enable=1; Server='http://127.0.0.1:7897' }
    $proxyOff = [pscustomobject]@{ Enable=0; Server='http://127.0.0.1:7897' }

    $r = switch ($Name) {
        'healthy' {
            [pscustomobject]@{ IsAdmin=$true; Adapters=$phys; Dns=$dnsGood; Routes=$routesGood; SysProxy=$proxyOff; WinHttp='Direct access (no proxy server).'; Procs=@(); Net=$netOk }
        }
        'meta-residue' {
            # 用户实测的形态：Meta Up + DNS 198.18.0.2 + 204=000 + HTTPS 失败
            [pscustomobject]@{ IsAdmin=$true; Adapters=($phys + $metaUp); Dns=$dnsBad; Routes=$routesGood; SysProxy=$proxyOff; WinHttp='Direct access (no proxy server).'; Procs=@([pscustomobject]@{Name='verge-mihomo';Id=1}); Net=$netDead }
        }
        'dns-poison' {
            # Meta 已禁用，但网卡 DNS 仍指向 fake-ip
            [pscustomobject]@{ IsAdmin=$true; Adapters=($phys + $metaDown); Dns=$dnsBad; Routes=$routesGood; SysProxy=$proxyOff; WinHttp='Direct access (no proxy server).'; Procs=@(); Net=$netDead }
        }
        'portal' {
            [pscustomobject]@{ IsAdmin=$true; Adapters=$phys; Dns=$dnsGood; Routes=$routesGood; SysProxy=$proxyOff; WinHttp='Direct access (no proxy server).'; Procs=@(); Net=$netPortal }
        }
        'offline' {
            [pscustomobject]@{ IsAdmin=$true; Adapters=@([pscustomobject]@{Name='以太网';InterfaceDescription='Realtek Gaming 2.5GbE Family Controller';Status='Disconnected';ifIndex=14}); Dns=@(); Routes=@(); SysProxy=$proxyOff; WinHttp='Direct access (no proxy server).'; Procs=@(); Net=$netGwOff }
        }
        'proxy-stuck' {
            # 内核已死但系统代理仍指向 7897
            [pscustomobject]@{ IsAdmin=$true; Adapters=($phys + $metaDown); Dns=$dnsGood; Routes=$routesGood; SysProxy=$proxyOn; WinHttp='Proxy Server(s) : http://127.0.0.1:7897'; Procs=@(); Net=$netDead }
        }
        'no-admin' {
            # 需要管理员但没提权
            [pscustomobject]@{ IsAdmin=$false; Adapters=($phys + $metaUp); Dns=$dnsBad; Routes=$routesGood; SysProxy=$proxyOff; WinHttp='Direct access (no proxy server).'; Procs=@(); Net=$netDead }
        }
        'static-dns' {
            # 用户自己的静态 DNS（1.1.1.1）—— 绝不能被覆盖
            [pscustomobject]@{ IsAdmin=$true; Adapters=$phys; Dns=@(
                    [pscustomobject]@{ InterfaceAlias='以太网'; InterfaceIndex=14; Servers=@('1.1.1.1','8.8.8.8') }
                ); Routes=$routesGood; SysProxy=$proxyOff; WinHttp='Direct access (no proxy server).'; Procs=@(); Net=$netOk }
        }
        'watch-on' {
            [pscustomobject]@{ IsAdmin=$true; Adapters=$phys; Dns=$dnsGood; Routes=$routesGood; SysProxy=$proxyOff; WinHttp='Direct access (no proxy server).'; Procs=@(); Net=$netOk }
        }
        default { $null }
    }
    if ($r) {
        if ($null -eq $r.PSObject.Properties['WatchOn']) {
            $r | Add-Member -NotePropertyName WatchOn -NotePropertyValue $false -Force
        }
        if ($Name -eq 'watch-on') { $r.WatchOn = $true }
    }
    return $r
}

function Show-SimList {
    Write-Host '可用模拟场景（都不碰真实系统）：' -ForegroundColor Cyan
    @(
        @('healthy',       '完全正常：网关通、DNS 正常、HTTPS 200、无 Meta 网卡'),
        @('meta-residue',  '用户实测形态：Meta Up + DNS 198.18.0.2 + 204=000 + HTTPS 失败'),
        @('dns-poison',    'Meta 已禁用但网卡 DNS 仍指向 198.18.0.2'),
        @('portal',        '校园网重定向：204→302 且拿到真实认证页 URL'),
        @('offline',       '物理网卡断开、无默认路由、无 DNS'),
        @('proxy-stuck',   '内核已死但系统代理仍指向 7897'),
        @('no-admin',      '需要管理员的操作因未提权被跳过'),
        @('static-dns',    '用户自己的静态 DNS 1.1.1.1 —— 验证不会被覆盖'),
        @('watch-on',      '守夜开启状态下启动（应提示先关闭）')
    ) | ForEach-Object { Write-Host ("  {0,-14} {1}" -f $_[0], $_[1]) -ForegroundColor Gray }
}

# ============================ 入口 ============================
if ($ListSim) { Show-SimList; return }
if ($env:RESCUE_FUNCS_ONLY -eq '1') { return }   # 供测试脚本只加载函数
Invoke-Rescue
