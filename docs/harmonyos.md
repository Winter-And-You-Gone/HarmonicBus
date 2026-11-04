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

### hdc 用哪一份（容易踩的坑）

机器上通常有**两个 hdc**，版本可能不同：

| 来源 | 用途 |
|---|---|
| `F:\HarmonyOS\command-line-tools\sdk\default\openharmony\toolchains\hdc.exe` | 构建工具链自带 |
| `F:\HarmonyOS\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe` | DevEco Studio 自带 |

hdc 是 client/server：第一次调用会拉起常驻 server 并占用 **127.0.0.1:8710**。
两个版本的 server 抢同一个端口，DevEco 的「Harmony 调试连接器」发现当前 server
不是自己那套时会**杀掉并替换**，弹窗提示「hdc版本与DevEco Studio自带的版本不一致」。

**结论：装机和调试统一用 DevEco Studio 自带的那份**，避免和自己的 IDE 互杀：

```powershell
$hdc = 'F:\HarmonyOS\DevEco Studio\sdk\default\openharmony\toolchains\hdc.exe'
& $hdc list targets
```

构建（hvigorw / node / clang）仍然用 `command-line-tools`，那部分不受影响。
`scripts/build-ohos.ps1` 只用它编译，不调 hdc。

一键构建：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-ohos.ps1
```

产物：`harmonyos/entry/build/default/outputs/default/entry-default-unsigned.hap`

只改 ArkTS 时可加 `-SkipRust` 跳过 cargo。

## 2.2 签名：怎么用你自己的证书

`scripts/build-ohos.ps1` 产出的是 **unsigned** HAP，装真机前必须签名。有两条路。

### 路线 A：DevEco Studio 自动签名（最省事，推荐首次使用）

1. 用 DevEco Studio 打开 `harmonyos/` 目录
2. **登录华为账号**（File → Settings → 账号，或右上角头像）
3. Project Structure → **Signing Configs** → 勾选 *Automatically generate signature*
4. DevEco 会自动生成 `.p12` / `.cer` / `.p7b`，并把 `signingConfigs` 写进
   `harmonyos/build-profile.json5`

之后 `hvigorw assembleHap` 会直接产出**已签名**的 HAP，`scripts/build-ohos.ps1`
也一样（它内部调 hvigorw）。

> 这条路生成的是绑定你华为账号 + 设备 udid 的**调试签名**，只能装你自己的设备。
> 要上架或分发，得走路线 B 的正式证书。

### 路线 B：命令行签名（用自己的材料 / CI）

拿到 `.p12`（密钥库）+ `.cer`（证书链）+ `.p7b`（已签名 profile）后：

```powershell
scripts\sign-ohos.ps1 -StoreFile X:\keys\my.p12 -StorePassword *** `
                      -KeyAlias my-alias -KeyPassword *** `
                      -CertFile X:\keys\my.cer -ProfileFile X:\keys\my.p7b
