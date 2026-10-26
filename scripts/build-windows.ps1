<#
.SYNOPSIS
    One-click Windows release build: Rust workspace -> Flutter Windows bundle
    -> Inno Setup installer at dist\HarmonicBus-Setup.exe.

.DESCRIPTION
    Steps (all required unless skipped):
      1. cargo build --release           (workspace; produces hb_bridge.dll)
      2. flutter build windows --release (app\, CMake installs hb_bridge.dll)
      3. ISCC scripts\installer.iss      (Chinese installer, desktop + Start menu
                                          shortcuts, uninstall entry)

    Toolchain locations follow the repository convention (X:\cargo, X:\flutter,
    X:\InnoSetup) and are auto-detected; existing environment variables win.

.PARAMETER SkipRust
    Reuse the existing target\release build instead of rebuilding Rust.

.PARAMETER SkipFlutter
    Reuse the existing app\build\windows\x64\runner\Release bundle.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-windows.ps1
#>
[CmdletBinding()]
param(
    [switch]$SkipRust,
    [switch]$SkipFlutter
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = Split-Path -Parent $PSScriptRoot
$AppDir = Join-Path $RepoRoot 'app'
$DistDir = Join-Path $RepoRoot 'dist'
$BundleDir = Join-Path $AppDir 'build\windows\x64\runner\Release'
$InstallerScript = Join-Path $PSScriptRoot 'installer.iss'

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

# Locate the app-local x64 VC++ runtime DLLs that ship with Visual Studio.
# harmonic_bus.exe, the two plugin DLLs and hb_bridge.dll import
# MSVCP140 / VCRUNTIME140 / VCRUNTIME140_1, and a clean Windows install has
# none of them — without bundling, the installed app fails to start with a
# missing-DLL dialog. App-local deployment next to the exe is permitted by the
# MSVC redistributable terms and avoids a machine-wide vc_redist install.
# Returns $null when Visual Studio is absent; the installer then falls back to
# a machine-wide redistributable with a build-time warning.
function Find-VcRuntimeDir {
    $roots = @()
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere) {
        $roots += & $vswhere -products '*' `
            -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 `
            -property installationPath 2>$null | Where-Object { $_ }
    }
    if (Test-Path 'F:\VisualStudio\2022\BuildTools') { $roots += 'F:\VisualStudio\2022\BuildTools' }
    foreach ($root in $roots) {
        $redist = Join-Path $root 'VC\Redist\MSVC'
        if (-not (Test-Path -LiteralPath $redist)) { continue }
        # Newest toolset first; the x64 CRT is in x64\Microsoft.VC14x.CRT.
        $candidates = Get-ChildItem -LiteralPath $redist -Directory |
            Sort-Object Name -Descending |
            ForEach-Object { Join-Path $_.FullName 'x64\Microsoft.VC143.CRT' } |
            Where-Object { Test-Path -LiteralPath (Join-Path $_ 'msvcp140.dll') }
        foreach ($dir in $candidates) { return $dir }
    }
    return $null
}

