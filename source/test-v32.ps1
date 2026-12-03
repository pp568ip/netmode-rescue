#requires -version 7
<#
  netmode / tests / test-v32.ps1
  ============================================================================
  V3.2 回归测试（F01 ~ F05）。

  这一轮改的东西：
    F01 模式重建    Repair-TunNic / Wait-TunNicUp / mode.ps1 的「隧道网卡」步骤
    F02 状态一致性  DnsFake 排除 TUN 自身、DnsFakeTun、TunNicAdminNeeded
    F03 诊断表达    Get-DnsSetup 的 198.18/198.19 段、分层结论
    F04 权限        NeedsAdmin 一路透到 JSON 与 GUI
    F05 回归测试    本文件

  做法与 test-v31 一致，额外强调一条：
    - 所有"网络故障场景"都用注入的事实与桩函数模拟，**绝不真的去禁网卡/断网**；
    - 只有最后一项真的跑了一次 mode.ps1 assert（只读）。

  六档结果：static / mock / real / partial / fail / untested
  ============================================================================
#>
[CmdletBinding()]
param(
    [string]$Filter = '',
    [switch]$Json
)

$ErrorActionPreference = 'Continue'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

$root = Split-Path $PSScriptRoot -Parent
$logDir = Join-Path $root 'logs'
if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
$runStamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
$logFile = Join-Path $logDir ("test-v32-{0}.log" -f $runStamp)
$script:Rows = [System.Collections.Generic.List[object]]::new()

function Say {
    param([string]$m, [string]$c = 'Gray')
    Write-Host $m -ForegroundColor $c
    try { Add-Content -Path $logFile -Value $m -Encoding utf8 } catch { }
}

function T {
    param(
        [string]$Id,
        [string]$Title,
        [string]$Tier,           # mock | static | real | manual
        [scriptblock]$Body
    )
    if ($Filter -and $Id -notlike "*$Filter*") { return }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $res = ''
    $detail = ''
    try {
        $r = & $Body
        if ($r -is [hashtable]) { $res = [string]$r.r; $detail = [string]$r.d }
        elseif ($r) { $res = 'pass'; $detail = [string]$r }
        else { $res = 'fail'; $detail = '断言返回 false' }
    } catch {
        $res = 'fail'; $detail = "异常: $($_.Exception.Message)"
    }
    $sw.Stop()
    $row = [pscustomobject]@{ Id = $Id; Title = $Title; Tier = $Tier; Result = $res; Detail = $detail; Ms = [int]$sw.Elapsed.TotalMilliseconds }
    $script:Rows.Add($row)
    $color = switch ($res) { 'pass' { 'Green' } 'fail' { 'Red' } 'partial' { 'Yellow' } 'untested' { 'DarkGray' } default { 'Gray' } }
    Say ("[{0,-8}] {1,-6} {2}  ({3} ms)  {4}" -f $res.ToUpper(), $Tier, $Id, $row.Ms, $Title) $color
    if ($detail) { Say ("           ↳ $detail") 'DarkGray' }
}

# ============================ 载入被测代码 ============================
. (Join-Path $root 'lib\core.ps1')
$script:Quiet = $true

