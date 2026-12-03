#requires -version 7
<#
  netmode / lib / elevate.ps1  --  ELEVATED ACTIONS ONLY
  ------------------------------------------------------------
  HARD RULE (learned the hard way): this file must stay PURE ASCII.
  Writing non-ASCII text here and launching it with Start-Process -Verb RunAs
  makes the whole script silently do nothing (exit code 1, no log).
  So: English comments, English output, interface handled by -IfIndex only
  (never by the localized alias name).

  Called by repair.ps1 as:
    Start-Process pwsh -Verb RunAs -ArgumentList '-NoProfile','-File',this,
        '-Task',<task>,'-IfIndex',<n>,'-RunId',<unique>,'-LogDir',<dir>

  V3.1 (B03): every run gets a caller-supplied -RunId, so the caller can read
  back exactly the log of THIS run instead of searching for "the newest log".
  A run that had any failed target prints RESULT: FAIL <reasons> and exits 1.
  Never print OK after a swallowed error.

  V3.1 (B02): reset-nic-dns refuses to run without an explicit target index
  (no more "reset every physical adapter" fallback) and only touches adapters
  whose DNS origin is DHCP.

  Every task ends with exactly one RESULT: line.
#>

param(
    [Parameter(Mandatory = $true)][string]$Task,
    [int]$IfIndex = 0,
    [int]$IfIndex2 = 0,
    [string]$RunId = '',
    [string]$LogDir = ''
)

$ErrorActionPreference = 'Stop'

$script:Issues = New-Object System.Collections.ArrayList
$script:Notes = New-Object System.Collections.ArrayList
$script:Skipped = New-Object System.Collections.ArrayList

