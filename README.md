# HarmonicBus

> **Low-latency N→1 LAN system audio mixer & streamer.**  
> Stream system audio (48 kHz / stereo / f32 PCM) from multiple Windows, Android, or HarmonyOS devices to a single receiver over your local network — listen to your PC, phone, and tablet through one pair of headphones or speakers.

把局域网内多台设备的**系统声音**汇聚到一台接收端，混音后通过同一副耳机或音箱播放。耳机只插接收端，电脑、手机与平板的声音一起听。

```text
采集端 A (Windows / Android / HarmonyOS) ─┐
采集端 B (Windows / Android / HarmonyOS) ─┼──▶ 接收端（实时混音） ──▶ 耳机 / 音箱
采集端 C (Windows / Android / HarmonyOS) ─┘
```

## 核心特性

- **N → 1 实时混音**：单台接收端支持最多 8 路采集端同时接入，支持每路独立音量调节、静音与设备勾选准入。
- **无损直传 & 低延迟**：48 kHz / 立体声 / f32le PCM 局域网直传，不经过云端；目标延迟有线 ≤ 50 ms、5 GHz Wi-Fi ≤ 90 ms。
- **弱网自适应与时钟同步**：每路独立自适应抖动缓冲、PI 时钟漂移补偿（rubato 重采样）、弱网弹性上限、轻量丢包隐藏（PLC）以及冷启动抖动记忆。
- **网络与功耗优化**：支持发送端静音 DTX 抑制、Android 动态 WifiLock 降级、DSCP EF 标记、10 ms 发送节拍、UDP 广播自动发现（含手动 IP 兜底）与断线自动重连。
- **单一软件、角色可切换**：同一应用内随时切换「采集端」或「接收端」角色，Windows / Android / HarmonyOS 三端互通。
- **局域网群组认证**：TCP 控制面支持群组 ID + HMAC-SHA256 口令挑战-应答认证，防止同网段误连。

## 下载与平台支持

