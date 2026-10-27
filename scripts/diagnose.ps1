<#
.SYNOPSIS
    HarmonicBus connection diagnostic: prints this PC's network profiles,
    IPv4 addresses, default route, listening ports and firewall rules.
    With -Fix (administrator) adds the inbound firewall rules the receiver
    needs: TCP 46000, UDP 46001/46002/5353.

.DESCRIPTION
    Read-only by default. Run this on the RECEIVER PC when a sender stays in
    "连接中" (connecting) or auto-discovery stays empty. The single most
    common cause is a Windows firewall rule missing for the receiver's
    executable, or the phone being on a different subnet / guest Wi-Fi.

    The phone must use the IPv4 address listed under "与手机同网段" — pick the
    one whose first three octets match the phone's Wi-Fi IP. Never use a
    Hyper-V / VirtualBox adapter address.

.PARAMETER Fix
    Add (or keep) the four inbound allow rules. Requires an elevated shell.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\diagnose.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\diagnose.ps1 -Fix
#>
[CmdletBinding()]
param([switch]$Fix)

$ErrorActionPreference = 'Continue'

function Write-Section([string]$Text) {
    Write-Host ''
    Write-Host "== $Text ==" -ForegroundColor Cyan
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    return ([Security.Principal.WindowsPrincipal]$id).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

Write-Section '计算机'
Write-Host "computer : $env:COMPUTERNAME"
Write-Host "os       : $([System.Environment]::OSVersion.VersionString)"
Write-Host "admin    : $(if (Test-Admin) { 'yes' } else { 'no' })"

Write-Section '网络位置（Public 时 Windows 防火墙更严格）'
Get-NetConnectionProfile |
    Select-Object Name, InterfaceAlias, NetworkCategory, IPv4Connectivity |
    Format-Table -AutoSize

Write-Section '本机 IPv4（手机采集端应填与手机同网段的那个）'
Get-NetIPAddress -AddressFamily IPv4 |
    Where-Object { $_.IPAddress -ne '127.0.0.1' } |
    Select-Object IPAddress, PrefixLength, InterfaceAlias |
    Sort-Object InterfaceAlias |
    Format-Table -AutoSize

Write-Section '默认路由（通常就是该用的网卡）'
Get-NetRoute -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue |
    Sort-Object RouteMetric |
    Select-Object -First 3 InterfaceAlias, NextHop, RouteMetric |
    Format-Table -AutoSize

Write-Section '监听状态（接收端运行时必须看到 TCP 46000 LISTENING）'
$tcp = Get-NetTCPConnection -LocalPort 46000 -State Listen -ErrorAction SilentlyContinue
if ($tcp) {
    $tcp | Select-Object LocalAddress, LocalPort, OwningProcess | Format-Table -AutoSize
    foreach ($c in $tcp) {
        $p = Get-Process -Id $c.OwningProcess -ErrorAction SilentlyContinue
        if ($p) { Write-Host ("  pid {0} -> {1}" -f $p.Id, $p.ProcessName) }
    }
} else {
    Write-Host 'TCP 46000 未监听：接收端没有启动，或启动在另一台电脑上。' -ForegroundColor Yellow
}
foreach ($port in 46001, 46002, 5353) {
    $u = Get-NetUDPEndpoint -LocalPort $port -ErrorAction SilentlyContinue
    if ($u) {
        Write-Host ("UDP {0} 已绑定（{1}）" -f $port, (($u | Select-Object -ExpandProperty LocalAddress) -join ','))
    } else {
        Write-Host ("UDP {0} 未绑定：接收端未运行 / 旧版本 / 端口被占用" -f $port) -ForegroundColor Yellow
    }
}

Write-Section '防火墙规则（名称含 harmonic）'
# Windows 首次放行弹窗生成的规则名通常是可执行文件名（harmonic_bus.exe），
# 不是产品名；用 harmonic 同时覆盖两者。
$rules = Get-NetFirewallRule -ErrorAction SilentlyContinue |
    Where-Object { $_.DisplayName -match 'harmonic' }
if ($rules) {
    $rules | Select-Object DisplayName, Enabled, Direction, Action, Profile |
        Format-Table -AutoSize
} else {
    Write-Host '没有名称含 harmonic 的放行规则。首次启动接收时若没点“允许”，入站连接会被丢弃。' -ForegroundColor Yellow
}

Write-Section '内置发现诊断'
$hb = Join-Path (Split-Path -Parent $PSScriptRoot) 'target\release\hb_host.exe'
if (Test-Path -LiteralPath $hb) {
    Write-Host "可运行：`"$hb`" browse --seconds 30   （看本机能通过 mDNS / 广播发现哪些接收端）"
} else {
    Write-Host '未找到 target\release\hb_host.exe（cargo build --release -p hb_host 后生成）'
}

Write-Section '手机侧检查（逐条核对）'
Write-Host '1) 手机 Wi-Fi 详情里的 IP 前三段必须与上面某个 PC IPv4 相同（如都是 192.168.0.x）。'
Write-Host '2) 手机是 192.168.1.x / 10.x，而 PC 是 192.168.0.x → 不在同一网络（访客 Wi-Fi / 双路由 / 中继），换到同一 SSID。'
Write-Host '3) 路由器管理页关闭「AP 隔离 / 无线隔离」；访客网络默认就是隔离的。'
Write-Host '4) 关闭手机 VPN/代理，以及 PC 上的 VPN；不要把 Hyper-V / VirtualBox 网卡的 IP 填给手机。'
Write-Host '5) 手机采集端填的必须是“与手机同网段”的那个 PC IPv4；填错时表现就是一直“连接中”。'

if ($Fix) {
    Write-Section '添加防火墙放行规则（-Fix）'
    if (-not (Test-Admin)) {
        Write-Host '需要管理员权限：右键“终端/PowerShell → 以管理员身份运行”，再执行本脚本 -Fix。' -ForegroundColor Red
        exit 1
    }
    $rulesToAdd = @(
        @{ Name = 'HarmonicBus TCP 46000'; Proto = 'TCP'; Port = 46000 },
        @{ Name = 'HarmonicBus UDP 46001'; Proto = 'UDP'; Port = 46001 },
        @{ Name = 'HarmonicBus UDP 46002'; Proto = 'UDP'; Port = 46002 },
        @{ Name = 'HarmonicBus mDNS 5353'; Proto = 'UDP'; Port = 5353 }
    )
    foreach ($r in $rulesToAdd) {
        if (Get-NetFirewallRule -DisplayName $r.Name -ErrorAction SilentlyContinue) {
            Write-Host "已存在：$($r.Name)"
            continue
        }
        # Any profile: home PCs are often classified as Public, and a
        # Public-only mismatch looks exactly like a dead receiver.
        New-NetFirewallRule -DisplayName $r.Name -Direction Inbound -Action Allow `
            -Protocol $r.Proto -LocalPort $r.Port -Profile Any | Out-Null
        Write-Host "已添加：$($r.Name)"
    }
    Write-Host '注意：这些规则对所有网络位置生效；只应在可信局域网使用（音频链路无加密）。' -ForegroundColor Yellow
}