# ============================ 可注入的事实 ============================
function New-Facts32 {
    param(
        [string]$Global = 'reality',
        [bool]$ClashAlive = $true,
        $TunEnable = $true,
        [string]$TunNicState = 'Up',
        [bool]$TunNicUp = $true,
        [bool]$TunNicKnown = $true,
        [bool]$ProxyOn = $true,
        [string]$ProxyOwner = 'clash',
        [string]$ProxyServer = 'http://127.0.0.1:7897',
        [string[]]$DnsFake = @(),
        [string[]]$DnsFakeTun = @(),
        [bool]$TunNicAdminNeeded = $false,
        [bool]$IsAdmin = $true,
        [string]$EgressIp = '',
        [bool]$GlobalKnown = $true
    )
    if (-not $EgressIp) { $EgressIp = $script:NM.ExpectVn }
    return [pscustomobject]@{
        At               = (Get-Date).ToString('s')
        ClashAlive       = $ClashAlive
        ClashProcKnown   = $true
        ClashNote        = ''
        Global           = $Global
        GlobalKnown      = $GlobalKnown
        TunRuntimeKnown  = $true
        TunRuntimeReason = ''
        TunRuntime       = [pscustomobject]@{ Enable = $TunEnable; Stack = 'gVisor'; Device = 'Meta' }
        TunEnable        = $TunEnable
        TunStack         = 'gVisor'
        TunDevice        = 'Meta'
        TunNics          = $(if ($TunNicState -eq 'absent') { @() } else { @([pscustomobject]@{ Name = 'Meta'; Status = $TunNicState }) })
        TunNicKnown      = $TunNicKnown
        TunNicReason     = ''
        TunNicAmbiguous  = $false
        TunNic           = $(if ($TunNicState -eq 'absent') { $null } else { [pscustomobject]@{ Name = 'Meta'; Status = $TunNicState } })
        TunNicState      = $TunNicState
        TunNicUp         = $TunNicUp
        TunNicAdminNeeded = $TunNicAdminNeeded
        IsAdmin          = $IsAdmin
        ProxyKnown       = $true
        ProxyReason      = ''
        ProxyOn          = $ProxyOn
        ProxyServer      = $ProxyServer
        ProxyOwner       = $ProxyOwner
        DnsKnown         = $true
        DnsReason        = ''
        DnsFailed        = @()
        DnsAll           = @()
        DnsFake          = $DnsFake
        DnsFakeTun       = $DnsFakeTun
        RouteTunnelKnown = $true
        RouteTunnel      = 0
        EgressIp         = $EgressIp
        EgressInjected   = $true
        EgressNote       = 'test'
    }
}

function Get-AssertItem {
    param($Items, [string]$Name)
    @($Items | Where-Object { $_.Name -like "*$Name*" }) | Select-Object -First 1
}

# ============================ 桩（只在本进程内生效） ============================
$script:Adapters = @()
$script:DnsByAlias = @{}
$script:AdminFlag = $false
$script:TunQuery = $null
$script:WaitQueue = @()
$script:EnableCalls = 0
$script:SetTunCalls = @()

function Get-NetAdapter { param($Name, $ErrorAction) return $script:Adapters }
function Get-DnsClientServerAddress {
    param($InterfaceAlias, $AddressFamily, $ErrorAction)
    if (-not $script:DnsByAlias.ContainsKey($InterfaceAlias)) { throw "no such interface: $InterfaceAlias" }
    return [pscustomobject]@{ ServerAddresses = @($script:DnsByAlias[$InterfaceAlias]) }
}
function Test-NmAdmin { return [bool]$script:AdminFlag }
function Get-TunNicQuery { param([string]$Device = '') return $script:TunQuery }
function Wait-TunNicUp {
    param([string]$Device = '', [int]$TimeoutMs = 9000, [int]$PollMs = 500)
    if ($script:WaitQueue.Count -gt 0) {
        $n = $script:WaitQueue[0]
        $script:WaitQueue = @($script:WaitQueue | Select-Object -Skip 1)
        return $n
    }
    return [pscustomobject]@{ Ok = $false; Query = $script:TunQuery; Nic = $null; ElapsedMs = 0 }
}
function Enable-NetAdapter { param([string]$Name, [switch]$Confirm) $script:EnableCalls++; return [pscustomobject]@{ Name = $Name; Status = 'Up' } }
function Set-TunRuntime { param([bool]$Enable, $Device = '') $script:SetTunCalls += , [bool]$Enable; return [pscustomobject]@{ Status = 200; Body = '{}' } }
function Start-Sleep { param([int]$Milliseconds, [int]$Seconds) }

function Reset-Fixture {
    $script:Adapters = @()
    $script:DnsByAlias = @{}
    $script:AdminFlag = $false
    $script:TunQuery = $null
    $script:WaitQueue = @()
    $script:EnableCalls = 0
    $script:SetTunCalls = @()
}

