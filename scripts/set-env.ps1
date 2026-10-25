# HarmonicBus 开发机环境变量（用户级持久化）
# 布局约定（用户指定）：安卓 SDK→F:\Android，NDK→X:\NDK，Flutter→X:\flutter，其余工具→X 盘独立目录
# 幂等：重复执行无副作用。

$vars = @{
    ANDROID_HOME         = 'F:\Android\sdk'
    ANDROID_SDK_ROOT     = 'F:\Android\sdk'
    ANDROID_NDK_ROOT     = 'X:\NDK\ndk\30.0.16248370'
    RUSTUP_HOME          = 'X:\rustup'
    CARGO_HOME           = 'X:\cargo'
    GRADLE_USER_HOME     = 'X:\gradle'
    PUB_CACHE            = 'X:\pub-cache'
    PUB_HOSTED_URL       = 'https://pub.flutter-io.cn'
    FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn'
}
foreach ($k in $vars.Keys) {
    [Environment]::SetEnvironmentVariable($k, $vars[$k], 'User')
    Write-Host "$k = $($vars[$k])"
}

# PATH：追加缺失项；清掉指向不存在目录的旧安卓条目
$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
$entries = $userPath -split ';' | Where-Object { $_ -ne '' }
$entries = $entries | Where-Object { -not ($_ -like 'F:\Jetbrains\Android SDK*') }  # 陈旧 ANDROID_HOME 残留
foreach ($add in @('X:\cargo\bin', 'X:\flutter\bin', 'F:\Android\sdk\platform-tools')) {
    if (-not ($entries | Where-Object { $_ -ieq $add })) { $entries += $add }
}
[Environment]::SetEnvironmentVariable('Path', ($entries -join ';'), 'User')
Write-Host "PATH 已更新（新增缺失项、移除失效安卓条目）"