# B03: no hard-coded production path. Default log dir = <project>\logs,
# derived from this file's own location (lib\ -> project root\logs).
if (-not $LogDir) { $LogDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'logs' }
if (-not (Test-Path $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }
$stamp = if ($RunId) { $RunId } else { (Get-Date).ToString('yyyyMMdd-HHmmss-fff') }
$log = Join-Path $LogDir ("elevate-{0}-{1}.log" -f $Task, $stamp)

function L {
    param([string]$m)
    $line = "[{0}] {1}" -f (Get-Date).ToString('HH:mm:ss'), $m
    Write-Host $line
    try { Add-Content -Path $log -Value $line -Encoding utf8 } catch { }
}

function Add-Issue {
    param([string]$m)
    [void]$script:Issues.Add($m)
    L "ISSUE: $m"
}

function Add-Note {
    param([string]$m)
    [void]$script:Notes.Add($m)
    L "NOTE: $m"
}

# C03: "skipped" is its own outcome, not success. When every target was
# skipped we must NOT print RESULT: OK -- that would let the caller believe
# DNS had actually been restored.
function Add-Skip {
    param([string]$m)
    [void]$script:Skipped.Add($m)
    L "SKIP: $m"
}

# Prints the single RESULT line and returns the process exit code.
function Done {
    param([string]$Extra = '')
    $tail = if ($Extra) { " $Extra" } else { '' }
    if ($script:Issues.Count -gt 0) {
        L ("RESULT: FAIL " + ($script:Issues -join '; '))
        return 1
    }
    if ($script:Skipped.Count -gt 0) {
        # All targets skipped = nothing was changed. Neither success nor failure.
        L ("RESULT: SKIP " + ($script:Skipped -join '; '))
        return 0
    }
    L ("RESULT: OK" + $tail)
    return 0
}

L ("task={0} ifindex={1} ifindex2={2} runid={3} elevated={4}" -f $Task, $IfIndex, $IfIndex2, $stamp, [bool]([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator))

try {
    switch ($Task) {

        'fix-service' {
            $name = 'clash_verge_service'
            $svc = Get-Service -Name $name -ErrorAction Stop
            if ($svc.StartType -ne 'Automatic') {
                Set-Service -Name $name -StartupType Automatic
                L 'start type set to Automatic'
            } else { L 'start type already Automatic' }
            if ($svc.Status -ne 'Running') {
                Start-Service -Name $name
                Start-Sleep -Seconds 2
                L 'service start requested'
            } else { L 'service already running' }
            # readback: never claim success from the request alone
            $now = Get-Service -Name $name
            $st = (Get-CimInstance Win32_Service -Filter "Name='$name'").StartMode
            if ($now.Status -ne 'Running') { Add-Issue "service status=$($now.Status) (expected Running)" }
            if ($st -ne 'Auto') { Add-Issue "service startmode=$st (expected Auto)" }
            exit (Done ("status={0} startmode={1}" -f $now.Status, $st))
        }

        'lock-metric' {
            # wired wins: low metric on index 1, high on index 2
            if ($IfIndex -le 0 -or $IfIndex2 -le 0) {
                Add-Issue 'need -IfIndex and -IfIndex2'
                exit (Done)
            }
            foreach ($pair in @(@($IfIndex, 10), @($IfIndex2, 60))) {
                $i = $pair[0]; $want = $pair[1]
                try {
                    Set-NetIPInterface -InterfaceIndex $i -InterfaceMetric $want -ErrorAction Stop
                    $m = (Get-NetIPInterface -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction Stop).InterfaceMetric
                    L "ifindex $i metric=$m (wanted $want)"
                    if ([int]$m -ne [int]$want) { Add-Issue "ifindex $i metric readback $m != $want" }
                } catch { Add-Issue "ifindex $i metric set failed: $($_.Exception.Message)" }
            }
            exit (Done)
        }

        'unlock-metric' {
            $any = $false
            foreach ($i in @($IfIndex, $IfIndex2)) {
                if ($i -le 0) { continue }
                $any = $true
                try {
                    Set-NetIPInterface -InterfaceIndex $i -AutomaticMetric Enabled -ErrorAction Stop
                    $am = (Get-NetIPInterface -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction Stop).AutomaticMetric
                    L "ifindex $i automatic metric=$am"
                    if ($am -ne 'Enabled') { Add-Issue "ifindex $i automatic metric readback=$am" }
                } catch { Add-Issue "ifindex $i unlock failed: $($_.Exception.Message)" }
            }
            if (-not $any) { Add-Issue 'need -IfIndex' }
            exit (Done)
        }

        'reset-nic-dns' {
            # B02: two hard rules.
            #  1) No target index -> REFUSE. Never fall back to "reset every physical
            #     adapter": that silently wipes DNS the user configured by hand.
            #  2) Only reset adapters whose DNS origin is DHCP. If NameServer is set
            #     (static) or neither value exists (unknown), leave it untouched.
            $targets = @($IfIndex, $IfIndex2) | Where-Object { $_ -gt 0 }
            if ($targets.Count -eq 0) {
                Add-Issue 'need -IfIndex (refusing to reset all adapters)'
                exit (Done)
            }
            $flushed = $false
            foreach ($i in $targets) {
                try {
                    $nic = Get-NetAdapter -InterfaceIndex $i -ErrorAction Stop
                } catch {
                    Add-Issue "ifindex $i adapter query failed: $($_.Exception.Message)"
                    continue
                }
                $reg = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\$($nic.InterfaceGuid)"
                $static = ''; $dhcp = ''
                try {
                    $p = Get-ItemProperty -Path $reg -ErrorAction Stop
                    $static = [string]$p.NameServer
                    $dhcp = [string]$p.DhcpNameServer
                } catch {
                    Add-Issue "ifindex $i DNS origin unknown (registry read failed) -> left untouched"
                    continue
                }
                if ($static -and $static.Trim()) {
                    Add-Note "ifindex $i origin=static [$static] -> SKIP (static DNS is never overwritten)"
                    continue
                }
                if (-not $dhcp -or -not $dhcp.Trim()) {
                    Add-Note "ifindex $i origin=unknown (no NameServer, no DhcpNameServer) -> SKIP"
                    continue
                }
                try {
                    Set-DnsClientServerAddress -InterfaceIndex $i -ResetServerAddresses -ErrorAction Stop
                    Start-Sleep -Milliseconds 300
                    $after = (Get-DnsClientServerAddress -InterfaceIndex $i -AddressFamily IPv4 -ErrorAction Stop).ServerAddresses -join ','
                    if (-not $after) {
                        Add-Issue "ifindex $i reset ran but readback is empty"
                    } else {
                        Add-Note "ifindex $i origin=dhcp reset -> [$after]"
                        $flushed = $true
                    }
                } catch {
                    Add-Issue "ifindex $i reset failed: $($_.Exception.Message)"
                }
            }
            if (-not $flushed -and $script:Issues.Count -eq 0) { Add-Note 'nothing eligible (all targets were static or unknown)' }
            if ($flushed) {
                & ipconfig /flushdns | Out-Null
                if ($LASTEXITCODE -ne 0) { Add-Issue "ipconfig /flushdns exit $LASTEXITCODE" }
            }
            exit (Done)
        }

        'set-tz' {
            try {
                Set-TimeZone -Id 'SE Asia Standard Time' -ErrorAction Stop
            } catch { Add-Issue "set-timezone failed: $($_.Exception.Message)" }
            try {
                Set-Service -Name 'tzautoupdate' -StartupType Disabled -ErrorAction Stop
                try { Stop-Service -Name 'tzautoupdate' -Force -ErrorAction SilentlyContinue } catch { }
            } catch { Add-Issue "tzautoupdate disable failed: $($_.Exception.Message)" }
            $tz = (Get-TimeZone).Id
            $tzu = (Get-Service tzautoupdate).StartType
            if ($tz -ne 'SE Asia Standard Time') { Add-Issue "timezone readback=$tz" }
            if ($tzu -ne 'Disabled') { Add-Issue "tzautoupdate starttype=$tzu" }
            exit (Done ("tz={0} tzautoupdate={1}" -f $tz, $tzu))
        }

        'fix-tzupdate' {
            try {
                Set-Service -Name 'tzautoupdate' -StartupType Disabled -ErrorAction Stop
            } catch { Add-Issue "disable failed: $($_.Exception.Message)" }
            $tzu = (Get-Service tzautoupdate).StartType
            if ($tzu -ne 'Disabled') { Add-Issue "readback starttype=$tzu" }
            exit (Done ("tzautoupdate={0}" -f $tzu))
        }

        'set-doh' {
            $keys = @('HKLM:\SOFTWARE\Policies\Google\Chrome', 'HKLM:\SOFTWARE\Policies\Microsoft\Edge')
            foreach ($k in $keys) {
                try {
                    if (-not (Test-Path $k)) { New-Item -Path $k -Force | Out-Null }
                    Set-ItemProperty -Path $k -Name 'DnsOverHttpsMode' -Value 'secure' -ErrorAction Stop
                    Set-ItemProperty -Path $k -Name 'DnsOverHttpsTemplates' -Value 'https://cloudflare-dns.com/dns-query' -ErrorAction Stop
                    $mode = (Get-ItemProperty -Path $k -Name 'DnsOverHttpsMode' -ErrorAction Stop).DnsOverHttpsMode
                    L "doh written $k mode=$mode"
                    if ($mode -ne 'secure') { Add-Issue "readback mode=$mode at $k" }
                } catch { Add-Issue "write failed at $k : $($_.Exception.Message)" }
            }
            exit (Done)
        }

        'disable-v6' {
            # disable IPv6 binding on the given adapters only
            $targets = @($IfIndex, $IfIndex2) | Where-Object { $_ -gt 0 }
            if ($targets.Count -eq 0) {
                Add-Issue 'need -IfIndex'
                exit (Done)
            }
            foreach ($i in $targets) {
                try {
                    Disable-NetAdapterBinding -InterfaceIndex $i -ComponentID 'ms_tcpip6' -ErrorAction Stop
                    $b = Get-NetAdapterBinding -InterfaceIndex $i -ComponentID 'ms_tcpip6' -ErrorAction Stop
                    L "ifindex $i ipv6 binding enabled=$($b.Enabled)"
                    if ($b.Enabled) { Add-Issue "ifindex $i ipv6 binding still enabled" }
                } catch { Add-Issue "ifindex $i ipv6 disable failed: $($_.Exception.Message)" }
            }
            exit (Done)
        }

        default {
            Add-Issue "unknown task '$Task'"
            exit (Done)
        }
    }
}
catch {
    L "RESULT: FAIL unhandled: $($_.Exception.Message)"
    try { L $_.ScriptStackTrace } catch { }
    exit 1
}