# --- Environment defaults (repo convention; never overwrite the caller's) ---
if (-not $env:CARGO_HOME -and (Test-Path 'X:\cargo')) { $env:CARGO_HOME = 'X:\cargo' }
if (-not $env:RUSTUP_HOME -and (Test-Path 'X:\rustup')) { $env:RUSTUP_HOME = 'X:\rustup' }
if (-not $env:PUB_CACHE -and (Test-Path 'X:\pub-cache')) { $env:PUB_CACHE = 'X:\pub-cache' }
if (-not $env:PUB_HOSTED_URL) { $env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn' }
if (-not $env:FLUTTER_STORAGE_BASE_URL) { $env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn' }
if ($env:CARGO_HOME) { Add-PathEntry (Join-Path $env:CARGO_HOME 'bin') }
Add-PathEntry 'X:\flutter\bin'

$Cargo = Resolve-Tool 'cargo' @('X:\cargo\bin\cargo.exe')
$Flutter = Resolve-Tool 'flutter' @('X:\flutter\bin\flutter.bat')
$Iscc = Resolve-Tool 'ISCC.exe' @(
    'X:\InnoSetup\ISCC.exe',
    (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
    (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe'),
    'F:\Inno Setup 6\ISCC.exe'
)

if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot 'Cargo.toml'))) {
    throw "Repository root not found at $RepoRoot (Cargo.toml missing)."
}

# Version for the installer: pubspec `version: x.y.z+build` -> x.y.z.
$AppVersion = '0.1.0'
$versionMatch = Select-String -LiteralPath (Join-Path $AppDir 'pubspec.yaml') `
    -Pattern '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)' | Select-Object -First 1
if ($versionMatch) { $AppVersion = $versionMatch.Matches[0].Groups[1].Value }

$CrtDir = Find-VcRuntimeDir
if (-not $CrtDir) {
    Write-Warning 'VC++ x64 runtime not found (Visual Studio Redist missing). The installer will NOT bundle msvcp140/vcruntime140, so target machines need the Microsoft Visual C++ 2015-2022 Redistributable (x64) pre-installed.'
} else {
    Write-Host "VC runtime  : $CrtDir"
}

Write-Host "HarmonicBus Windows release build"
Write-Host "  repo     : $RepoRoot"
Write-Host "  version  : $AppVersion"
Write-Host "  cargo    : $Cargo"
Write-Host "  flutter  : $Flutter"
Write-Host "  iscc     : $Iscc"

$sw = [System.Diagnostics.Stopwatch]::StartNew()

# --- 1. Rust -------------------------------------------------------------
if ($SkipRust) {
    Write-Step 'Rust build skipped (-SkipRust)'
} else {
    Write-Step 'Building Rust workspace (release)'
    Push-Location $RepoRoot
    try {
        # cargo writes progress to stderr; keep $ErrorActionPreference from
        # turning those lines into terminating errors.
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            & $Cargo build --release
            $cargoExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap
        }
        if ($cargoExit -ne 0) {
            # hb_host.exe is a developer CLI and is NOT part of the installer;
            # a running soak/bench holds it open and cargo then cannot replace
            # the binary. Everything the installer needs is hb_bridge.dll, so
            # retry with only that crate instead of failing the release build.
            $lockedHost = Get-Process -Name 'hb_host' -ErrorAction SilentlyContinue
            if ($lockedHost) {
                Write-Warning ("cargo build failed while hb_host.exe (PID {0}) is running; rebuilding only the installer payload (hb_bridge)." -f ($lockedHost.Id -join ', '))
                & $Cargo build --release -p hb_bridge
                if ($LASTEXITCODE -ne 0) { throw "cargo build -p hb_bridge failed with exit code $LASTEXITCODE." }
            } else {
                throw "cargo build failed with exit code $cargoExit."
            }
        }
    } finally {
        Pop-Location
    }
}

$BridgeDll = Join-Path $RepoRoot 'target\release\hb_bridge.dll'
if (-not (Test-Path -LiteralPath $BridgeDll)) {
    throw "hb_bridge.dll missing at $BridgeDll. Run without -SkipRust."
}

# --- 2. Flutter ----------------------------------------------------------
if ($SkipFlutter) {
    Write-Step 'Flutter build skipped (-SkipFlutter)'
} else {
    Write-Step 'Building Flutter Windows bundle (release)'
    Push-Location $AppDir
    try {
        & $Flutter build windows --release
        if ($LASTEXITCODE -ne 0) { throw "flutter build windows failed with exit code $LASTEXITCODE." }
    } finally {
        Pop-Location
    }
}

$BundleExe = Join-Path $BundleDir 'harmonic_bus.exe'
if (-not (Test-Path -LiteralPath $BundleExe)) {
    throw "Windows bundle missing at $BundleDir. Run without -SkipFlutter."
}
if (-not (Test-Path -LiteralPath (Join-Path $BundleDir 'hb_bridge.dll'))) {
    throw "hb_bridge.dll was not copied into $BundleDir (check app\windows\CMakeLists.txt)."
}

# --- 3. Installer --------------------------------------------------------
Write-Step 'Compiling Inno Setup installer'
New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
& $Iscc "/DRepoRoot=$RepoRoot" "/DSourceDir=$BundleDir" "/DOutputDir=$DistDir" "/DAppVersion=$AppVersion" "/DCrtDir=$CrtDir" $InstallerScript
if ($LASTEXITCODE -ne 0) { throw "ISCC failed with exit code $LASTEXITCODE." }

$SetupPath = Join-Path $DistDir 'HarmonicBus-Setup.exe'
if (-not (Test-Path -LiteralPath $SetupPath)) {
    throw "Installer was not produced at $SetupPath."
}

$sw.Stop()
$sizeMb = [Math]::Round((Get-Item -LiteralPath $SetupPath).Length / 1MB, 2)
Write-Host ''
Write-Host ("[OK] Installer: {0}" -f $SetupPath) -ForegroundColor Green
Write-Host ("[OK] Size     : {0} MB" -f $sizeMb) -ForegroundColor Green
Write-Host ("[OK] Elapsed  : {0:N1} s" -f $sw.Elapsed.TotalSeconds) -ForegroundColor Green
