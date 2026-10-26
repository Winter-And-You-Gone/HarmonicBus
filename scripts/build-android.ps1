<#
.SYNOPSIS
    One-click Android release build: Rust .so for three ABIs -> jniLibs ->
    signed release APK at dist\HarmonicBus-Android.apk.

.DESCRIPTION
    Steps (all required unless skipped):
      1. cargo ndk (arm64-v8a, armeabi-v7a, x86_64) builds libhb_bridge.so
         into app\android\app\src\main\jniLibs\<abi>\
      2. packages libc++_shared.so next to it (libhb_bridge.so NEEDs it; the
         oboe C++ runtime is linked dynamically, see
         crates\hb_audio_android\build.rs)
      3. flutter build apk --release (fat APK with all three ABIs)
      4. copies the APK to dist\ for delivery

    Release signing is read from app\android\key.properties. Without it Gradle
    falls back to the debug key (smoke tests only; never distribute).

.PARAMETER SkipRust
    Reuse the existing jniLibs .so files.

.PARAMETER SkipApk
    Only rebuild the native libraries.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-android.ps1
#>
[CmdletBinding()]
param(
    [switch]$SkipRust,
    [switch]$SkipApk
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = Split-Path -Parent $PSScriptRoot
$AppDir = Join-Path $RepoRoot 'app'
$JniLibsDir = Join-Path $AppDir 'android\app\src\main\jniLibs'
$DistDir = Join-Path $RepoRoot 'dist'
$Abis = @('arm64-v8a', 'armeabi-v7a', 'x86_64')
$MinApiLevel = '29'   # matches android.defaultConfig.minSdk

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host "==> $Text" -ForegroundColor Cyan
}

function Add-PathEntry([string]$Dir) {
    if (-not (Test-Path -LiteralPath $Dir)) { return }
    $entries = $env:Path -split ';' | Where-Object { $_ -ne '' }
    if (-not ($entries | Where-Object { $_ -ieq $Dir })) {
        $env:Path = "$Dir;$env:Path"
    }
}

function Resolve-Tool([string]$Name, [string[]]$Candidates) {
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    foreach ($candidate in $Candidates) {
        if (Test-Path -LiteralPath $candidate) { return $candidate }
    }
    throw "Required tool '$Name' not found. Tried: $($Candidates -join ', ')."
}

# --- Environment defaults (repo convention; never overwrite the caller's) ---
# A stale ANDROID_HOME pointing at a deleted SDK is worse than an unset one:
# Flutter trusts the variable and fails with "No Android SDK found" instead of
# falling back. Validate before keeping it.
if ($env:ANDROID_HOME -and -not (Test-Path -LiteralPath (Join-Path $env:ANDROID_HOME 'platform-tools'))) {
    Write-Warning "Ignoring stale ANDROID_HOME=$env:ANDROID_HOME (no platform-tools directory)."
    Remove-Item Env:ANDROID_HOME -ErrorAction SilentlyContinue
    Remove-Item Env:ANDROID_SDK_ROOT -ErrorAction SilentlyContinue
}
if (-not $env:CARGO_HOME -and (Test-Path 'X:\cargo')) { $env:CARGO_HOME = 'X:\cargo' }
if (-not $env:RUSTUP_HOME -and (Test-Path 'X:\rustup')) { $env:RUSTUP_HOME = 'X:\rustup' }
if (-not $env:ANDROID_HOME -and (Test-Path 'F:\Android\sdk')) { $env:ANDROID_HOME = 'F:\Android\sdk' }
if (-not $env:ANDROID_SDK_ROOT -and $env:ANDROID_HOME) { $env:ANDROID_SDK_ROOT = $env:ANDROID_HOME }
if (-not $env:ANDROID_NDK_ROOT -and (Test-Path 'X:\NDK\ndk\30.0.16248370')) {
    $env:ANDROID_NDK_ROOT = 'X:\NDK\ndk\30.0.16248370'
}
if (-not $env:ANDROID_NDK_HOME -and $env:ANDROID_NDK_ROOT) { $env:ANDROID_NDK_HOME = $env:ANDROID_NDK_ROOT }
# AGP/Kotlin target JVM 21 (app/android/app/build.gradle.kts); a JDK 17 on
# PATH would fail the Kotlin compile, so prefer the repo's JDK 21 when present.
if (Test-Path 'F:\Java\jdk-21\bin\java.exe') { $env:JAVA_HOME = 'F:\Java\jdk-21' }
if (-not $env:GRADLE_USER_HOME -and (Test-Path 'X:\gradle')) { $env:GRADLE_USER_HOME = 'X:\gradle' }
if (-not $env:PUB_CACHE -and (Test-Path 'X:\pub-cache')) { $env:PUB_CACHE = 'X:\pub-cache' }
if (-not $env:PUB_HOSTED_URL) { $env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn' }
if (-not $env:FLUTTER_STORAGE_BASE_URL) { $env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn' }
if ($env:CARGO_HOME) { Add-PathEntry (Join-Path $env:CARGO_HOME 'bin') }
if ($env:JAVA_HOME) { Add-PathEntry (Join-Path $env:JAVA_HOME 'bin') }
Add-PathEntry 'X:\flutter\bin'

$Cargo = Resolve-Tool 'cargo' @('X:\cargo\bin\cargo.exe')
$Flutter = Resolve-Tool 'flutter' @('X:\flutter\bin\flutter.bat')

# cargo-ndk must be launched as a cargo subcommand (`cargo ndk`); calling the
# cargo-ndk.exe shim directly aborts with "may only be called via cargo ndk".
$cargoNdkVersion = & $Cargo ndk --version 2>&1
if ($LASTEXITCODE -ne 0) {
    throw "cargo-ndk not available (install with: cargo install cargo-ndk --root $env:CARGO_HOME)."
}

if (-not $env:ANDROID_NDK_HOME) {
    throw 'ANDROID_NDK_HOME/ANDROID_NDK_ROOT is not set; cargo-ndk needs an NDK.'
}
if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot 'Cargo.toml'))) {
    throw "Repository root not found at $RepoRoot (Cargo.toml missing)."
}

