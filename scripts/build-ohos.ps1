<#
.SYNOPSIS
    Builds the HarmonyOS (HarmonyOS NEXT) HAP for HarmonicBus.

.DESCRIPTION
    Two stages:
      1. cargo build the OHOS cross target → libhb_bridge.so
         (OHAudio playback + flat C ABI for ArkTS, crates/hb_bridge/src/ohos_api.rs)
      2. hvigor assembleHap → entry-default-unsigned.hap
         (NAPI shim + AVScreenCapture host in entry/src/main/cpp)

    Requires DevEco Studio (auto-detected under F:\HarmonyOS, override with
    -HarmonyRoot). Uses DevEco's bundled SDK + hvigor + node so the command
    line build matches the IDE build exactly (API 26, HarmonyOS 7).

.PARAMETER HarmonyRoot
    Root that contains DevEco Studio/. Default F:\HarmonyOS.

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
    [switch]$SkipRust,
    # 上架用：只打 arm64-v8a，不带模拟器的 x86_64。
    # 平时（默认）两个 ABI 都打，方便本机模拟器验证。
    [switch]$ArmOnly
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = Split-Path -Parent $PSScriptRoot
$HarmonyDir = Join-Path $RepoRoot 'harmonyos'
# 2026-11-04：工具链全部改用 **DevEco Studio 自带的那套**（API 26 / 26.0.0.105）。
#
# 原先用的是 command-line-tools（API 21），与 DevEco Studio 26.0 自带的
# API 26 差了 5 个版本：命令行构建和 IDE 构建会用不同 SDK，
# hdc 也会互相杀。现在只保留一套，彻底消除冲突。
$DevEcoDir = Join-Path $HarmonyRoot 'DevEco Studio'
$SdkDir = Join-Path $DevEcoDir 'sdk'
$NativeDir = Join-Path $SdkDir 'default\openharmony\native'
$HvigorBin = Join-Path $DevEcoDir 'tools\hvigor\bin'
$NodeDir = Join-Path $DevEcoDir 'tools\node'
$LibDir = Join-Path $HarmonyDir 'entry\libs\arm64-v8a'
$Target = 'aarch64-unknown-linux-ohos'

function Write-Step([string]$Text) {
    Write-Host "`n=== $Text ===" -ForegroundColor Cyan
}