```

产物写到 `dist\HarmonicBus-HarmonyOS-signed.hap`，安装：

```powershell
hdc install -r dist\HarmonicBus-HarmonyOS-signed.hap
```

**材料从哪来**：华为开发者后台（AppGallery Connect → 证书管理）申请发布证书
与 profile；或从 DevEco 的 Signing Configs 面板导出（它会把三个文件落在
`%USERPROFILE%\.ohos\config\` 下）。

### 路线 C：临时自签名（只给自己的设备/模拟器用）

没有账号、只想在手上这台设备跑起来：

```powershell
hdc shell bm get -u                                    # 取设备 udid
scripts\sign-ohos.ps1 -SelfSigned -DeviceUdid <udid>
```

用 OHOS SDK 自带的 OpenHarmony 调试证书现生成一套。**profile 绑定 udid**，
换设备就得重新生成；不能分发。

## 2.3 装到别人的设备：三条路

HarmonyOS 不像 Android 可以随便装 APK。能不能装，取决于 **profile 里有没有那台设备**。

两种 profile 的本质差别（看模板就能看出来）：

| | debug profile | release profile |
|---|---|---|
| 关键字段 | `debug-info.device-ids: [udid, ...]` | `app-distribution-type: os_integration` |
| 是否绑设备 | **绑**，只能装列表里的 | **不绑** |
| 适合 | 自己和少数测试机 | 分发 |

### 路线 1：把对方 udid 加进 debug profile（少量测试最快）

1. 对方设备开启开发者模式 + USB 调试，连上你的电脑
2. 取 udid：`hdc shell bm get -u`
3. 把 udid 加进 profile 重签（脚本支持多个，逗号分隔）：

```powershell
scripts\sign-ohos.ps1 -SelfSigned -DeviceUdid <udid1>,<udid2>,<udid3>
```

4. 对方装：`hdc install -r dist\HarmonicBus-HarmonyOS-signed.hap`

限制：每个 profile 的设备数有上限（华为账号下通常几十台，具体看
AppGallery Connect 当前套餐）；且每加一台都要重签。人多就不合适了。

> 用 SDK 自带的 OpenHarmony 调试证书签的包，在普通零售机上大概率仍被拒
> （证书链不被系统信任）。路线 1 真正可用的前提是：用**你自己账号**在
> AppGallery Connect 申请的调试证书，并在同一账号下注册那些 udid。

### 路线 2：发布证书 + AppGallery（正式分发）

目标：审核后任意设备都能从应用市场安装。**这是唯一能给不特定用户的路**。

#### 第 0 步：包名规则（建应用前必须确定，创建后不能改）

包名一旦在 AppGallery Connect 创建就写死，且要满足三个硬约束：

1. **不能含保留字 `harmony`** —— 会被拒：
   `应用包名中包含敏感词或者保留字符 "harmony"`
2. **不能与 Android 包名相同** —— 官方明确要求（本项目 Android 是
   `xyz.haoea.harmonicbus`）
3. **全球唯一**

本项目当前用：**`xyz.haoea.harmonicbus`**

结构是标准的**反写域名**（作者个人域名 `haoea.xyz`）：

```
xyz . haoea . harmonicbus
↑      ↑          ↑
域名后缀  组织      产品标识
```

最后一段是**产品标识**，用来区分同一发布者的不同应用。本项目各端的产品标识都是
`harmonic_bus` / `harmonicbus`，所以洿蒙这里也用它，保持一致。

> 历史坑：最初用的是 `dev.harmonicbus.harmony`，在 AppGallery 创建应用时被拒
> （含保留字 `harmony`）；中间一度改成 `dev.harmonicbus.app`，能过审但
> 最后一段 `app` 毖义。
>
> 注意区分：**`harmonic`（产品名）不是保留字，`harmony`（系统名）是**。
> `harmonicbus` 不含 `harmony` 子串，所以合规。
>
> 另：`dev.` 开头的旧包名（Android 仍在用 `xyz.haoea.harmonicbus`）
> 并不对应作者真实拥有的域名，严格说不合反写域名规范。

改包名需同时改这些地方（全仓共 3 处）：

- `harmonyos/AppScope/app.json5` → `bundleName`
- `scripts/sign-ohos.ps1` → `-BundleName` 默认值
- `docs/harmonyos.md` 本文档

改完重建后用以下命令核对两层包名一致：

```powershell
# .app 外层
python -c "import zipfile,json;z=zipfile.ZipFile(r'dist\HarmonicBus-HarmonyOS.app');print(json.loads(z.read('pack.info'))['summary']['app']['bundleName'])"
# .app 里面的 HAP
python -c "import zipfile,json,io;z=zipfile.ZipFile(r'dist\HarmonicBus-HarmonyOS.app');h=[n for n in z.namelist() if n.endswith('.hap')][0];hz=zipfile.ZipFile(io.BytesIO(z.read(h)));print(json.loads(hz.read('module.json'))['app']['bundleName'])"
```

#### 第 1 步：准备账号与实名认证

- 注册华为开发者账号（developer.huawei.com）
- 完成**企业或个人实名认证** —— 未认证账号发不了应用
- 在 AppGallery Connect 创建应用，填入包名 `xyz.haoea.harmonicbus`
  （必须与 `harmonyos/AppScope/app.json5` 完全一致，创建后不能改）

#### 第 2 步：申请发布证书与发布 Profile

AppGallery Connect → 「证书、APP ID 和 Profile」：

1. **新增证书** → 下载 `.cer`（证书链）与 `.p12`（密钥库）
2. **新增 Profile** → 选发布类型（release），绑定刚才的证书与应用
   → 得到 `.p7b`

发布 Profile 的关键字段是 `app-distribution-type`，**没有 `device-ids`**
（对比 debug Profile 有）—— 这就是不绑设备的原因。

#### 第 3 步：配置 signingConfigs 并打包

**必须用 DevEco Studio 配，命令行做不了** —— 原因见下方「密码必须是加密串」。

1. DevEco 打开 `harmonyos/` → File → Project Structure → Signing Configs
2. 取消勾选 *Automatically generate signature*（否则它会生成调试签名）
3. 手动填：Store File（`.p12`）、Store Password、Key Alias、Key Password、
   Profile File（`.p7b`）、Certpath（`.cer`）
4. DevEco 会把配置写进 `harmonyos/build-profile.json5` 的 `signingConfigs`
5. 打包：**`scripts\build-ohos.ps1 -ArmOnly`**

   `-ArmOnly` 只打 `arm64-v8a`，去掉模拟器的 `x86_64`。
   上架包从 2.41 MB 降到 1.21 MB。

   > 没加 `-ArmOnly` 也能上架，但包里会多带一份 x86_64 库（白白多一倍体积）。
   >
   > 注意一个容易踩的坑：`abiFilters` 只管 CMake 编译，**不管
   > `entry/libs/` 里的预置 `.so`**。hvigor 打包时会把 `libs/` 下所有子目录
   > 直接收进去，所以光改 `abiFilters` 没用，必须把 `libs/x86_64/`
   > 整个移走。脚本已处理（构建完会自动恢复）。

> **密码必须是加密串**（长度 ≥ 32），不是明文。直接在 json 里填明文会报
> `The length of the storePassword or keyPassword field in the signature
> configuration is less than 32`。加密由 DevEco 完成，命令行无法生成。

#### 第 4 步：上传应用市场

`scripts\build-ohos.ps1` 会产出：

- `dist\HarmonicBus-HarmonyOS.app` —— **上传用这个**
- `dist\HarmonicBus-HarmonyOS.hap` —— 单模块 HAP，本地测试用

`.app` 包里是 `entry-default.hap` + `pack.info` + `pac.json`。

AppGallery Connect → 应用信息 → 版本管理 → 上传 `.app` → 填商店信息
（截图、描述、隐私政策）→ 提交审核。

不想公开上架：用 **内部测试** 或 **邀请测试** —— 同样上传到 AppGallery，
但只对测试名单可见，不需要公开审核。

#### 常见报错

| 报错 | 含义 | 处理 |
|---|---|---|
| `storePassword ... less than 32` | 填了明文密码 | 用 DevEco 配置，不要手写 json |
| `--out-path file already existed` | `.app` 已存在 | 删掉旧产物（脚本已自动清） |
| `Task 'assembleApp' was not found` | 加了 `--mode module` | `assembleApp` 不能带 `--mode module` |
| `grant request permissions failed` | Profile 与设备不匹配 | 发布 Profile 不应绑 udid，检查是否拿错了调试 Profile |

### 路线 3：企业内部应用

需企业开发者账号。profile 的 `app-distribution-type` 改为企业分发类型，
可在企业内部 MDM/发布平台推送。个人开发者做不了。

### 一句话选择

- 只是自己和几个朋友试 → 路线 1（需要你自己账号的调试证书）
- 给不特定的人用 → 路线 2（AppGallery，不二之选）
- 企业内部 → 路线 3

### 常见报错对照

| 报错 | 含义 |
|---|---|
| `install failed due to grant request permissions failed` | profile 与设备 udid 不匹配 |
| `9568289 error code:9568347` | 证书链不被设备信任（自签名常见） |
| `The specified ability does not exist` | 包名写错（本项目是 `xyz.haoea.harmonicbus`） |

## 2.4 真机实测才暴露的两个坑（2026-11-02）

模拟器上一切正常，装到真机（MatePad 11.5"S，HarmonyOS 6.1.0）后界面能出来但
**接收模块全面失效**：状态永远「已停止」，点「启动接收」无任何反应，端口不监听。

### 坑 1：`libhb_bridge.so` 引用了 Dart VM 符号

日志（只有真机上才能看到完整原因）：

```
relocating failed: symbol not found
  dso=/data/storage/el1/bundle/libs/arm64/libhb_bridge.so
  s=Dart_InitializeApiDL