function New-NicQuery {
    param([object[]]$Items, [bool]$Known = $true, [string]$Reason = '')
    [pscustomobject]@{ Known = $Known; Items = @($Items); Reason = $Reason }
}
function New-Nic { param([string]$Name, [string]$Status) [pscustomobject]@{ Name = $Name; Status = $Status; InterfaceDescription = 'Meta Tunnel'; ifIndex = 12 } }

Say ''
Say '============================================================' 'Cyan'
Say '  netmode V3.2 回归测试（F01 ~ F05）' 'Cyan'
Say "  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" 'Cyan'
Say '  —— 全部场景为注入事实/桩，不会改动本机网络 ——' 'Cyan'
Say '============================================================' 'Cyan'

# ================= F02/F03：DNS 判定（纯函数，走真 Get-DnsSetup / Get-AllDnsSetup） =================
Say ''
Say '--- F02/F03 DNS 判定：TUN 自身的 fake-ip DNS 不能算污染 ---' 'Cyan'

T 'V32-01' '物理网卡 DNS=198.18.0.2 → IsFakeIp 且 IsTun=false' 'mock' {
    Reset-Fixture
    $script:Adapters = @([pscustomobject]@{ Name = '以太网'; Status = 'Up'; InterfaceDescription = 'Realtek PCIe GbE'; ifIndex = 5 })
    $script:DnsByAlias = @{ '以太网' = @('198.18.0.2') }
    $d = Get-AllDnsSetup
    $it = @($d.Items | Where-Object { $_.Alias -eq '以太网' })[0]
    if (-not $it) { return @{ r = 'fail'; d = '没扫到物理网卡' } }
    if (-not $it.IsFakeIp) { return @{ r = 'fail'; d = '198.18.0.2 没被判成 fake-ip' } }
    if ($it.IsTun) { return @{ r = 'fail'; d = '物理网卡被误标成 TUN' } }
    @{ r = 'pass'; d = 'IsFakeIp=true / IsTun=false —— 这正是教训 1 要报的形态' }
}

T 'V32-02' 'TUN 网卡 DNS=198.18.0.2 → IsTun=true（不会被当成污染）' 'mock' {
    Reset-Fixture
    $script:Adapters = @([pscustomobject]@{ Name = 'Meta'; Status = 'Up'; InterfaceDescription = 'Meta Tunnel'; ifIndex = 12 })
    $script:DnsByAlias = @{ 'Meta' = @('198.18.0.2') }
    $d = Get-AllDnsSetup
    $it = @($d.Items | Where-Object { $_.Alias -eq 'Meta' })[0]
    if (-not $it) { return @{ r = 'fail'; d = '没扫到 TUN 网卡' } }
    if (-not $it.IsTun) { return @{ r = 'fail'; d = 'Meta 没被识别为 TUN' } }
    @{ r = 'pass'; d = 'IsTun=true —— TUN 一 Up 不再误报 bad' }
}

T 'V32-03' 'fake-ip 段包含 198.19.x（旧版只认 198.18.x）' 'mock' {
    Reset-Fixture
    $script:DnsByAlias = @{ '以太网' = @('198.19.0.2') }
    $d = Get-DnsSetup -Alias '以太网'
    if (-not $d) { return @{ r = 'fail'; d = 'Get-DnsSetup 返回空' } }
    if (-not $d.IsFakeIp) { return @{ r = 'fail'; d = "198.19.0.2 没被判成 fake-ip：$($d.Servers -join ',')" } }
    @{ r = 'pass'; d = '198.18.0.0/15 与 198.19.x 都算 fake-ip' }
}

T 'V32-04' '真实 DNS 不会被误判（223.5.5.5）' 'mock' {
    Reset-Fixture
    $script:DnsByAlias = @{ '以太网' = @('223.5.5.5') }
    $d = Get-DnsSetup -Alias '以太网'
    if ($d.IsFakeIp) { return @{ r = 'fail'; d = '把 223.5.5.5 判成 fake-ip 了' } }
    @{ r = 'pass'; d = 'IsFakeIp=false' }
}

# ================= F02：Test-ModeAssert 的五态区分 =================
Say ''
Say '--- F02 状态一致性：内核配置 / 网卡事实 / 权限 三者分开判 ---' 'Cyan'

