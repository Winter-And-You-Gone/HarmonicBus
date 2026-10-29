# HarmonicBus 鸿蒙（HarmonyOS NEXT）适配

本文说明鸿蒙端的形态、构建方式、和 Windows/Android 的差异，以及真机验收步骤。

> 结论先行：鸿蒙端是**原生 ArkTS 应用 + Rust 核心 `libhb_bridge.so`**，不是 Flutter。
> 音频链路与 Windows/Android 共用同一套 `hb_core`/`hb_net`（协议、群组、抖动缓冲、
> 混音完全相同），所以三类设备可以在同一局域网、同一群组里互通。

## 1. 为什么不是 Flutter

Flutter 官方引擎不含 OHOS 目标；社区 fork（flutter-ohos）需要独立的引擎与工具链，
且与本仓库已固定的 Flutter 3.47 版本强绑定，维护成本高于收益。鸿蒙端的 UI 需求
（三个页面、几组状态）用 ArkTS 声明式 UI 直接写更小、更稳，也天然获得系统能力：

| 能力 | Windows | Android | HarmonyOS |
|---|---|---|---|
| 系统声音采集 | WASAPI loopback（Rust） | AudioPlaybackCapture（Kotlin → JNI） | `OH_AVScreenCapture` 内录（C++ → C ABI） |
| 播放 | WASAPI（Rust） | Oboe（Rust） | OHAudio（Rust） |
| UI | Flutter | Flutter | ArkTS 原生 |
| 控制/统计通道 | flutter_rust_bridge | flutter_rust_bridge | 扁平 C ABI + NAPI shim |

**音频始终不经过 UI 层**（docs/architecture.md 铁律）：鸿蒙端 PCM 从
`OH_AVScreenCapture` 回调直接写入 Rust 的 SPSC 环，播放回调直接在 Rust 内驱动
`ReceiverRt::mix_into`；ArkTS 只拿 1 Hz 的 JSON 快照。

## 2. 目录结构

```
harmonyos/
├── AppScope/                       应用级配置（bundleName/版本/图标）
├── entry/
│   ├── build-profile.json5         模块构建配置（含 externalNativeOptions）
│   ├── libs/arm64-v8a/
│   │   └── libhb_bridge.so         构建时由 cargo 产出并复制（勿手改）
│   └── src/main/
│       ├── module.json5            权限、Ability、页面入口
│       ├── cpp/
│       │   ├── napi_init.cpp       NAPI 注册 + C ABI 转发
│       │   ├── capture.cpp         AVScreenCapture 系统内录宿主
│       │   ├── CMakeLists.txt      链接 Rust 核心 + OHAudio + AVScreenCapture
│       │   └── types/libhb/        ArkTS 类型声明（index.d.ts）
│       └── ets/
│           ├── entryability/       UIAbility 入口
│           ├── pages/Index.ets     底部导航外壳：采集端 / 接收端 / 设置
│           ├── common/Widgets.ets    共享控件（卡片/按钮/输入框/徽章/提示条/分段）
│           └── common/NativeCore.ets  原生句柄的 TypeScript 封装
├── hvigor/hvigor-config.json5
└── build-profile.json5             产品配置
```

Rust 侧对应新增：

- `crates/hb_audio_ohos`：OHAudio 播放后端（`open_default_output`，与 WASAPI/Oboe 同
  一 pull 契约）。
- `crates/hb_bridge/src/ohos_api.rs`：`hb_receiver_*` / `hb_sender_*` /
  `hb_discovery_*` / `hb_diagnostics` 等 C 导出，快照以 JSON 返回。
- `crates/hb_bridge/src/session/ohos_feed.rs`：PCM 环的 attach/push/detach 三个 C 函数。

## 3. 构建

前置：

- Rust 目标：`rustup target add aarch64-unknown-linux-ohos`
  （本机已装；国内网络可用 `RUSTUP_DIST_SERVER=https://rsproxy.cn`）
- DevEco Studio 命令行工具：`F:\HarmonyOS\command-line-tools`（含 SDK 6.0.1 / API 21）
- 仓库根 `.cargo/config.toml` 已指向该 SDK 的 `clang.exe` 与 sysroot