```

**原因**：`crates/hb_bridge/Cargo.toml` 把 `flutter_rust_bridge` 写成了**无条件依赖**。
它会带进 `dart-sys`，后者编译 `dart_api_dl.c` 并要求加载时存在 Dart VM 的
`Dart_InitializeApiDL` 符号。鸿蒙没有 Dart 运行时，于是 dlopen 直接失败：
`Load native module failed: @normalized:Y&&&libhb.so&`。

**为什么模拟器没事**：模拟器上用的是另一份早期构建的 HAP（那时
`entry/libs` 里的 `.so` 还是旧的）；一旦用 `build-ohos.ps1` 重建，真机必失败。

**修法**（两处，缺一不可）：

1. `Cargo.toml`：FRB 依赖改为条件依赖

```toml
[target.'cfg(not(target_env = "ohos"))'.dependencies]
flutter_rust_bridge = "=2.13.0"
```

2. `src/lib.rs`：`api` 与 `frb_generated` 也按同一条件编译

```rust
#[cfg(not(target_env = "ohos"))]
pub mod api;
#[cfg(not(target_env = "ohos"))]
mod frb_generated;
```

> 只改代码不改 `Cargo.toml` **不够**：依赖图仍会编译 `dart-sys`，构建直接报
> `cc` 找不到。两边都改完后 `libhb_bridge.so` 的 `NEEDED` 只剩
> `libohaudio.so` 和 `libc.so`。

### 坑 2：`nm_modname` 必须与库名一致

`napi_init.cpp` 里原来是 `.nm_modname = "hb_napi"`，但库文件叫 `libhb.so`。
改成 `"hb"` 后才能被 `import libhb from 'libhb.so'` 正确对上。

规则：`nm_modname` = 库文件名去掉 `lib` 前缀和 `.so` 后缀。

### 排查顺序（下次直接照这个走）

1. `hdc shell netstat -tunl | grep 4600` —— 端口没起来就是接收没启动
2. `hdc shell hilog -x | grep libhb` —— 看有无 `Load native module failed`
3. 有的话继续搜 `relocating failed`，它会直接指出缺哪个符号
4. `hdc shell uitest dumpLayout -p /tmp/l.json` —— 确认控件真实坐标和 `clickable`

> 第 4 步很重要：我一开始按截图目测坐标去点，点到了空白处，
> 误以为「界面不响应触摸」，白查了一轮。`uitest` 给出的 `bounds`
> 才是准的。

### 几个必知的坑

- `sign-app` 要求**证书链**，传单张证书会报
  `Profile cert must a cert chain` → 用 `generate-app-cert -outForm certChain`
- CA 证书文件必须是 **`.cer` 后缀**，`.pem` 会报 `Not support file`
- 签名材料**不要进仓库**：`.gitignore` 已排除 `*.p12` / `*.p7b` /
  `harmonyos/signature/`
- **PowerShell 脚本必须存成 UTF-8 带 BOM**：`scripts/*.ps1` 含中文注释，
  无 BOM 时 Windows PowerShell 5.1 会按 ANSI 读取，解析错乱并报
  `The variable '$xxx' cannot be retrieved`——看上去像变量问题，实际是编码问题。
- 自签名 HAP 的包名以 `AppScope/app.json5` 为准（本项目是
  `xyz.haoea.harmonicbus`，与 Android 的 `xyz.haoea.harmonicbus` 不同）——
  用错包名 `aa start` 会报 `The specified ability does not exist`

### 验证签名是否有效

```powershell
java -jar "<SDK>\...\lib\hap-sign-tool.jar" verify-app `
     -inFile dist\HarmonicBus-HarmonyOS-signed.hap `
     -outCertChain vc.cer -outProfile vp.p7b
# 期望：verify: Verify success
```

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


