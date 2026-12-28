# 构建与打包指引

本目录存放 HarmonyBus 的发布构建脚本。面向用户的使用说明见 [`../docs/user-guide.md`](../docs/user-guide.md)。

## 环境要求

| 工具 | 版本 / 位置（本仓库约定） |
|---|---|
| Rust | stable，`X:\rustup` + `X:\cargo` |
| Flutter | 3.47.x（stable），`X:\flutter` |
| Visual Studio | 2022 Build Tools（含 Windows 10 SDK），C++ 桌面开发负载 |
| Inno Setup | 6.7.3，`X:\InnoSetup` |
| JDK | 21，`F:\Java\jdk-21` |
| Android SDK | `F:\Android\sdk`（platform-tools、build-tools） |
| Android NDK | `X:\NDK\ndk\30.0.16248370` |
| cargo-ndk | 4.x（`cargo install cargo-ndk --root X:\cargo`） |

首次配置开发机可执行 `scripts\set-env.ps1` 持久化环境变量（幂等）。脚本本身也会在变量缺失时自动探测上述路径。

安装打包工具（Inno Setup 6.7.3）：

```powershell
# 官方安装包：https://jrsoftware.org/isdl.php （innosetup-6.7.3.exe）
# 静默安装到 X 盘（/DIR 由 Inno Setup 安装器自身支持）：
#   innosetup-6.7.3.exe /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR=X:\InnoSetup
# 也可用 winget（使用同一官方发布包）：winget install --id JRSoftware.InnoSetup --silent
cargo install cargo-ndk --root X:\cargo
```

`build-windows.ps1` 会依次在 `X:\InnoSetup\ISCC.exe`、Program Files（x86/x64）的 Inno Setup 6 目录中查找 ISCC。

Rust 目标：

```bat
rustup target add aarch64-linux-android armv7-linux-androideabi x86_64-linux-android
```

## 质量门禁（提交前跑这一个）

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\gate.ps1
```

一条命令跑完所有门禁，失败即非零退出：

| 阶段 | 命令 |
|---|---|
| Rust | `cargo fmt --all -- --check` / `cargo clippy --workspace --all-targets -- -D warnings` / `cargo test --workspace` |
| 跨端契约 | `python scripts\export-ui-contract.py`（strings.dart → JSON）/ `python scripts\gen-ui-tokens.py --check`（生成文件必须最新） |
| Flutter | `dart format --output=none --set-exit-if-changed lib test` / `flutter analyze` / `flutter test` |

- `-SkipRust`：只跑契约 + Flutter（改 UI/文案时够用）
- `-SkipFlutter`：只跑 Rust + 契约
- **`dart format` 已入门禁**：仓库历史上没有格式化检查，导致代码停留在旧换行风格（见提交 `31c5ab5`）。生成的 `tokens.g.dart` 自带 `// dart format off`，不会被误报。
- 构建脚本（`build-windows.ps1` / `build-android.ps1` / `build-ohos.ps1`）只负责打包，不含门禁；发布前先跑 `gate.ps1` 再打包。
## Windows 安装包

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-windows.ps1
```

脚本依次执行：

1. `cargo build --release`（工作区；产出 `target\release\hb_bridge.dll`；若 `hb_host.exe` 被运行中的 soak 占用，自动降级为只构建 `hb_bridge`）
2. `flutter build windows --release`（`app\`；CMake 会把 `hb_bridge.dll` 装进 bundle）
3. `ISCC scripts\installer.iss`（中文安装界面；开始菜单 + 可选桌面快捷方式 + 卸载项）

产物：`dist\HarmonicBus-Setup.exe`。

可选参数：

- `-SkipRust`：复用已有 `target\release`，只重打 Flutter 与安装包
- `-SkipFlutter`：复用已有 `app\build\windows\x64\runner\Release`

安装包信息：

- AppId 固定为 `{E395DF7E-62AB-4CF1-A686-F2D661F27868}`，升级安装会覆盖旧版本
- 最低系统 Windows 10 1809 x64；需要管理员权限（可切换为当前用户安装）
- 中文语言文件来自 Inno Setup 官方仓库，随仓库放在 `scripts\innosetup\ChineseSimplified.isl`
- 自动从 Visual Studio 安装目录收集 x64 VC++ 运行库（`msvcp140.dll` / `vcruntime140.dll` / `vcruntime140_1.dll`）并随包部署，目标机无需预装 VC++ Redistributable；找不到时构建会警告
- 未做 Authenticode 签名；正式发布可配置 Inno Setup `SignTool` 后重新编译

## Android APK

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-android.ps1
```

脚本依次执行：

