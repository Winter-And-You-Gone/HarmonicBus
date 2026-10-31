<#
.SYNOPSIS
    Rebuild + relaunch the Windows *debug* build, stopping only that build's own
    previous instance.

.DESCRIPTION
    只结束 **本仓库 build 目录下** 的 harmonic_bus 进程（构建产物自身），
    绝不按进程名批量杀：

      * 用户自己安装在别处的 HarmonicBus（例如 T:\HarmonicBus）是独立的，
        既不该被杀，也不会阻塞构建——链接器只需要替换
        app\build\windows\x64\runner\Debug\harmonic_bus.exe 本身；
      * 之前的做法 `Get-Process harmonic_bus | Stop-Process -Force` 会把
        所有同名进程一起杀掉，包括用户正在用的安装版。这是 bug，不是便利。

    因此这里按 `Process.Path` 前缀匹配构建目录。读不到 Path（权限不足）的
    进程一律跳过并提示，宁可构建失败也不误杀。

.PARAMETER NoBuild
    只结束旧实例并启动，不重新构建。

.PARAMETER KeepRunning
    只结束旧实例，不重新启动。
#>
[CmdletBinding()]
param(
    [switch]$NoBuild,
    [switch]$KeepRunning
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = Split-Path -Parent $PSScriptRoot
$AppDir = Join-Path $RepoRoot 'app'
$BuildDir = Join-Path $AppDir 'build\windows\x64\runner\Debug'
$ExePath = Join-Path $BuildDir 'harmonic_bus.exe'

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "==> $Text" -ForegroundColor Cyan
}

# --- 1. 只结束构建目录里的那一份 -----------------------------------------
Write-Step "Stopping only instances under $BuildDir"
$killed = 0
$skipped = @()
foreach ($proc in @(Get-Process -Name 'harmonic_bus' -ErrorAction SilentlyContinue)) {
    $path = $null
    try { $path = $proc.Path } catch { $path = $null }

    if (-not $path) {
        # 读不到路径（通常是他人的/提权进程）：绝不猜，跳过。
        $skipped += $proc.Id
        continue
    }
    if ($path.StartsWith($BuildDir, [StringComparison]::OrdinalIgnoreCase)) {
        Write-Host ("  stop  PID {0}  {1}" -f $proc.Id, $path)
        Stop-Process -Id $proc.Id -Force
        $killed++
    } else {
        # 其它位置的 HarmonicBus（用户自装版）保持不动。
        Write-Host ("  keep  PID {0}  {1}" -f $proc.Id, $path) -ForegroundColor DarkGray
    }
}
if ($killed -eq 0) { Write-Host '  (nothing to stop)' }
if ($skipped.Count -gt 0) {
    Write-Warning ("Skipped PID(s) {0}: cannot read executable path; not killing them." -f ($skipped -join ', '))
}

if ($KeepRunning) { return }

# --- 2. 构建 ---------------------------------------------------------------
if (-not $NoBuild) {
    Write-Step 'Building debug bundle'
    if (-not $env:PUB_HOSTED_URL) { $env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn' }
    if (-not $env:FLUTTER_STORAGE_BASE_URL) { $env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn' }
    # 必须先重建 Rust 动态库：CMake 只检查 hb_bridge.dll 是否存在、不负责编译
    # Rust，改了 Rust 代码后 DLL 仍是旧的，启动会报
    # "Content hash on Dart side ... is different from Rust side"。
    Write-Step 'Building Rust bridge (release DLL)'
    Push-Location $RepoRoot
    try {
        & cargo build --release -p hb_bridge
        if ($LASTEXITCODE -ne 0) { throw "cargo build --release -p hb_bridge failed with exit code $LASTEXITCODE." }
    } finally {
        Pop-Location
    }

    Push-Location $AppDir
    try {
        & 'X:\flutter\bin\flutter.bat' build windows --debug
        if ($LASTEXITCODE -ne 0) { throw "flutter build windows failed with exit code $LASTEXITCODE." }
    } finally {
        Pop-Location
    }
}

if (-not (Test-Path -LiteralPath $ExePath)) {
    throw "Debug build missing at $ExePath."
}

# --- 3. 启动 ---------------------------------------------------------------
Write-Step 'Launching'
Start-Process -FilePath $ExePath -WorkingDirectory $BuildDir
Start-Sleep -Milliseconds 800
Get-Process -Name 'harmonic_bus' -ErrorAction SilentlyContinue |
    Select-Object Id, @{ n = 'Path'; e = { try { $_.Path } catch { '<no access>' } } } |
    Format-Table -AutoSize | Out-String -Width 160 | Write-Host