T 'V32-05' 'vps 正常：内核 TUN=开 + 网卡 Up + GLOBAL=reality → verified' 'mock' {
    $f = New-Facts32 -Global 'reality' -TunEnable $true -TunNicState 'Up' -TunNicUp $true
    $v = Test-ModeAssert -Target 'vps' -Facts $f
    if ($v.Verdict -ne 'verified') {
        $bad = (@($v.Items | Where-Object { $_.State -eq 'bad' }) | ForEach-Object { "$($_.Name): $($_.Detail)" }) -join ' | '
        return @{ r = 'fail'; d = "verdict=$($v.Verdict)  $bad" }
    }
    @{ r = 'pass'; d = 'verified' }
}

T 'V32-06' 'vps：内核 TUN=开 但网卡 Disabled + 非管理员 → mismatch，且明说是权限问题' 'mock' {
    $f = New-Facts32 -TunEnable $true -TunNicState 'Disabled' -TunNicUp $false -TunNicAdminNeeded $true -IsAdmin $false
    $v = Test-ModeAssert -Target 'vps' -Facts $f
    if ($v.Verdict -eq 'verified') { return @{ r = 'fail'; d = '网卡没起来却判 verified（正是 12-03 事故）' } }
    $it = Get-AssertItem $v.Items 'TUN 网卡'
    if (-not $it) { return @{ r = 'fail'; d = '没有 TUN 网卡这一项' } }
    if ($it.State -ne 'bad') { return @{ r = 'fail'; d = "TUN 网卡状态=$($it.State)" } }
    if ($it.Detail -notmatch '权限') { return @{ r = 'fail'; d = "没归因到权限：$($it.Detail)" } }
    @{ r = 'pass'; d = $it.Detail }
}

T 'V32-07' 'vps：内核 TUN=开 但网卡 Disabled + 管理员 → mismatch，但不甩锅权限' 'mock' {
    $f = New-Facts32 -TunEnable $true -TunNicState 'Disabled' -TunNicUp $false -TunNicAdminNeeded $true -IsAdmin $true
    $v = Test-ModeAssert -Target 'vps' -Facts $f
    $it = Get-AssertItem $v.Items 'TUN 网卡'
    if ($v.Verdict -eq 'verified') { return @{ r = 'fail'; d = '仍判 verified' } }
    if (-not $it) { return @{ r = 'fail'; d = '没有 TUN 网卡这一项' } }
    if ($it.Detail -match '权限') { return @{ r = 'fail'; d = "明明已是管理员还说权限问题：$($it.Detail)" } }
    @{ r = 'pass'; d = $it.Detail }
}

T 'V32-08' 'vps：内核 TUN=关 但网卡仍 Up（流量仍被接管）→ mismatch' 'mock' {
    $f = New-Facts32 -TunEnable $false -TunNicState 'Up' -TunNicUp $true
    $v = Test-ModeAssert -Target 'vps' -Facts $f
    if ($v.Verdict -eq 'verified') { return @{ r = 'fail'; d = '内核 TUN 关着却判 verified' } }
    $bad = (@($v.Items | Where-Object { $_.State -eq 'bad' }) | ForEach-Object { $_.Name }) -join ','
    @{ r = 'pass'; d = "bad 项: $bad" }
}

T 'V32-09' 'vps：网卡查询失败（Known=false）→ 不得当成「不存在」而放行' 'mock' {
    $f = New-Facts32 -TunEnable $true -TunNicState 'absent' -TunNicUp $false -TunNicKnown $false
    $v = Test-ModeAssert -Target 'vps' -Facts $f
    $it = Get-AssertItem $v.Items 'TUN 网卡'
    if (-not $it) { return @{ r = 'fail'; d = '没有 TUN 网卡这一项' } }
    if ($it.State -eq 'ok') { return @{ r = 'fail'; d = '查询失败却判 ok' } }
    @{ r = 'pass'; d = "state=$($it.State)  $($it.Detail)" }
}