1. `cargo ndk -P 29 -t arm64-v8a -t armeabi-v7a -t x86_64 -o app\android\app\src\main\jniLibs build --release -p hb_bridge`
   —— 三个 ABI 的 `libhb_bridge.so` 写入 `jniLibs\<abi>\`（通过 `cargo ndk` 子命令调用；直接跑 `cargo-ndk.exe` 会被拒绝）
2. 把 NDK 的 `libc++_shared.so` 复制进每个 ABI 目录（Oboe 是 C++，`libhb_bridge.so` 的动态依赖；缺失时手机上 `dlopen` 报 `cannot locate symbol "__cxa_pure_virtual"`）
3. `flutter build apk --release`（fat APK，含全部三个 ABI）
4. 复制到 `dist\HarmonicBus-Android.apk`

可选参数：`-SkipRust`（复用现有 `.so`）、`-SkipApk`（只重建 native 库）。

`jniLibs\` 与 `dist\` 都在 `.gitignore` 中；`.so` 与 APK 是构建产物，不入库。

## Android release 签名

Gradle 从 `app\android\key.properties` 读取签名配置：

```properties
storePassword=...
keyPassword=...
keyAlias=harmonicbus
storeFile=X:/keys/harmonicbus-release.jks
```

- `key.properties` 与 keystore 均**不得提交**（`.gitignore` 已排除 `app/android/key.properties`、`*.jks`、`*.keystore`）。
- 开发机上的 `X:\keys\harmonicbus-release.jks` 是占位证书，口令为 `HarmonicBus-Placeholder-2026`，仅用于本机构建/自测。
- 占位证书可用以下命令重建（仓库外，勿入库）：

  ```bat
  mkdir X:\keys
  "%JAVA_HOME%\bin\keytool.exe" -genkeypair -v -keystore X:\keys\harmonicbus-release.jks ^
    -storetype PKCS12 -keyalg RSA -keysize 2048 -validity 10000 -alias harmonicbus ^
    -dname "CN=HarmonicBus Placeholder, OU=Development, O=HarmonicBus, L=Local, ST=Local, C=CN" ^
    -storepass HarmonicBus-Placeholder-2026 -keypass HarmonicBus-Placeholder-2026
  ```
- 缺少 `key.properties` 时 Gradle 会退回到 debug 证书并在日志中告警；这种 APK 不能分发。

正式发布替换自有证书的完整步骤（含 `keytool` 命令、`apksigner` 验证、换签导致必须卸载重装的注意事项）见
[`../docs/user-guide.md` 第 10 节](../docs/user-guide.md#10-发布者附录替换正式签名证书)。

## 产物清单

| 文件 | 说明 |
|---|---|
| `dist\HarmonicBus-Setup.exe` | Windows 安装包（中文向导、快捷方式、卸载；安装时自动写入防火墙入站规则） |
| `dist\HarmonicBus-Android.apk` | Android fat APK（arm64-v8a / armeabi-v7a / x86_64） |

两者都由本目录脚本生成，可随时删除后重建。Windows 安装器在 `installer.iss` 的 `[Code]` 里用 `netsh` 自动添加 TCP 46000 / UDP 46001 / UDP 46002 入站规则（`profile=any`），升级时先删后加避免重复并清理旧版残留的 `HarmonicBus mDNS 5353` 规则，卸载时删除；非管理员安装失败会被忽略，届时可用 `diagnose.ps1 -Fix` 补齐。

## 连接诊断（真机联调先用它）

接收端电脑上执行（只读，不需要管理员）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\diagnose.ps1
```

会打印网络位置、全部 IPv4（用于挑选与手机同网段的那个地址）、默认路由、46000/46001/46002 监听状态、HarmonicBus 相关防火墙规则，以及手机侧逐条核对清单。确认要放行时用管理员终端执行：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\diagnose.ps1 -Fix
```

`-Fix` 会添加入站放行规则（TCP 46000、UDP 46001/46002，全部网络位置——音频链路无加密，只应在可信局域网使用）。

手机一直显示「连接中」时，按脚本第 3 节的 IP 列表核对：手机 Wi-Fi 详情里的 IP 前三段必须与 PC 的某个 IPv4 相同；不要使用 Hyper-V/VirtualBox 网卡的地址，也不要跨访客网络/AP 隔离。

## 常见构建问题

- **`hb_bridge.dll not found`**：先执行 `cargo build --release`，或让 `build-windows.ps1` 完成第一步；不要单独跑 `flutter build windows`。
- **`cargo build` 报 `failed to remove ... hb_host.exe`（拒绝访问）**：`hb_host.exe` 正在运行（例如同时在跑 `selftest --soak`）。安装包只需要 `hb_bridge.dll`，脚本检测到该进程时会自动降级为 `cargo build --release -p hb_bridge` 并继续；若要连 `hb_host` 一起更新，先结束该进程。
- **`flutter build apk` 报 `No Android SDK found`**：环境里有指向已删除目录的旧 `ANDROID_HOME`（如 `F:\Jetbrains\Android SDK`）。脚本会自动丢弃它并回退到 `F:\Android\sdk`；若仍报错，检查 `scripts\set-env.ps1` 是否已执行。
- **`cargo ndk` 报 `This binary may only be called via cargo ndk`**：必须通过 `cargo ndk ...` 子命令调用，不要直接执行 `cargo-ndk.exe`（脚本已正确处理）。
- **`flutter build apk` 报 NDK 版本不符**：确认 `ANDROID_NDK_ROOT` 指向 `X:\NDK\ndk\30.0.16248370`，Flutter 会读取 `flutter.ndkVersion`。
- **Gradle 下载慢/失败**：设置 `GRADLE_USER_HOME=X:\gradle`，并使用 `PUB_HOSTED_URL` / `FLUTTER_STORAGE_BASE_URL` 镜像（`set-env.ps1` 已配置）。
- **ISCC 未找到**：安装 Inno Setup 6.7+ 到 `X:\InnoSetup`，或把 `ISCC.exe` 加入 PATH。
- **安装到干净机器后报缺少 `VCRUNTIME140.dll`**：说明打包时没找到 Visual Studio 的 x64 CRT（构建日志里有 VC runtime 警告）。装 Visual Studio 2022 Build Tools 的 C++ 工具链后重新构建，或让目标机预装 Microsoft Visual C++ 2015-2022 Redistributable (x64)。