一键构建：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-ohos.ps1
```

产物：`harmonyos/entry/build/default/outputs/default/entry-default-unsigned.hap`

只改 ArkTS 时可加 `-SkipRust` 跳过 cargo。

> 签名：命令行产出的是 **unsigned** HAP。装真机前需在 DevEco Studio
> 里配置自动签名（Project Structure → Signing Configs → Automatically generate
> signature），或用 `hstack` 手动签名。签名证书与账号绑定，不进仓库。

## 3.1 UI 与 Flutter 端的一致性

鸿蒙 UI 不是"另起一套"，而是与 Flutter 端共享一份**跨端 UI 契约**（详见
[ui-contract.md](ui-contract.md)）：

| 项目 | 来源 | 说明 |
|---|---|---|
| 全部用户可见文案（100 条，中/英） | `ui-contract/strings.*.json` ← 从 Flutter `strings.dart` 导出 | 鸿蒙端**零硬编码文案** |
| 配色 / 间距 / 圆角 / 字号 / 控件尺寸 / 电平表参数 | `ui-contract/tokens.json` | 两端读同一份数值（Flutter 也由它生成） |
| 生成方式 | `scripts/gen-ui-tokens.py` | 产出 `common/generated/{Strings,Theme}.ets` 与 Flutter 的 `theme/generated/tokens.g.dart` |

构建脚本 `scripts/build-ohos.ps1` 会在编译前跑一次校验：zh/en 键集合必须完全一致、
生成文件必须是最新的，否则直接失败——这样"一端改了文案另一端忘了"不会再发生。

已按 Flutter 对齐的组件：

- **状态徽章**（`StatusBadge`）：ok/warn/bad/info/neutral 五档语义色
- **电平条**（`LevelBarView` + `LevelMeter`）：-60..0 dBFS 归一化、攻快释慢
  （0.55 / 0.18）、峰值保持约 1 s，系数来自 tokens
- **5 分钟指标折线图**（`MetricsChart`）：RTT + 抖动水位双线、目标水位虚线，
  300 点 @1 Hz，纯 Canvas 无图表依赖
- **诊断面板**：mDNS/广播健康度、本机网卡、会话状态，可刷新/复制
- **内存诊断日志**（`DiagnosticsLog`）：每秒一行，`dt` 超 1.2 s 标 `!!GAP`
  以区分"系统冻结"与"网络抖动"，固定 240 行环形缓冲

## 4. 与其它平台的行为差异

| 项目 | 说明 |
|---|---|
| 采集来源 | `OH_AVScreenCapture` 的**系统内录**（`OH_ALL_PLAYBACK`）= 设备正在播放的声音。首次启动会弹系统授权框；用户拒绝则采不到声音（UI 显示采集块计数不增长）。麦克风不会被采集。 |
| 采集格式 | 系统给 S16LE；C++ 宿主转成 f32 后入环（48 kHz 立体声）。采样率不符会拒绝而不是重采样——静默重采样会掩盖配置错误。 |
| 后台保活 | 已申请 `KEEP_BACKGROUND_RUNNING`。长时间后台播放/采集建议在系统设置里把应用加入电池白名单（与 Android 同理，厂商策略可能更激进）。 |
| 发现 | 与其它平台完全一致：mDNS（`_harmonicbus._tcp`）+ UDP 46002 广播兜底，按群组 gid 隔离。 |
| 群组 | 与其它平台完全一致（协议 §0.0/§1）；设置页可填群组名与口令。 |
| 蓝牙/路由 | 输出路由完全交给系统（OHAudio 跟随默认音频设备），不做蓝牙延迟告警。 |

## 5. 真机验收（需 HarmonyOS NEXT 真机）

构建并签名安装后，按 `docs/manual-test-checklist.md` 的 **M-26** 执行。要点：

1. **接收端**：另一台设备（Windows/Android/鸿蒙）当采集端，加入同一群组 →
   鸿蒙端应出现来源卡片并出声；拖动/静音生效。
2. **采集端**：在鸿蒙上选接收端 → 开始发送 → 系统弹出录屏/内录授权（允许）→
   接收端出现来源并出声；设置页诊断信息里 `chunks` 应持续增长。
3. **群组隔离**：接收端设为「客厅」组，鸿蒙采集端留空群组 → 自动发现列表为空，
   手动输入 IP 应提示 group mismatch。改回同组即恢复。
4. **口令**：接收端设口令，鸿蒙端填错 → 提示拒绝；填对 → 连接成功。
5. **延迟**：有线/5 GHz Wi-Fi 下用 `hb_host selftest --live` 或对端 PROBE 脉冲测量，
   目标与 Windows/Android 一致（有线 ≤50 ms、5G Wi-Fi ≤90 ms）。

## 6. 已知限制

- 仅 arm64-v8a（`abiFilters`）；x86_64 模拟器未配置（OHOS 模拟器需要 x86_64 目标
  与对应 OHAudio 库，当前工具链未验证）。
- 未做前台服务常驻通知（鸿蒙的长时任务需申请 `backgroundTaskManager` 长时任务类型，
  与 Android 的 foreground service 不是同一套 API）；当前依赖系统对音频应用的后台策略。
- `OH_AVScreenCapture` 的授权弹窗每次冷启动都会出现（系统行为，不可绕过）。
- 图表按 1 Hz 快照重绘（与数据同频）；Flutter 端用 20 fps 定时器平滑电平条，
  鸿蒙端改为随快照步进以省电——观感略"跳"但有攻放系数补偿。
- 未实现：蓝牙输出告警、CSV 落盘日志、托盘/长时任务通知（Flutter 端有，鸿蒙端待补）。
- 群组口令与其它平台一样是**准入**而非加密：音频仍为明文 UDP。


