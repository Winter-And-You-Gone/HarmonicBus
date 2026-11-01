<#
.SYNOPSIS
    Builds the HarmonyOS (HarmonyOS NEXT) HAP for HarmonicBus.

.DESCRIPTION
    Two stages:
      1. cargo build the OHOS cross target → libhb_bridge.so
         (OHAudio playback + flat C ABI for ArkTS, crates/hb_bridge/src/ohos_api.rs)
      2. hvigor assembleHap → entry-default-unsigned.hap
         (NAPI shim + AVScreenCapture host in entry/src/main/cpp)

    Requires the DevEco command line tools (auto-detected under F:\HarmonyOS,
    override with -HarmonyRoot).

.PARAMETER HarmonyRoot
    Root that contains command-line-tools/ and DevEco Studio/. Default F:\HarmonyOS.

.PARAMETER Release
    Build the Rust core with optimisations (default) instead of debug.

.PARAMETER SkipRust
    Reuse an existing libhb_bridge.so (faster when only ArkTS changed).

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-ohos.ps1
#>
[CmdletBinding()]
param(
    [string]$HarmonyRoot = 'F:\HarmonyOS',
    [switch]$Release = $true,
    [switch]$SkipRust
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = Split-Path -Parent $PSScriptRoot
$HarmonyDir = Join-Path $RepoRoot 'harmonyos'
$CliDir = Join-Path $HarmonyRoot 'command-line-tools'
$SdkDir = Join-Path $CliDir 'sdk'
$NativeDir = Join-Path $SdkDir 'default\openharmony\native'
$LibDir = Join-Path $HarmonyDir 'entry\libs\arm64-v8a'
$Target = 'aarch64-unknown-linux-ohos'

function Write-Step([string]$Text) {
    Write-Host "`n=== $Text ===" -ForegroundColor Cyan
}

if (-not (Test-Path $CliDir)) {
    throw "DevEco command-line-tools not found at $CliDir (pass -HarmonyRoot)"
}

Write-Step 'Verifying UI contract (Flutter strings -> ArkTS)'
Push-Location $RepoRoot
try {
    python scripts\export-ui-contract.py
    if ($LASTEXITCODE -ne 0) { throw "UI contract export failed — run it manually to see the key mismatch" }
    python scripts\gen-ui-tokens.py --check
    if ($LASTEXITCODE -ne 0) {
        throw "Generated ArkTS UI constants are stale — run: python scripts\gen-ui-tokens.py"
    }
} finally {
    Pop-Location
}

if (-not $SkipRust) {
    Write-Step "Cross-compiling Rust core ($Target)"
    $env:RUSTUP_HOME = if ($env:RUSTUP_HOME) { $env:RUSTUP_HOME } else { 'X:\rustup' }
    $env:CARGO_HOME = if ($env:CARGO_HOME) { $env:CARGO_HOME } else { 'X:\cargo' }
    $env:PATH = "$env:CARGO_HOME\bin;$env:PATH"
    Push-Location $RepoRoot
    try {
        $cargoArgs = @('build', '-p', 'hb_bridge', '--target', $Target)
        if ($Release) { $cargoArgs += '--release' }
        & cargo @cargoArgs
        if ($LASTEXITCODE -ne 0) { throw "cargo build failed ($LASTEXITCODE)" }
    } finally {
        Pop-Location
    }
}

$profile = if ($Release) { 'release' } else { 'debug' }
$built = Join-Path $RepoRoot "target\$Target\$profile\libhb_bridge.so"
if (-not (Test-Path $built)) {
    throw "missing $built — run without -SkipRust"
}
New-Item -ItemType Directory -Force -Path $LibDir | Out-Null
Copy-Item $built (Join-Path $LibDir 'libhb_bridge.so') -Force
Write-Host "staged $(Join-Path $LibDir 'libhb_bridge.so')"

Write-Step 'Building HAP (hvigor)'
$env:DEVECO_SDK_HOME = $SdkDir
$env:PATH = "$CliDir\bin;$CliDir\tool\node;$env:PATH"
Push-Location $HarmonyDir
try {
    $hvigor = Join-Path $CliDir 'bin\hvigorw.bat'
    & $hvigor --mode module -p product=default -p module=entry@default assembleHap --no-daemon
    if ($LASTEXITCODE -ne 0) { throw "hvigor failed ($LASTEXITCODE)" }
} finally {
    Pop-Location
}

$hap = Join-Path $HarmonyDir 'entry\build\default\outputs\default\entry-default-unsigned.hap'
if (-not (Test-Path $hap)) { throw "HAP not produced at $hap" }
# 同步到 dist：之前只同步了 .app，导致 dist 里的 HAP 长期是旧包
# （实际发生过：dist 里残留了两代前、包名还是被拒那个的 HAP）。
$distDir = Join-Path $RepoRoot 'dist'
New-Item -ItemType Directory -Force -Path $distDir | Out-Null
$distHap = Join-Path $distDir 'HarmonicBus-HarmonyOS.hap'
Copy-Item $hap $distHap -Force
Write-Host "`nHAP: $hap" -ForegroundColor Green
Write-Host "HAP (dist): $distHap" -ForegroundColor Green

# .app 包：AppGallery 上架要的是这个格式（内含 HAP + pack.info + pac.json），
# 不是单个 HAP。用 assembleApp 产出，注意**不能**加 --mode module，
# 否则 hvigor 报 "Task 'assembleApp' was not found"。
Write-Step 'Packing .app bundle (AppGallery upload format)'
Push-Location $HarmonyDir
try {
    # assembleApp 会拒绝覆盖已存在的产物，先清掉旧的。
    $appOutDir = Join-Path $HarmonyDir 'build\outputs\default'
    if (Test-Path $appOutDir) {
        Get-ChildItem $appOutDir -Filter '*.app' -ErrorAction SilentlyContinue | Remove-Item -Force
    }
    & $hvigor assembleApp -p product=default --no-daemon
    if ($LASTEXITCODE -ne 0) { throw "hvigor assembleApp failed ($LASTEXITCODE)" }
} finally {
    Pop-Location
}
$appBundle = Get-ChildItem (Join-Path $HarmonyDir 'build\outputs\default') -Filter '*.app' -ErrorAction SilentlyContinue |
    Select-Object -First 1
if ($appBundle) {
    # 同步拷一份到 dist\，方便上传 AppGallery。
    $distDir = Join-Path $RepoRoot 'dist'
    New-Item -ItemType Directory -Force -Path $distDir | Out-Null
    $distApp = Join-Path $distDir 'HarmonicBus-HarmonyOS.app'
    Copy-Item $appBundle.FullName $distApp -Force
    Write-Host "APP: $($appBundle.FullName)" -ForegroundColor Green
    Write-Host "APP (dist): $distApp" -ForegroundColor Green
} else {
    Write-Host 'WARN: no .app bundle produced (assembleApp skipped?)' -ForegroundColor Yellow
}
Write-Host 'Signing: the HAP above is UNSIGNED. Sign it with your own certificate:'
Write-Host '  scripts\sign-ohos.ps1 -StoreFile <your.p12> -StorePassword *** -KeyAlias <alias> -KeyPassword *** -CertFile <your.cer> -ProfileFile <your.p7b>'
Write-Host '  scripts\sign-ohos.ps1 -SelfSigned -DeviceUdid <udid>   # ad-hoc, for your own device/emulator only'