前往 [GitHub Releases](https://github.com/Winter-And-You-Gone/HarmonicBus/releases) 下载对应平台的预发布版本（Prerelease）：

| 平台 | 系统要求 | 发行说明 |
|---|---|---|
| **Windows** (x64) | Windows 10 1809+ / Windows 11 | Releases 提供安装程序 `HarmonicBus-Setup.exe` |
| **Android** (arm64-v8a / armeabi-v7a / x86_64) | Android 10 (API 29)+ | Releases 提供安装包 `HarmonicBus-Android.apk` |
| **HarmonyOS NEXT** | HarmonyOS NEXT（源码工程目标 API 26） | **不随 Release 提供预编译包**，需使用 DevEco Studio 自行构建与签名（见 [docs/harmonyos.md](docs/harmonyos.md)） |

> **安装提示**：当前预发布版本的 Windows 安装包尚未购买商业代码签名证书，SmartScreen 提示时需选择「更多信息 → 仍要运行」；Android 采集端需要系统屏幕/音频采集授权，接收端后台保活建议关闭系统省电限制。

## 快速上手

1. **启动接收端**：在连接耳机或音箱的设备上打开 HarmonicBus → 切换到 **接收端** → 点击 **启动接收**。
2. **连接采集端**：在需要发送声音的设备上打开 HarmonicBus → 切换到 **采集端** → 在「自动发现」列表选择目标接收端（或手动输入接收端局域网 IP）→ 点击 **开始发送**。
3. **调节混音**：在接收端混音台为各路设备单独调节音量、静音或勾选允许接入的设备。

### 网络与防火墙

- **Windows 安装包默认已自动放行** **TCP 46000**（控制面）、**UDP 46001**（音频面）、**UDP 46002**（局域网发现与设备播报）——安装时静默写入入站规则，无需手动操作。
- 仅在非管理员安装（「仅为我安装」）、便携运行或第三方安全软件拦截时，才需手动放行上述端口（或以管理员运行 `scripts\diagnose.ps1 -Fix`）。
- Android / HarmonyOS 端无需配置桌面端入站防火墙。
- 接收端建议接入有线网络或 5 GHz Wi-Fi，输出优先使用有线耳机（蓝牙耳机通常会额外叠加 100 ms 以上延迟）。
- 跨 VLAN 或存在 AP 隔离时，自动发现不可用，请直接使用「手动输入 IP」。详细排查见 [用户手册](docs/user-guide.md)。

## 架构与目录结构

音频处理与会话状态机全部位于无 I/O 的 Rust 核心库中，UI 层仅负责控制与状态展示，音频数据不经过 UI 线程。

```text
├── crates/
│   ├── hb_core           # 纯逻辑状态机：包编解码、自适应抖动缓冲、PI 漂移重采样、混音、PLC、DTX
│   ├── hb_net            # 网络 I/O：TCP 控制面（HMAC 认证）、UDP 音频面（DSCP EF）、广播发现、重连
│   ├── hb_audio_win      # Windows WASAPI loopback 采集与播放
│   ├── hb_audio_android  # Android Oboe 播放后端（采集由 Kotlin MediaProjection/AudioRecord 经 JNI 注入）
│   ├── hb_audio_ohos     # HarmonyOS OHAudio 播放后端
│   ├── hb_bridge         # Flutter (flutter_rust_bridge) / Android JNI / HarmonyOS C ABI 会话桥接
│   └── hb_host           # 命令行宿主与本地回环装配
├── app/                  # Flutter 客户端（Windows + Android）
├── harmonyos/            # HarmonyOS NEXT 原生 ArkTS + NAPI 客户端
├── ui-contract/          # Flutter 与 HarmonyOS 共享的文案与设计 Token 契约
├── scripts/              # 构建、打包、契约同步与质量门禁脚本
└── docs/                 # 架构、协议、延迟预算、用户手册等文档
```

## 从源码构建

### 基础环境

- **Rust**：stable（edition 2024），含 `rustfmt` 与 `clippy`
- **Flutter**：stable SDK（Windows 桌面构建需 Visual Studio C++ 构建工具；Android 需 Android SDK / NDK 与 `cargo-ndk`）
- **Python 3.12+**：用于 UI 契约同步与 JNI 符号静态校验
- **Inno Setup 6**（可选）：用于生成 Windows 安装包
- **DevEco Studio**（可选）：用于构建与签名 HarmonyOS NEXT 客户端

### 常用命令

```bash
# 运行 Rust 核心格式化、静态检查与单元测试
cargo fmt --all -- --check
cargo clippy --workspace --all-targets --all-features -- -D warnings
cargo test --workspace

# 运行 Flutter 测试与静态分析
cd app
dart format --output=none --set-exit-if-changed lib test
flutter analyze
flutter test
```

Windows 环境下也可使用仓库自带的一键构建与门禁脚本（详情见 [scripts/README.md](scripts/README.md)）：

```powershell
# 运行全量质量门禁（不含鸿蒙端时可附加 -SkipArkTS）
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\gate.ps1 -SkipArkTS

# 打包 Windows 安装包与 Android APK（产物输出到 dist\）
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-windows.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-android.ps1
```

## 已知限制

- **局域网信任模型**：TCP 控制面支持群组 ID + HMAC-SHA256 口令认证；UDP 音频流当前为明文传输，**仅建议在可信局域网内使用**。
- **采样率固定**：v1 协议全链路固定 48 kHz / 立体声 / f32le PCM。
- **移动端后台保活**：Android 接收端锁屏保活仍受不同厂商省电策略影响，建议将应用加入电池优化白名单。

## 相关文档

- [用户手册](docs/user-guide.md)
- [架构与分层](docs/architecture.md)
- [线协议 v1](docs/protocol.md)
- [引擎 API 与线程契约](docs/ffi.md)
- [延迟预算](docs/latency-budget.md)
- [HarmonyOS 构建与签名说明](docs/harmonyos.md)

## 开源协议

本项目采用 **[MIT + NO CLAUDE License (MITNC-1.0)](LICENSE)**（`SPDX-License-Identifier: LicenseRef-MITNC-1.0`）发布。完整条款见 [LICENSE](LICENSE)。