if (-not (Test-Path $SdkDir)) {
    throw "DevEco Studio SDK not found at $SdkDir (pass -HarmonyRoot)"
}
if (-not (Test-Path (Join-Path $HvigorBin 'hvigorw.bat'))) {
    throw "DevEco Studio hvigorw not found at $HvigorBin (pass -HarmonyRoot)"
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

# x86_64（模拟器 ABI）必须与 arm64 同源构建：napi_init.cpp 引用的导出
# （如 hb_link_score）只要 arm64 有、x86_64 库是旧拷贝，模拟器 ABI 链接就
# 直接 undefined symbol（2026-11-09 实测）。-ArmOnly 时 x86_64 目录整体被
# park，无需构建。
if (-not $ArmOnly) {
    if (-not $SkipRust) {
        Write-Step 'Cross-compiling Rust core (x86_64-unknown-linux-ohos)'
        Push-Location $RepoRoot
        try {
            $x86Args = @('build', '-p', 'hb_bridge', '--target', 'x86_64-unknown-linux-ohos')
            if ($Release) { $x86Args += '--release' }
            & cargo @x86Args
            if ($LASTEXITCODE -ne 0) { throw "cargo build failed (x86_64, $LASTEXITCODE)" }
        } finally {
            Pop-Location
        }
    }
    $builtX86 = Join-Path $RepoRoot "target\x86_64-unknown-linux-ohos\$profile\libhb_bridge.so"
    if (-not (Test-Path $builtX86)) {
        throw "missing $builtX86 — run without -SkipRust"
    }
    $LibDirX86 = Join-Path $HarmonyDir 'entry\libs\x86_64'
    New-Item -ItemType Directory -Force -Path $LibDirX86 | Out-Null
    Copy-Item $builtX86 (Join-Path $LibDirX86 'libhb_bridge.so') -Force
    Write-Host "staged $(Join-Path $LibDirX86 'libhb_bridge.so')"
}

# 关键：清掉 CMake 增量产物。
#
# `libhb.so` 是 CMake 把 NAPI 隔模与预置的 `libhb_bridge.so` 链接而成的。
# 但 `libhb_bridge.so` 是一个“已存在的文件”，不是 CMake 自己生成的目标，
# 它不会因为这个文件时间戳变化而重新链接。
# 后果：**Rust 代码改了、cargo 重编了、HAP 也重打了，
# 但应用里跑的还是旧库**。调试时会反复怀疑自己的改动没生效。
# 所以每次都强制重链（只多几秒）。
$cxxDirs = @(
    (Join-Path $HarmonyDir 'entry\.cxx'),
    (Join-Path $HarmonyDir 'entry\build\default\intermediates\cmake')
)
foreach ($d in $cxxDirs) {
    if (Test-Path $d) {
        Remove-Item $d -Recurse -Force -ErrorAction SilentlyContinue
        Write-Host "cleared CMake cache: $d"
    }
}

# -ArmOnly：临时把 entry 的 abiFilters 改成只有 arm64-v8a，
# 构建完再恢复。abiFilters 生效的是 module 级那份
# （harmonyos/entry/build-profile.json5），改 app 级没用。
$entryProfile = Join-Path $HarmonyDir 'entry\build-profile.json5'
$entryProfileBackup = $null
if ($ArmOnly) {
    $entryProfileBackup = "$entryProfile.bak"
    Copy-Item $entryProfile $entryProfileBackup -Force
    $profileText = Get-Content $entryProfile -Raw
    $profileText = $profileText -replace '"abiFilters":\s*\[[^\]]*\]', '"abiFilters": ["arm64-v8a"]'
    Set-Content -Path $entryProfile -Value $profileText -Encoding utf8 -NoNewline
    Write-Host 'abiFilters -> ["arm64-v8a"] (ArmOnly)'

    # 关键：abiFilters 只管 CMake 编译，不管 entry/libs/ 里的**预置** .so。
    # hvigor 打包时会把 libs/ 下所有 ABI 目录直接收进去，
    # 所以必须把 x86_64 目录移走，否则上架包里仍然带着模拟器库。
    $x86Dir = Join-Path $HarmonyDir 'entry\libs\x86_64'
    if (Test-Path $x86Dir) {
        $x86Parked = Join-Path $HarmonyDir 'entry\x86_64_libs_parked'
        Remove-Item $x86Parked -Recurse -Force -ErrorAction SilentlyContinue
        Move-Item $x86Dir $x86Parked -Force
        Write-Host 'entry/libs/x86_64 parked (ArmOnly)'
    }
}

Write-Step 'Building HAP (hvigor)'
$env:DEVECO_SDK_HOME = $SdkDir
$env:PATH = "$HvigorBin;$NodeDir;$env:PATH"
Push-Location $HarmonyDir
try {
    $hvigor = Join-Path $HvigorBin 'hvigorw.bat'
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
if ($entryProfileBackup -and (Test-Path $entryProfileBackup)) {
    Move-Item $entryProfileBackup $entryProfile -Force
    Write-Host 'abiFilters restored'
}
$parkedX86 = Join-Path $HarmonyDir 'entry\x86_64_libs_parked'
if (Test-Path $parkedX86) {
    $x86Dir = Join-Path $HarmonyDir 'entry\libs\x86_64'
    Remove-Item $x86Dir -Recurse -Force -ErrorAction SilentlyContinue
    Move-Item $parkedX86 $x86Dir -Force
    Write-Host 'entry/libs/x86_64 restored'
}

# 签名状态：build-profile.json5 里配了 signingConfigs 就会自动签，
# 否则只能产出 unsigned 包。直接按事实提示，不要固定写“未签名”。
$signedHap = Join-Path $HarmonyDir 'entry\build\default\outputs\default\entry-default-signed.hap'
# 签名包也同步到 dist。之前只同步了 unsigned HAP 和 .app，
# 导致 dist 里的 -signed.hap 长期停在旧版本——实测时一直装的是旧代码。
if (Test-Path $signedHap) {
    $distSigned = Join-Path $RepoRoot 'dist\HarmonicBus-HarmonyOS-signed.hap'
    Copy-Item $signedHap $distSigned -Force
    Write-Host "SIGNED HAP (dist): $distSigned" -ForegroundColor Green
}
$profileText = Get-Content (Join-Path $HarmonyDir 'build-profile.json5') -Raw
if ($signedHap -and (Test-Path $signedHap)) {
    Write-Host "`nSigned HAP: $signedHap" -ForegroundColor Green
    Write-Host 'Signing is configured in build-profile.json5 (DevEco automatic signature).'
} else {
    Write-Host 'Signing: no signingConfigs configured - the HAP above is UNSIGNED. Sign it with:'
    Write-Host '  scripts\sign-ohos.ps1 -StoreFile <your.p12> -StorePassword *** -KeyAlias <alias> -KeyPassword *** -CertFile <your.cer> -ProfileFile <your.p7b>'
    Write-Host '  or configure automatic signature in DevEco Studio (Project Structure -> Signing Configs).'
}