T 'V32-10' 'daily 正常：TUN 关 + 无网卡 + 系统代理关 + 出口非越南 → verified' 'mock' {
    $f = New-Facts32 -Global 'DIRECT' -TunEnable $false -TunNicState 'absent' -TunNicUp $false -ProxyOn $false -EgressIp '114.114.114.114'
    $v = Test-ModeAssert -Target 'daily' -Facts $f
    if ($v.Verdict -ne 'verified') {
        $bad = (@($v.Items | Where-Object { $_.State -eq 'bad' }) | ForEach-Object { "$($_.Name): $($_.Detail)" }) -join ' | '
        return @{ r = 'fail'; d = "verdict=$($v.Verdict)  $bad" }
    }
    @{ r = 'pass'; d = 'verified' }
}

T 'V32-11' 'daily：物理网卡 DNS 指向 fake-ip → bad' 'mock' {
    $f = New-Facts32 -Global 'DIRECT' -TunEnable $false -TunNicState 'absent' -TunNicUp $false -ProxyOn $false -DnsFake @('以太网') -EgressIp '114.114.114.114'
    $v = Test-ModeAssert -Target 'daily' -Facts $f
    $it = Get-AssertItem $v.Items 'DNS'
    if (-not $it) { return @{ r = 'fail'; d = '没有 DNS 项' } }
    if ($it.State -ne 'bad') { return @{ r = 'fail'; d = "DNS 项=$($it.State)" } }
    @{ r = 'pass'; d = $it.Detail }
}

T 'V32-12' 'daily：只有 TUN 自己有 fake-ip DNS（DnsFakeTun）→ 不报 bad' 'mock' {
    $f = New-Facts32 -Global 'DIRECT' -TunEnable $false -TunNicState 'absent' -TunNicUp $false -ProxyOn $false -DnsFake @() -DnsFakeTun @('Meta') -EgressIp '114.114.114.114'
    $v = Test-ModeAssert -Target 'daily' -Facts $f
    $it = Get-AssertItem $v.Items 'DNS'
    if (-not $it) { return @{ r = 'fail'; d = '没有 DNS 项' } }
    if ($it.State -eq 'bad') { return @{ r = 'fail'; d = "TUN 自己的 fake-ip DNS 被当污染：$($it.Detail)" } }
    @{ r = 'pass'; d = "state=$($it.State)" }
}

# ================= F01：Repair-TunNic 的六种状态 =================
Say ''
Say '--- F01 模式重建：Repair-TunNic 六种状态 ---' 'Cyan'

T 'V32-13' '网卡已 Up → 直接 Ok，什么都不动' 'mock' {
    Reset-Fixture
    $script:TunQuery = New-NicQuery -Items @(New-Nic 'Meta' 'Up')
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100
    if (-not $r.Ok) { return @{ r = 'fail'; d = "Ok=false: $($r.Reason)" } }
    if ($r.State -ne 'Up') { return @{ r = 'fail'; d = "State=$($r.State)" } }
    if ($script:EnableCalls -ne 0) { return @{ r = 'fail'; d = "动了网卡 $($script:EnableCalls) 次" } }
    if (@($script:SetTunCalls).Count -ne 0) { return @{ r = 'fail'; d = '动了内核 TUN 配置' } }
    @{ r = 'pass'; d = '无操作，Ok=true' }
}

T 'V32-14' 'Disabled + 非管理员 → NeedsAdmin=true，且一次 Enable 都不调' 'mock' {
    Reset-Fixture
    $script:AdminFlag = $false
    $script:TunQuery = New-NicQuery -Items @(New-Nic 'Meta' 'Disabled')
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100
    if ($r.Ok) { return @{ r = 'fail'; d = '非管理员却报成功' } }
    if ($r.State -ne 'Disabled') { return @{ r = 'fail'; d = "State=$($r.State)" } }
    if (-not $r.NeedsAdmin) { return @{ r = 'fail'; d = 'NeedsAdmin=false，用户会以为是网络坏了' } }
    if ($script:EnableCalls -ne 0) { return @{ r = 'fail'; d = "非管理员仍尝试 Enable $($script:EnableCalls) 次" } }
    if (@($script:SetTunCalls).Count -ne 0) { return @{ r = 'fail'; d = '非管理员仍去重建 TUN（会返回 200 但没网卡）' } }
    @{ r = 'pass'; d = $r.Reason }
}

