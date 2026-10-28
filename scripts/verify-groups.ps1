# 群组端到端验证脚本（真实 hb_host 二进制，UDP/TCP 回环）
#
# 复用 hb_host 的 receiver/sender 子命令做真实进程级验证：
#   1. 接收端起「客厅」组 + 口令 → 默认群组采集端必须被拒（group mismatch）
#   2. 同群组 + 错口令必须被拒（wrong group password）
#   3. 同群组 + 对的口令必须连上（connected: session ...）
#
# 用法（PowerShell）：powershell -NoProfile -File scripts/verify-groups.ps1

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$Bin = Join-Path $RepoRoot 'target\release\hb_host.exe'
if (-not (Test-Path $Bin)) { throw "missing $Bin; run cargo build --release -p hb_host first" }

function Start-Receiver {
    param([string]$Group, [string]$Password)
    $args = @('receiver', '--name', 'e2e-recv', '--jitter', 'wired')
    if ($Group) { $args += @('--group', $Group) }
    if ($Password) { $args += @('--group-password', $Password) }
    $p = Start-Process -FilePath $Bin -ArgumentList $args -PassThru `
        -RedirectStandardOutput "$env:TEMP\hb-rx-out.txt" `
        -RedirectStandardError "$env:TEMP\hb-rx-err.txt"
    Start-Sleep -Milliseconds 1200
    return $p
}

function Invoke-Sender {
    param([string]$Group, [string]$Password, [int]$Seconds = 4)
    $args = @('sender', '--peer', '127.0.0.1', '--name', 'e2e-send')
    if ($Group) { $args += @('--group', $Group) }
    if ($Password) { $args += @('--group-password', $Password) }
    $p = Start-Process -FilePath $Bin -ArgumentList $args -PassThru `
        -RedirectStandardOutput "$env:TEMP\hb-tx-out.txt" `
        -RedirectStandardError "$env:TEMP\hb-tx-err.txt"
    Start-Sleep -Seconds $Seconds
    if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit() }
    return (Get-Content "$env:TEMP\hb-tx-err.txt" -Raw) + (Get-Content "$env:TEMP\hb-tx-out.txt" -Raw)
}

$failures = 0
function Assert-Contains([string]$Text, [string]$Needle, [string]$What) {
    if ($Text -like "*$Needle*") {
        Write-Host "  PASS  $What" -ForegroundColor Green
    } else {
        Write-Host "  FAIL  $What (expected '$Needle' in output)" -ForegroundColor Red
        Write-Host $Text
        $script:failures++
    }
}

Write-Host '== case 1: group mismatch (default sender -> 客厅 receiver) =='
$rx = Start-Receiver -Group '客厅' -Password ''
try {
    $out = Invoke-Sender -Group '' -Password ''
    Assert-Contains $out 'group mismatch' 'default-group sender is refused'
} finally { $rx.Kill(); $rx.WaitForExit() }

Write-Host '== case 2: wrong password =='
$rx = Start-Receiver -Group '客厅' -Password 'hunter2'
try {
    $out = Invoke-Sender -Group '客厅' -Password 'wrong'
    Assert-Contains $out 'password' 'wrong password is refused'
} finally { $rx.Kill(); $rx.WaitForExit() }

Write-Host '== case 3: correct group + password =='
$rx = Start-Receiver -Group '客厅' -Password 'hunter2'
try {
    $out = Invoke-Sender -Group '客厅' -Password 'hunter2'
    Assert-Contains $out 'connected: session' 'matching group + password joins'
} finally { $rx.Kill(); $rx.WaitForExit() }

if ($failures -gt 0) {
    Write-Host "`n$failures case(s) FAILED" -ForegroundColor Red
    exit 1
}
Write-Host "`nall group e2e cases passed" -ForegroundColor Green
