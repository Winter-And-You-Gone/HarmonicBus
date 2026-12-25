<#
.SYNOPSIS
    Runs every quality gate for HarmonicBus in one go.

.DESCRIPTION
    Before this script the gates were typed by hand each time ("跑全门禁"), which
    meant the list lived in people's heads and drifted — the Dart formatter in
    particular was never part of it, so 26 files sat outside the project's own
    style for months. This script is the single, checkable definition.

    Stages:
      0. Version   Cargo.toml / app/pubspec.yaml / harmonyos/AppScope/app.json5
                   (三端 semver 版本号一致，忽略 pubspec +build 后缀)
      1. Rust      cargo fmt --check / clippy -D warnings / test --workspace
      2. Contract  export-ui-contract.py + gen-ui-tokens.py --check
                   (文案 zh/en 键集合对称、生成文件与 JSON 一致)
      2b. JNI      check-jni-symbols.py (Kotlin external fun ↔ Rust 导出符号)
      3. Flutter   dart format --set-exit-if-changed / flutter analyze / flutter test

    Everything here is read-only apart from `export-ui-contract.py`, which
    rewrites ui-contract/strings.*.json from the Dart source of truth (that is
    the documented direction: flutter strings.dart → JSON → ArkTS constants).

.PARAMETER SkipRust
    Skip stage 1 (useful when only ArkTS/Dart changed and the toolchain is busy).

.PARAMETER SkipFlutter
    Skip stage 3.

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\gate.ps1