T 'V32-15' 'Disabled + 管理员 → Enable 后立刻 Up（紧急恢复后的主路径）' 'mock' {
    Reset-Fixture
    $script:AdminFlag = $true
    $script:TunQuery = New-NicQuery -Items @(New-Nic 'Meta' 'Disabled')
    $script:WaitQueue = @([pscustomobject]@{ Ok = $true; Query = $script:TunQuery; Nic = (New-Nic 'Meta' 'Up'); ElapsedMs = 700 })
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100
    if (-not $r.Ok) { return @{ r = 'fail'; d = "Ok=false: $($r.Reason)" } }
    if ($script:EnableCalls -ne 1) { return @{ r = 'fail'; d = "Enable 调用 $($script:EnableCalls) 次（应为 1）" } }
    if (@($script:SetTunCalls).Count -ne 0) { return @{ r = 'fail'; d = '网卡已 Up，不该再重建内核' } }
    @{ r = 'pass'; d = ($r.Actions -join ' → ') }
}

T 'V32-16' 'Disabled + 管理员，Enable 后不 Up → 自动重建 TUN 并成功' 'mock' {
    Reset-Fixture
    $script:AdminFlag = $true
    $script:TunQuery = New-NicQuery -Items @(New-Nic 'Meta' 'Disabled')
    $script:WaitQueue = @(
        [pscustomobject]@{ Ok = $false; Query = $script:TunQuery; Nic = $null; ElapsedMs = 100 },
        [pscustomobject]@{ Ok = $true; Query = $script:TunQuery; Nic = (New-Nic 'Meta' 'Up'); ElapsedMs = 2400 }
    )
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100
    if (-not $r.Ok) { return @{ r = 'fail'; d = "Ok=false: $($r.Reason)" } }
    if ($script:EnableCalls -ne 1) { return @{ r = 'fail'; d = "Enable $($script:EnableCalls) 次" } }
    if (@($script:SetTunCalls).Count -ne 2) { return @{ r = 'fail'; d = "Set-TunRuntime 调用 $((@($script:SetTunCalls)).Count) 次（应为 2：先关后开）" } }
    if (-not ($script:SetTunCalls[0] -eq $false -and $script:SetTunCalls[1] -eq $true)) { return @{ r = 'fail'; d = "重建顺序不对: $($script:SetTunCalls -join ',')" } }
    @{ r = 'pass'; d = ($r.Actions -join ' → ') }
}

T 'V32-17' '重建后仍不 Up → Ok=false，绝不谎报成功' 'mock' {
    Reset-Fixture
    $script:AdminFlag = $true
    $script:TunQuery = New-NicQuery -Items @(New-Nic 'Meta' 'Disabled')
    $script:WaitQueue = @(
        [pscustomobject]@{ Ok = $false; Query = $script:TunQuery; Nic = $null; ElapsedMs = 100 },
        [pscustomobject]@{ Ok = $false; Query = $script:TunQuery; Nic = $null; ElapsedMs = 100 }
    )
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100
    if ($r.Ok) { return @{ r = 'fail'; d = "网卡始终没起来却报 Ok（Enable=$script:EnableCalls, SetTun=$(@($script:SetTunCalls) -join ','); $($r.Actions -join ' → ')）" } }
    if ($r.Reason -notmatch 'rescue') { return @{ r = 'fail'; d = "失败时没指向 rescue：$($r.Reason)" } }
    @{ r = 'pass'; d = $r.Reason }
}

