<#
.SYNOPSIS
    用你自己的签名材料给 HarmonyOS HAP 签名（纯命令行，不需要打开 DevEco）。

.DESCRIPTION
    两种用法：

    1) 已有签名材料（.p12 密钥库 + .cer 证书链 + .p7b 已签名 profile）
       —— 从 DevEco Studio 导出，或华为开发者后台申请得到：

         scripts\sign-ohos.ps1 -StoreFile X:\keys\my.p12 -StorePassword *** `
                               -KeyAlias my-alias -KeyPassword *** `
                               -CertFile X:\keys\my.cer -ProfileFile X:\keys\my.p7b

    2) 没有材料，用 OHOS SDK 自带的 OpenHarmony 调试证书现生成一套
       （仅自用 / 模拟器；profile 绑定 udid，装别的设备会签名不匹配）：

         scripts\sign-ohos.ps1 -SelfSigned -DeviceUdid <设备 udid> -Debug

       也可以通过参数 -DebugKeystorePassword / -DebugKeyPassword 或环境变量
       HB_OHOS_DEBUG_KEYSTORE_PWD / HB_OHOS_DEBUG_KEY_PWD 传入调试口令；
       仅显式指定 -Debug 时才允许使用 OpenHarmony SDK 默认调试口令。

       取 udid：hdc shell bm get -u

    产物默认写到 dist\HarmonicBus-HarmonyOS-signed.hap。

.NOTES
    签名材料不要提交仓库（.gitignore 已排除 *.p12 / *.p7b / harmonyos/signature/）。