Write-Host 'HarmonicBus Android release build'
Write-Host "  repo    : $RepoRoot"
Write-Host "  NDK     : $env:ANDROID_NDK_HOME"
Write-Host "  Java    : $env:JAVA_HOME"
Write-Host "  cargo-ndk: $cargoNdkVersion"
Write-Host "  ABIs    : $($Abis -join ', ')"

$sw = [System.Diagnostics.Stopwatch]::StartNew()

# --- 1. Native libraries -------------------------------------------------
if ($SkipRust) {
    Write-Step 'cargo ndk skipped (-SkipRust)'
} else {
    Write-Step "Building libhb_bridge.so for $($Abis.Count) ABIs (API $MinApiLevel)"
    # Remove stale ABIs so a failed/short build cannot leave old libraries in
    # the APK.
    if (Test-Path -LiteralPath $JniLibsDir) {
        Remove-Item -LiteralPath $JniLibsDir -Recurse -Force
    }
    New-Item -ItemType Directory -Force -Path $JniLibsDir | Out-Null

    $ndkArgs = @('-P', $MinApiLevel)
    foreach ($abi in $Abis) { $ndkArgs += @('-t', $abi) }
    $ndkArgs += @('-o', $JniLibsDir, 'build', '--release', '-p', 'hb_bridge')

    Push-Location $RepoRoot
    try {
        & $Cargo ndk @ndkArgs
        if ($LASTEXITCODE -ne 0) { throw "cargo ndk failed with exit code $LASTEXITCODE." }
    } finally {
        Pop-Location
    }
}

# --- 1b. Package the C++ runtime ------------------------------------------
# libhb_bridge.so links oboe's C++ against the NDK's shared libc++; without
# this file in the APK dlopen fails with "library libc++_shared.so not found".
Write-Step 'Packaging libc++_shared.so into jniLibs'
$prebuilt = Get-ChildItem -LiteralPath (Join-Path $env:ANDROID_NDK_HOME 'toolchains\llvm\prebuilt') -Directory |
    Select-Object -First 1
if (-not $prebuilt) {
    throw "No toolchain host dir under $env:ANDROID_NDK_HOME\toolchains\llvm\prebuilt."
}
$tripleByAbi = @{
    'arm64-v8a'   = 'aarch64-linux-android'
    'armeabi-v7a' = 'arm-linux-androideabi'
    'x86_64'      = 'x86_64-linux-android'
}
foreach ($abi in $Abis) {
    $src = Join-Path $prebuilt.FullName "sysroot\usr\lib\$($tripleByAbi[$abi])\libc++_shared.so"
    if (-not (Test-Path -LiteralPath $src)) {
        throw "libc++_shared.so missing in NDK sysroot: $src"
    }
    Copy-Item -LiteralPath $src -Destination (Join-Path $JniLibsDir "$abi\libc++_shared.so") -Force
}

foreach ($abi in $Abis) {
    foreach ($name in 'libhb_bridge.so', 'libc++_shared.so') {
        $so = Join-Path $JniLibsDir "$abi\$name"
        if (-not (Test-Path -LiteralPath $so)) {
            throw "Missing native library: $so"
        }
        $mb = [Math]::Round((Get-Item -LiteralPath $so).Length / 1MB, 2)
        Write-Host ("  {0,-14} {1,-20} {2,7} MB" -f $abi, $name, $mb)
    }
}

# --- 2. Flutter APK ------------------------------------------------------
$ApkPath = Join-Path $AppDir 'build\app\outputs\flutter-apk\app-release.apk'
if ($SkipApk) {
    Write-Step 'flutter build apk skipped (-SkipApk)'
} else {
    Write-Step 'Building Flutter release APK'
    $keyProperties = Join-Path $AppDir 'android\key.properties'
    if (-not (Test-Path -LiteralPath $keyProperties)) {
        Write-Warning 'app\android\key.properties missing: Gradle will sign with the DEBUG key.'
    }
    Push-Location $AppDir
    try {
        & $Flutter build apk --release
        if ($LASTEXITCODE -ne 0) { throw "flutter build apk failed with exit code $LASTEXITCODE." }
    } finally {
        Pop-Location
    }
}

if (-not (Test-Path -LiteralPath $ApkPath)) {
    throw "APK missing at $ApkPath. Run without -SkipApk."
}

# --- 3. Deliver to dist\ -------------------------------------------------
Write-Step 'Copying APK to dist\'
New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
$OutApk = Join-Path $DistDir 'HarmonicBus-Android.apk'
Copy-Item -LiteralPath $ApkPath -Destination $OutApk -Force

$sw.Stop()
$sizeMb = [Math]::Round((Get-Item -LiteralPath $OutApk).Length / 1MB, 2)
Write-Host ''
Write-Host ("[OK] APK      : {0}" -f $OutApk) -ForegroundColor Green
Write-Host ("[OK] Size     : {0} MB" -f $sizeMb) -ForegroundColor Green
Write-Host ("[OK] Elapsed  : {0:N1} s" -f $sw.Elapsed.TotalSeconds) -ForegroundColor Green