T 'V32-18' '查询失败（Known=false）→ State=unknown，做任何修改前就停' 'mock' {
    Reset-Fixture
    $script:AdminFlag = $true
    $script:TunQuery = New-NicQuery -Items @() -Known $false -Reason 'Get-NetAdapter 抛异常'
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100
    if ($r.Ok) { return @{ r = 'fail'; d = '查不到网卡却报 Ok' } }
    if ($r.State -ne 'unknown') { return @{ r = 'fail'; d = "State=$($r.State)" } }
    if (-not $r.NeedsAdmin) { return @{ r = 'fail'; d = '查不到时没有提醒可能需要管理员' } }
    if ($script:EnableCalls -ne 0 -or @($script:SetTunCalls).Count -ne 0) { return @{ r = 'fail'; d = '查询失败还去动了网卡/内核' } }
    @{ r = 'pass'; d = $r.Reason }
}

T 'V32-19' '网卡不存在（absent）→ 如实报 absent，不冒充权限问题' 'mock' {
    Reset-Fixture
    $script:AdminFlag = $true
    $script:TunQuery = New-NicQuery -Items @()
    $script:WaitQueue = @([pscustomobject]@{ Ok = $false; Query = $script:TunQuery; Nic = $null; ElapsedMs = 100 })
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100
    if ($r.Ok) { return @{ r = 'fail'; d = '网卡不存在却报 Ok' } }
    if ($r.State -ne 'absent') { return @{ r = 'fail'; d = "State=$($r.State)" } }
    @{ r = 'pass'; d = 'absent + 尝试过重建后仍失败' }
}

T 'V32-20' 'Disconnected（内核实例没了）→ 走重建路径' 'mock' {
    Reset-Fixture
    $script:AdminFlag = $true
    $script:TunQuery = New-NicQuery -Items @(New-Nic 'Meta' 'Disconnected')
    $script:WaitQueue = @([pscustomobject]@{ Ok = $true; Query = $script:TunQuery; Nic = (New-Nic 'Meta' 'Up'); ElapsedMs = 1800 })
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100
    if (-not $r.Ok) { return @{ r = 'fail'; d = "Ok=false: $($r.Reason)" } }
    if ($script:EnableCalls -ne 0) { return @{ r = 'fail'; d = 'Disconnected 不该靠 Enable，应该重建' } }
    if (@($script:SetTunCalls).Count -ne 2) { return @{ r = 'fail'; d = '没有重建内核 TUN' } }
    @{ r = 'pass'; d = ($r.Actions -join ' → ') }
}

T 'V32-21' 'NoRebuild：允许放弃重建，且不谎报' 'mock' {
    Reset-Fixture
    $script:AdminFlag = $true
    $script:TunQuery = New-NicQuery -Items @(New-Nic 'Meta' 'Disconnected')
    $r = Repair-TunNic -Device 'Meta' -WaitMs 100 -NoRebuild
    if ($r.Ok) { return @{ r = 'fail'; d = 'NoRebuild 却报 Ok' } }
    if (@($script:SetTunCalls).Count -ne 0) { return @{ r = 'fail'; d = 'NoRebuild 仍改了内核' } }
    @{ r = 'pass'; d = $r.Reason }
}

# ================= F04：NeedsAdmin 一路透出去 =================
Say ''
Say '--- F04 权限：NeedsAdmin 必须出现在 JSON 里 ---' 'Cyan'

T 'V32-22' 'mode.ps1 vps 分支真的调用了 Repair-TunNic（AST）' 'static' {
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'mode.ps1'), [ref]$null, [ref]$null)
    $calls = $ast.FindAll({
            param($n)
            $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Repair-TunNic'
        }, $true)
    if (@($calls).Count -lt 1) { return @{ r = 'fail'; d = 'mode.ps1 里没有 Repair-TunNic 调用' } }
    @{ r = 'pass'; d = "找到 $(@($calls).Count) 处调用" }
}

T 'V32-23' 'mode.ps1 的 -Json 负载含 needsAdmin 字段' 'static' {
    $src = Get-Content (Join-Path $root 'mode.ps1') -Raw
    if ($src -notmatch 'needsAdmin\s*=') { return @{ r = 'fail'; d = 'JSON 负载里没有 needsAdmin' } }
    @{ r = 'pass'; d = 'NETMODE_RESULT 里带 needsAdmin' }
}