#>
[CmdletBinding(DefaultParameterSetName = 'Existing')]
param(
    # --- 方式 1：自己的材料 ---
    [Parameter(ParameterSetName = 'Existing', Mandatory = $true)]
    [string]$StoreFile,
    [Parameter(ParameterSetName = 'Existing', Mandatory = $true)]
    [string]$StorePassword,
    [Parameter(ParameterSetName = 'Existing', Mandatory = $true)]
    [string]$KeyAlias,
    [Parameter(ParameterSetName = 'Existing', Mandatory = $true)]
    [string]$KeyPassword,
    [Parameter(ParameterSetName = 'Existing', Mandatory = $true)]
    [string]$CertFile,
    [Parameter(ParameterSetName = 'Existing', Mandatory = $true)]
    [string]$ProfileFile,

    # --- 方式 2：现生成自签名材料 ---
    [Parameter(ParameterSetName = 'SelfSigned', Mandatory = $true)]
    [switch]$SelfSigned,
    # 可传多个：-DdeviceUdid a,b,c 或 -DeviceUdid @(a,b,c)。
    # debug profile 的 device-ids 是数组，把要装的设备 udid 都列上。
    [Parameter(ParameterSetName = 'SelfSigned', Mandatory = $true)]
    [string[]]$DeviceUdid,
    [Parameter(ParameterSetName = 'SelfSigned')]
    [string]$BundleName = 'xyz.haoea.harmonicbus',
    [Parameter(ParameterSetName = 'SelfSigned')]
    [string]$DebugKeystorePassword,
    [Parameter(ParameterSetName = 'SelfSigned')]
    [string]$DebugKeyPassword,
    [Parameter(ParameterSetName = 'SelfSigned')]
    [switch]$Debug,

    # --- 公共 ---
    [string]$HarmonyRoot = 'F:\HarmonyOS',
    [string]$SignAlg = 'SHA256withECDSA',
    [string]$InFile,
    [string]$OutFile
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

$RepoRoot = Split-Path -Parent $PSScriptRoot
$LibDir = Join-Path $HarmonyRoot 'DevEco Studio\sdk\default\openharmony\toolchains\lib'
$SignTool = Join-Path $LibDir 'hap-sign-tool.jar'
$DistDir = Join-Path $RepoRoot 'dist'

function Write-Step([string]$Text) {
    Write-Host "`n=== $Text ===" -ForegroundColor Cyan
}

# --- 前置检查 -------------------------------------------------------------
if (-not (Test-Path $SignTool)) {
    throw "hap-sign-tool.jar not found at $SignTool (pass -HarmonyRoot)"
}

$java = $null
foreach ($candidate in @(
        'F:\Java\jdk-21\bin\java.exe',
        (Join-Path $HarmonyRoot 'DevEco Studio\jbr\bin\java.exe'))) {
    if (Test-Path $candidate) { $java = $candidate; break }
}
if (-not $java) {
    $cmd = Get-Command java -ErrorAction SilentlyContinue
    if ($cmd) { $java = $cmd.Source }
}
if (-not $java) { throw 'No Java runtime found (need JDK 17+ to run hap-sign-tool).' }

if (-not $InFile) {
    $InFile = Join-Path $RepoRoot 'harmonyos\entry\build\default\outputs\default\entry-default-unsigned.hap'
}
if (-not (Test-Path $InFile)) {
    throw "Unsigned HAP not found at $InFile - run scripts\build-ohos.ps1 first."
}
if (-not $OutFile) {
    New-Item -ItemType Directory -Force -Path $DistDir | Out-Null
    $OutFile = Join-Path $DistDir 'HarmonicBus-HarmonyOS-signed.hap'
}

# --- 方式 2：现生成自签名材料 ---------------------------------------------
if ($SelfSigned) {
    $sdkStorePwd = if ($DebugKeystorePassword) {
        $DebugKeystorePassword
    } elseif ($env:HB_OHOS_DEBUG_KEYSTORE_PWD) {
        $env:HB_OHOS_DEBUG_KEYSTORE_PWD
    } elseif ($Debug) {
        '123456'
    } else {
        throw 'SelfSigned mode requires -DebugKeystorePassword, env HB_OHOS_DEBUG_KEYSTORE_PWD, or explicit -Debug flag to use the OHOS SDK debug default.'
    }
    $sdkKeyPwd = if ($DebugKeyPassword) {
        $DebugKeyPassword
    } elseif ($env:HB_OHOS_DEBUG_KEY_PWD) {
        $env:HB_OHOS_DEBUG_KEY_PWD
    } elseif ($Debug) {
        '123456'
    } else {
        throw 'SelfSigned mode requires -DebugKeyPassword, env HB_OHOS_DEBUG_KEY_PWD, or explicit -Debug flag to use the OHOS SDK debug default.'
    }

    Write-Step 'Generating a self-signed debug profile'

    $work = Join-Path $RepoRoot '.zcode\sign'
    New-Item -ItemType Directory -Force -Path $work | Out-Null

    $sdkP12 = Join-Path $LibDir 'OpenHarmony.p12'
    if (-not (Test-Path $sdkP12)) {
        throw "OpenHarmony.p12 not found in $LibDir - is the OHOS SDK complete?"
    }

    $tpl = Join-Path $LibDir 'UnsgnedDebugProfileTemplate.json'
    $profileJson = Join-Path $work 'profile.json'

    # 用 argv 传参而不是 here-string 插值：双引号 here-string 会在解析期展开
    # 变量，而那时 $tpl 还没赋值（StrictMode 下直接报错）。
    # 写成临时 .py 再执行：避开 here-string 与管道在 PowerShell 里的引号/展开坑。
    $pyFile = Join-Path $work 'render_profile.py'
    $pyLines = @(
        'import json, io, time, sys',
        'tpl, out, bundle, udid = sys.argv[1:5]',
        'd = json.load(io.open(tpl, encoding="utf-8"))',
        'd["bundle-info"]["bundle-name"] = bundle',
        'd["validity"]["not-before"] = int(time.time()) - 86400',
        'd["validity"]["not-after"] = int(time.time()) + 86400 * 365',
        'd["debug-info"]["device-ids"] = [u for u in udid.split(",") if u]',
        'json.dump(d, io.open(out, "w", encoding="utf-8"), ensure_ascii=False, indent=2)',
        'print("profile.json written")'
    )
    Set-Content -Path $pyFile -Value $pyLines -Encoding utf8
    $udidArg = ($DeviceUdid -join ',')
    python $pyFile $tpl $profileJson $BundleName $udidArg
    if ($LASTEXITCODE -ne 0) { throw 'failed to render profile.json' }

    Write-Step 'Signing the profile'
    $profileP7b = Join-Path $work 'profile.p7b'
    & $java -jar $SignTool sign-profile `
        -keyAlias 'openharmony application profile release' `
        -signAlg $SignAlg -mode 'localSign' `
        -profileCertFile (Join-Path $LibDir 'OpenHarmonyProfileRelease.pem') `
        -inFile $profileJson -keystoreFile $sdkP12 `
        -outFile $profileP7b -keyPwd $sdkKeyPwd -keystorePwd $sdkStorePwd
    if ($LASTEXITCODE -ne 0) { throw 'sign-profile failed' }

    Write-Step 'Building the app certificate chain'
    $rootCer = Join-Path $work 'root.cer'
    $subCer = Join-Path $work 'sub.cer'
    $keytool = Join-Path (Split-Path $java) 'keytool.exe'

    & $keytool -exportcert -alias 'openharmony application root ca' `
        -keystore $sdkP12 -storetype PKCS12 -storepass $sdkStorePwd -rfc -file $rootCer
    & $keytool -exportcert -alias 'openharmony application ca' `
        -keystore $sdkP12 -storetype PKCS12 -storepass $sdkStorePwd -rfc -file $subCer

    # sign-app 要求 certChain（单证书会报 "Profile cert must a cert chain"），
    # 且 CA 文件必须是 .cer 后缀（.pem 会报 "Not support file"）。
    $certChain = Join-Path $work 'appchain.cer'
    & $java -jar $SignTool generate-app-cert `
        -keyAlias 'openharmony application release' -keyPwd $sdkKeyPwd `
        -issuer 'C=CN,O=OpenHarmony,OU=OpenHarmony Team,CN=OpenHarmony Application CA' `
        -issuerKeyAlias 'openharmony application ca' -issuerKeyPwd $sdkKeyPwd `
        -subject 'C=CN,O=OpenHarmony,OU=OpenHarmony Team,CN=OpenHarmony Application Release' `
        -validity 365 -signAlg $SignAlg `
        -keystoreFile $sdkP12 -keystorePwd $sdkStorePwd `
        -outForm certChain -rootCaCertFile $rootCer -subCaCertFile $subCer `
        -outFile $certChain
    if ($LASTEXITCODE -ne 0) { throw 'generate-app-cert failed' }

    $StoreFile = $sdkP12
    $StorePassword = $sdkStorePwd
    $KeyAlias = 'openharmony application release'
    $KeyPassword = $sdkKeyPwd
    $CertFile = $certChain
    $ProfileFile = $profileP7b
    Write-Host "material prepared in $work"
}

# --- 签 HAP ---------------------------------------------------------------
Write-Step 'Signing HAP'
foreach ($f in @($StoreFile, $CertFile, $ProfileFile)) {
    if (-not (Test-Path $f)) { throw "signing material not found: $f" }
}

& $java -jar $SignTool sign-app `
    -keyAlias $KeyAlias -signAlg $SignAlg -mode 'localSign' `
    -appCertFile $CertFile -profileFile $ProfileFile `
    -inFile $InFile -keystoreFile $StoreFile -outFile $OutFile `
    -keyPwd $KeyPassword -keystorePwd $StorePassword
if ($LASTEXITCODE -ne 0) { throw "sign-app failed ($LASTEXITCODE)" }
if (-not (Test-Path $OutFile)) { throw "signing produced no file at $OutFile" }

$size = [math]::Round((Get-Item $OutFile).Length / 1MB, 2)
Write-Host "`n[OK] Signed HAP : $OutFile" -ForegroundColor Green
Write-Host "[OK] Size       : $size MB"
Write-Host "`nInstall: hdc install -r `"$OutFile`""
Write-Host 'Note: a self-signed profile is bound to the device udid it was made for.'