.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File scripts\gate.ps1 -SkipRust
#>
[CmdletBinding()]
param(
    [switch]$SkipRust,
    [switch]$SkipFlutter,
    [switch]$SkipArkTS
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = Split-Path -Parent $PSScriptRoot
$AppDir = Join-Path $RepoRoot 'app'
$Utf8 = New-Object System.Text.UTF8Encoding($false)
[Console]::OutputEncoding = $Utf8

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

function Invoke-Step([string]$Label, [scriptblock]$Action) {
    & $Action
    if ($LASTEXITCODE -ne 0) {
        throw "GATE FAILED: $Label (exit $LASTEXITCODE)"
    }
}

# --- Environment defaults (repo convention; never overwrite the caller's) ---
if (-not $env:CARGO_HOME -and (Test-Path 'X:\cargo')) { $env:CARGO_HOME = 'X:\cargo' }
if (-not $env:RUSTUP_HOME -and (Test-Path 'X:\rustup')) { $env:RUSTUP_HOME = 'X:\rustup' }
if (-not $env:PUB_HOSTED_URL) { $env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn' }
if (-not $env:FLUTTER_STORAGE_BASE_URL) { $env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn' }
if ($env:CARGO_HOME) { Add-PathEntry (Join-Path $env:CARGO_HOME 'bin') }
Add-PathEntry 'X:\flutter\bin'

if (-not (Test-Path -LiteralPath (Join-Path $RepoRoot 'Cargo.toml'))) {
    throw "Repository root not found at $RepoRoot (Cargo.toml missing)."
}

function Get-NormalizedHash([string]$Path) {
    $raw = [System.IO.File]::ReadAllText($Path, $Utf8)
    $normalized = $raw.Replace("`r`n", "`n")
    $bytes = $Utf8.GetBytes($normalized)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
    } finally {
        $sha.Dispose()
    }
}

$started = Get-Date
Push-Location $RepoRoot
try {
    Write-Step 'Version: Cargo.toml / app/pubspec.yaml / harmonyos/AppScope/app.json5'
    $cargoToml = Get-Content -LiteralPath 'Cargo.toml' -Raw -Encoding UTF8
    $cargoVersion = $null
    if ($cargoToml -match '(?ms)\[workspace\.package\].*?^\s*version\s*=\s*"([^"]+)"') {
        $cargoVersion = $Matches[1].Trim()
    } elseif ($cargoToml -match '(?ms)\[package\].*?^\s*version\s*=\s*"([^"]+)"') {
        $cargoVersion = $Matches[1].Trim()
    }
    if (-not $cargoVersion) {
        throw 'GATE FAILED: could not parse version from Cargo.toml'
    }

    $pubspecRaw = Get-Content -LiteralPath 'app\pubspec.yaml' -Raw -Encoding UTF8
    $pubspecFull = $null
    if ($pubspecRaw -match '(?m)^version:\s*([^\s#]+)') {
        $pubspecFull = $Matches[1].Trim()
    }
    if (-not $pubspecFull) {
        throw 'GATE FAILED: could not parse version from app/pubspec.yaml'
    }
    $pubspecVersion = ($pubspecFull -split '\+')[0].Trim()

    $ohosAppJsonPath = 'harmonyos\AppScope\app.json5'
    $ohosAppJsonRaw = Get-Content -LiteralPath $ohosAppJsonPath -Raw -Encoding UTF8
    $ohosVersion = $null
    if ($ohosAppJsonRaw -match '"versionName"\s*:\s*"([^"]+)"') {
        $ohosVersion = $Matches[1].Trim()
    }
    if (-not $ohosVersion) {
        throw "GATE FAILED: could not parse versionName from $ohosAppJsonPath"
    }

    Write-Host "  Cargo.toml               : $cargoVersion"
    Write-Host "  app/pubspec.yaml         : $pubspecVersion (raw: $pubspecFull)"
    Write-Host "  harmonyos/AppScope/app.json5 : $ohosVersion"
    if (($cargoVersion -ne $pubspecVersion) -or ($cargoVersion -ne $ohosVersion)) {
        throw ("GATE FAILED: Version mismatch across platforms — Cargo.toml=$cargoVersion, app/pubspec.yaml=$pubspecVersion ($pubspecFull), harmonyos/AppScope/app.json5=$ohosVersion")
    }

    if (-not $SkipRust) {
        $Cargo = Resolve-Tool 'cargo' @('X:\cargo\bin\cargo.exe')

        Write-Step 'Rust: cargo fmt --check'
        Invoke-Step 'cargo fmt --check' { & $Cargo fmt --all -- --check }

        Write-Step 'Rust: clippy -D warnings'
        Invoke-Step 'cargo clippy' {
            & $Cargo clippy --workspace --all-targets --all-features -- -D warnings
        }

        Write-Step 'Rust: cargo test --workspace'
        Invoke-Step 'cargo test' { & $Cargo test --workspace }
    } else {
        Write-Step 'Rust: skipped (-SkipRust)'
    }

    Write-Step 'Contract: strings.dart -> ui-contract -> ArkTS/Dart tokens'
    $python = Resolve-Tool 'python' @('C:\Python312\python.exe')
    # 导出是"自愈式"重写：只看退出码的话，生成物过期时门禁照样 PASS、只留下
    # 脏工作区。对比**导出前后**的文件哈希（不能比 git status——工作区本来
    # 就可能有未提交改动）：有变化 = 生成物与 strings.dart 不同步，挡下来。
    $ContractPaths = @(
        'ui-contract\strings.zh.json',
        'ui-contract\strings.en.json',
        'harmonyos\entry\src\main\ets\common\generated\Strings.ets',
        'harmonyos\entry\src\main\ets\common\generated\Theme.ets'
    )
    $before = @{}
    foreach ($p in $ContractPaths) {
        if (Test-Path -LiteralPath $p) {
            $before[$p] = Get-NormalizedHash (Join-Path $RepoRoot $p)
        }
    }
    Invoke-Step 'export-ui-contract.py' { & $python scripts\export-ui-contract.py }
    Invoke-Step 'gen-ui-tokens.py --check' { & $python scripts\gen-ui-tokens.py --check }
    foreach ($p in $ContractPaths) {
        if ((Test-Path -LiteralPath $p) -and $before.ContainsKey($p)) {
            $after = Get-NormalizedHash (Join-Path $RepoRoot $p)
            if ($after -ne $before[$p]) {
                throw "GATE FAILED: $p 与 strings.dart 不同步（export 改写了它）。运行 scripts/export-ui-contract.py 并把生成物一并提交。"
            }
        }
    }

    # JNI 符号与 Kotlin 包名是**运行时**才解析的：不一致时 loadLibrary 照样成功，
    # 首次调用才抛 UnsatisfiedLinkError。2026-11-07 就因包名改名而漏改符号，
    # 用户授权录屏后应用直接闪退。这里静态比对两边的名字。
    Write-Step 'JNI: Kotlin external funs <-> Rust exports'
    Invoke-Step 'check-jni-symbols.py' { & $python scripts\check-jni-symbols.py }

    if (-not $SkipFlutter) {
        $Flutter = Resolve-Tool 'flutter' @('X:\flutter\bin\flutter.bat')
        $Dart = Resolve-Tool 'dart' @('X:\flutter\bin\dart.bat')

        Push-Location $AppDir
        try {
            Write-Step 'Flutter: dart format --set-exit-if-changed'
            # 生成文件 tokens.g.dart 自带 `// dart format off`，这里不会误报。
            Invoke-Step 'dart format' {
                & $Dart format --output=none --set-exit-if-changed lib test
            }

            Write-Step 'Flutter: analyze'
            Invoke-Step 'flutter analyze' { & $Flutter analyze --no-pub }

            Write-Step 'Flutter: test'
            Invoke-Step 'flutter test' { & $Flutter test --no-pub }
        } finally {
            Pop-Location
        }
    } else {
        Write-Step 'Flutter: skipped (-SkipFlutter)'
    }

    Write-Step 'ArkTS: DevEco CodeLinter'
    # 鸿蒙那边一直没有静态检查：cargo 只管 Rust，dart analyze 只管 Flutter，
    # ArkTS 靠人肉眼看。deveco-cli 的 check lint 补这个空。
    #
    # 只有 **Error** 才阻塞门禁：默认规则集里的 performance 建议（例如
    # 「优先用 @Builder 而不是自定义组件」）属于重构方向而非错误，
    # 它们会一直在那里，拿来当门禁条件只会逼着人把门禁关掉。
    #
    # 工具缺失不再静默放行：要么装 devecocli，要么显式传 -SkipArkTS 承担
    # "本轮 ArkTS 无人看" 的责任——软门禁静默跳过等于没有门禁。
    $DevecoCli = Get-Command devecocli -ErrorAction SilentlyContinue
    if ($null -eq $DevecoCli) {
        if ($SkipArkTS) {
            Write-Host '  (skipped: -SkipArkTS)' -ForegroundColor Yellow
        } else {
            throw "GATE FAILED: devecocli not installed — npm i -g @deveco/deveco-cli，或显式传 -SkipArkTS 跳过 ArkTS 门禁"
        }
    } else {
        $lintOut = & $DevecoCli.Source check lint harmonyos 2>&1 | Out-String
        $lintOut -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -Last 30 | ForEach-Object {
            Write-Host "  $_"
        }
        # 报告末行是 `Summary: Issues: N | Errors: N | Warnings: N | Suggestions: N`
        if ($lintOut -match 'Errors:\s*(\d+)') {
            $errCount = [int]$Matches[1]
            if ($errCount -gt 0) {
                throw "GATE FAILED: ArkTS lint (errors $errCount)"
            }
        }
    }
} finally {
    Pop-Location
}

$elapsed = (Get-Date) - $started
Write-Host ''
Write-Host ("ALL GATES PASSED in {0:N0}s" -f $elapsed.TotalSeconds) -ForegroundColor Green