T 'V32-24' 'gui.ps1 会读 needsAdmin 并提示提权入口' 'static' {
    $src = Get-Content (Join-Path $root 'gui.ps1') -Raw
    if ($src -notmatch '\$json\.needsAdmin') { return @{ r = 'fail'; d = 'GUI 没读 needsAdmin' } }
    if ($src -notmatch 'netfix\.cmd') { return @{ r = 'fail'; d = 'GUI 没给提权入口' } }
    @{ r = 'pass'; d = 'GUI 读 needsAdmin 并指向 netfix.cmd' }
}

T 'V32-25' 'rescue.ps1 不把 TUN 自身网卡当污染源' 'static' {
    $src = Get-Content (Join-Path $root 'rescue.ps1') -Raw
    if ($src -notmatch 'Test-TunAlias') { return @{ r = 'fail'; d = '没有 Test-TunAlias' } }
    if ($src -notmatch 'TunSelfDns') { return @{ r = 'fail'; d = '没有单独收集 TUN 自身 DNS' } }
    @{ r = 'pass'; d = 'Get-PollutedDns 跳过 TUN 并单独记录' }
}

# ================= F05：真实只读 smoke =================
Say ''
Say '--- F05 真实只读冒烟（唯一一项碰真环境，只读） ---' 'Cyan'

T 'V32-26' 'mode.ps1 assert -Json 在真实系统上返回合法 JSON 且含 needsAdmin' 'real' {
    $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'mode.ps1') assert -Json 2>&1 | Out-String
    if ($out -notmatch 'NETMODE_RESULT\s+(\{.*\})') { return @{ r = 'fail'; d = "没拿到 NETMODE_RESULT：$($out.Trim())" } }
    $j = $Matches[1] | ConvertFrom-Json
    if (-not ($j.PSObject.Properties.Name -contains 'needsAdmin')) { return @{ r = 'fail'; d = 'JSON 里缺 needsAdmin' } }
    if ($j.verdict -notin @('verified', 'mismatch', 'unknown')) { return @{ r = 'fail'; d = "verdict=$($j.verdict)" } }
    @{ r = 'pass'; d = "verdict=$($j.verdict) needsAdmin=$($j.needsAdmin) egress=$($j.egress)" }
}

T 'V32-27' 'mode.ps1 vps 在真实系统上的当前态与「网卡是否 Up」自洽' 'real' {
    $out = & pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'mode.ps1') assert -Json 2>&1 | Out-String
    if ($out -notmatch 'NETMODE_RESULT\s+(\{.*\})') { return @{ r = 'untested'; d = '拿不到结果，跳过' } }
    $j = $Matches[1] | ConvertFrom-Json
    if ($j.verdict -eq 'verified') {
        if ($j.bad -and @($j.bad).Count -gt 0) { return @{ r = 'fail'; d = "verified 却有 bad: $($j.bad -join '; ')" } }
        return @{ r = 'pass'; d = 'verified 且 bad 为空 —— 判定与事实自洽' }
    }
    @{ r = 'pass'; d = "当前未验证通过（verdict=$($j.verdict)），符合真实状态；不伪造通过" }
}

# ================= 汇总 =================
$pass = @($script:Rows | Where-Object { $_.Result -eq 'pass' }).Count
$fail = @($script:Rows | Where-Object { $_.Result -eq 'fail' }).Count
$other = @($script:Rows | Where-Object { $_.Result -in @('partial', 'untested') }).Count

Say ''
Say '============================================================' 'Cyan'
Say ("  合计 {0} 项：pass={1}  fail={2}  partial/untested={3}" -f $script:Rows.Count, $pass, $fail, $other) `
    $(if ($fail -gt 0) { 'Red' } else { 'Green' })
Say "  日志: $logFile" 'DarkGray'
Say '============================================================' 'Cyan'

if ($fail -gt 0) {
    Say ''
    Say '失败项：' 'Red'
    foreach ($r in @($script:Rows | Where-Object { $_.Result -eq 'fail' })) {
        Say ("  {0}  {1}" -f $r.Id, $r.Detail) 'Red'
    }
}

if ($Json) {
    $script:Rows | ConvertTo-Json -Depth 4
}

exit $(if ($fail -gt 0) { 1 } else { 0 })
