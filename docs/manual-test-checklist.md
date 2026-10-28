# 人工实测清单（需真机/人耳，子 Agent 追加、总指挥汇总、用户执行）

> 规则：每项写清【设备/前置/步骤/预期】。做完打勾并记日期。任何人不得宣称下面的项"已验证"除非有用户签字记录。

## M-1 抖音内录可行性（第 4 期前置，最高优先级）

- 设备：任一 Android 10+ 真机（A/B 之一）
- 前置：安装任一支持"内部声音"的录屏 App
- 步骤：开录屏（选内录）→ 播放抖音视频 10 秒 → 停止，回放录屏
- 预期：录屏回放能听到抖音声音 → AudioPlaybackCapture 可采抖音 → 安卓采集端成立
- 若失败：录不到（抖音 opt-out）→ 安卓端对抖音场景改走"蓝牙发射器→电脑接收"硬件方案，软件侧文档说明

## M-2 Windows→Windows 有线延迟验收（第 2 期出口）

- 设备：两台 Windows 机器 + 网线同交换机；或单机双网卡自环（仅作冒烟）
- 步骤：
  1. 单机基准（读端到端毫秒中位数）：`hb_host.exe selftest --live`，连跑 3 次（约 10s/次，可闻咔声属预期；先把系统音量调低）
  2. 两机功能/长稳：接收机 `hb_host.exe receiver --jitter wired`；采集机 `hb_host.exe sender --peer <接收端IP> --probe-every 80`；观察接收端 1Hz 统计的水位/RTT/underruns，连续 1 小时
  3. 端到端听感：采集机播放节拍器，接收端有线耳机对齐，记录主观量级
- 预期：`selftest --live` 中位数约 30-60ms；两机 1 小时 underruns=0、无爆音；两机 CLI 不直接打印 p50/p99，以听感 + 接收端统计为准（旧清单里的 `hb_host bench` 子命令不存在，已修正）

## M-3 双源混音听感（第 2 期出口）

- 设备：两台发送机（放不同音乐）+ 一台接收机 + **有线**耳机
- 预期：两路同时可听、独立音量/静音有效、拖动增益无爆音

## M-4 Android→Windows 5GHz WiFi 延迟验收（第 4 期出口）

- 设备：安卓手机（5GHz WiFi）→ Windows 接收机；路由器 5G SSID 独立
- 步骤：手机采集端开始发送（系统授权框点「立即开始」）→ Windows 接收端启动接收；播放节拍器/视频对齐听感；保持发送，手机锁屏 5 分钟再亮屏
- 预期：亮屏状态主观延迟 ≤90ms（以节拍对齐 + 接收端 RTT/水位为准，CLI/App 不直接打印 p50）；锁屏期间（前台服务 + WifiLock 生效）不断流

## M-5 长稳 soak（第 5 期出口）

- 8 路（或设备允许的最大路数）× 8 小时
- 预期：无崩溃、接收端内存无增长趋势、无累计性漂移

## M-6 WASAPI 音频层（第 1 期 Agent A，hb_audio_win）

自动化冒烟：`cargo test -p hb_audio_win --release -- --ignored --nocapture live_loopback_smoke`
（默认输出放方波 + loopback 回收 1.5s，验证包流、格式、时间戳单调、drop 干净退出；本开发机已于实现当日跑通：154 chunks / bad=false。以下为人耳/真机项。）

### M-6.1 采集内容正确性（人耳）
- 设备：本机任意默认输出设备 + 有线耳机
- 步骤：播放音乐/视频，用 `start_loopback_capture` 采集并回放录到的 PCM（或接入第 2 期接收端直播）
- 预期：回收音频与源内容一致、无爆音/咔哒/恒定直流偏移；停止采集后句柄 drop ≤ 100ms

### M-6.2 系统静音期行为
- 设备：本机默认输出
- 步骤：开启采集后**不播放任何声音**持续 5 分钟，随后突然播放音乐
- 预期：静音期间流不断（合成静音包）、无 CPU 自旋（任务管理器观察采集线程 <1%）；恢复播放后 100ms 内出现真实数据；全程时间戳单调（bad=false 口径）

### M-6.3 非 48kHz 设备的线性重采样
- 设备：可把默认格式设为 44.1kHz 的声卡（控制面板 → 声音 → 属性 → 高级）
- 步骤：44.1kHz 下播放 15kHz 正弦 + 音乐，采集并回放
- 预期：无崩溃、时长比例正确（~1.088×）；已知局限：线性插值重采样对 >20kHz 附近有混叠、听感高频略闷——记录实际听感

### M-6.4 多声道混音格式
- 设备：可设 5.1/7.1 输出的声卡
- 步骤：设置 6 声道默认格式后播放环绕声测试音
- 预期：仅前左右声道被采集（FC/LFE/环绕不计入），听感为主声道内容正确

### M-6.5 播放小周期与稳定性
- 设备：本机默认输出（非蓝牙）
- 步骤：`open_default_output` + pull 填正弦，播放 10 分钟；若能抓 WASAPI 日志/ETW 记录实际周期
- 预期：IAudioClient3 小周期生效（若设备支持，period < 5ms）；连续播放无爆音、无 underrun 噪声；回退默认周期的设备同样平稳

### M-6.6 设备热插拔/切换（v1 无自动恢复，确认优雅降级）
- 设备：USB 声卡或蓝牙耳机
- 步骤：采集/播放运行中，将默认输出切到另一设备 / 拔掉当前设备
- 预期：流**优雅结束**（工作线程退出、句柄 drop 正常），进程不崩溃、不卡死；UI/上层可重开（记录实际错误表现）

### M-6.7 蓝牙输出特性记录
- 设备：蓝牙耳机（SBC/AAC）
- 步骤：作为默认输出跑播放 + loopback 冒烟
- 预期：能工作但延迟大（编码缓冲 100ms+）；记录实测周期与冒烟 chunk 率，供 latency-budget 修正

### M-6.8 s16 混音格式路径
- 设备：老声卡/虚拟声卡（混音格式为 16-bit PCM 的场景；无此设备可跳过并注明）
- 步骤：强制 s16 混音格式后跑采集冒烟
- 预期：正常出数（s16→f32 转换路径）；电平与 f32 路径一致

## M-7 hb_host selftest --live（第 2 期装配，真机回路延迟基准）

- 设备：本机默认输出 + 有线耳机（先把系统音量调低；采集端=同一台机的 loopback）
- 前置：`cargo build --release -p hb_host`
- 步骤：`./target/release/hb_host.exe selftest --live`（约 10s，每 200ms 一个 -12dB PROBE 脉冲，可闻"咔"声属预期）
- 预期：无崩溃、capture drops=0、流连续；打印的 PROBE→captured-output echo 中位数应稳定在 ~30-60ms 量级（路径 = 引擎抖动缓冲 ~15ms + 输出 DAC + loopback 采样点）
- 人工核对：脉冲注入到耳机出声的端到端延迟与 echo 打印值同量级；连跑 3 次 underruns 不增长；M-2 的两机验收仍以其为准

## M-8 Flutter UI 视觉走查（第 3 期，MockBridge 驱动，真机窗口）

- 设备：Windows 桌面（`flutter run -d windows`，app/ 目录）
- 前置：UI 由 MockBridge 1Hz 模拟数据驱动，无需真机音频/网络
- 步骤：
  1. 首页两张角色卡 → 分别进入采集端/接收端，返回，右上角进设置
  2. 接收端：启动接收 → 观察 3s 内第二源接入（单源态 → 双源态）；拖增益滑条（-60..+12、值指示）、点静音（图标/配色变化、电平归零）；观察每源"延迟/丢包/水位/欠载"徽章与 20fps 电平条（攻快释慢 + 峰值保持）
  3. 采集端：选预设主机或手动输 IP → 开始发送 → 未连接→连接中→已连接；RTT/已发包/电平三格；偶发 1s 重连窗口
  4. 设置页：改设备名、切抖动档（15/40ms）、切语言 zh/en（全文案切换）、开机自启开关应为禁用态
- 预期：无溢出警告（左上角黄条）、无卡顿；窗口缩放布局不破版；中英切换后所有页面文案完整

## M-9 集成实桥 + 托盘常驻（第 3 期集成，需真机窗口与托盘）

- 设备：Windows 桌面；前置：仓库根 `cargo build --release -p hb_bridge`，app/ 目录 `flutter build windows --release`
- 步骤：
  1. 运行 `build\windows\x64\runner\Release\harmonic_bus.exe`：主窗口出现（非白屏、非错误界面）——实桥 hb_bridge.dll 已随包安装（自动化冒烟已验证进程加载该 DLL）
  2. 接收端：启动接收 → 端口 46000/46001 监听；点停止 → 界面回空态（≤1s，bye flush 50ms + 1Hz 收尾帧）
  3. 关窗（×）→ 窗口消失、任务栏无项、**托盘区出现深色圆角方块 + 浅蓝波形图标**，进程仍驻留（任务管理器可见）；会话继续
  4. 托盘右键 → 菜单「显示主窗口 / 退出」：点显示主窗口窗口恢复聚焦；点退出 → 进程退出（任务管理器确认），若有会话先发 bye
  5. 托盘左键单击 → 主窗口恢复（附加项，可选项失败不阻塞）
  6. 双开实例：第二实例接收端启动应失败（端口占用）——当前 UI 只回停止态，无错误弹窗（已知局限，见集成报告）
- 预期：以上 1-4 全过；5 可选；6 记录实际表现


## M-10 安卓壳首装走查（第 3 期安卓壳，需真机；本机无 adb 设备未执行）

- 设备：Android 10 (API 29)+ 真机，arm64-v8a 或 armeabi-v7a；x86_64 包仅供模拟器（本项目不测）
- 前置：app/ 目录 `flutter build apk --release`，产物 `build\app\outputs\flutter-apk\app-release.apk`（fat APK：arm64-v8a / armeabi-v7a / x86_64 三 ABI 均含 libhb_bridge.so）
- 步骤：
  1. 安装并启动：主界面出现（非白屏、非「启动失败」错误页）——libhb_bridge.so 由 FRB 默认加载器 `DynamicLibrary.open("libhb_bridge.so")` 从 APK native lib 目录加载
  2. 首页：接收端卡整体压暗、右侧「下期开放」角标、点击不跳转；采集端卡可正常进入采集端页
  3. 采集端页点「开始发送」（无接收端在线）：观察失败呈现方式——当前 startSender 抛错未被 sender_page 捕获（Rust 桩返回 "WASAPI loopback capture is Windows-only"，安卓采集通路第 4 期接 JNI AudioRecord），预期进程不崩溃
  4. 设置页语言切换、设备名修改正常
- 预期：1、2、4 必过；3 记录实际表现（报错不崩即达标，接错提示优化属第 4 期）

## M-11 安卓 MediaProjection 授权流程与兜底（第 4 期采集通路，需真机）

- 设备：Android 10 (API 29)+ 真机（arm64-v8a）；Windows 接收机同局域网（可选，仅影响"连接中"观感）
- 前置：app/ 目录 `flutter build apk --release` 产物安装（apk 内已含 capture 服务声明与三 ABI libhb_bridge.so）
- 步骤：
  1. 采集端页输入接收机 IP → 点「开始发送」→ 约 150ms 内弹出系统「投放至其他设备/开始录制」授权框（Android 13+ 若未授予通知权限，会先弹通知权限框，拒绝后仍继续弹授权框）
  2. 授权框点「立即开始」→ 状态栏出现常驻通知「HarmonicBus 采集运行中」（IMPORTANCE_LOW 静音）；接收端出现该设备源并出声
  3. 拒绝路径：再次开始发送 → 授权框点「取消」→ 应弹 toast「录屏授权被拒绝，已停止发送」，UI 回空态（Rust 会话已发 bye，快照流 running=false）
  4. 撤销路径：采集运行中从系统投屏控制停止投放 → toast「屏幕采集已被系统停止，已断开发送」，UI 回空态
  5. 切后台/回前台/旋转屏幕，会话与采集不中断（singleTop + configChanges）
- 预期：1-2 无崩溃无 SecurityException（服务先 startForeground(mediaProjection) 再 getMediaProjection，Android 14+ 强制顺序）；3-4 兜底生效、无 Dart 红屏；通知按钮「电池优化设置」仅在应用未被电池豁免时出现

## M-12 安卓 WifiLock/电池优化/锁屏断流（第 4 期采集通路，需真机；与 M-4 配合）

- 设备：Android 10+ 真机（5GHz WiFi）→ Windows 接收机；记录厂商 ROM 型号
- 前置：M-11 全部通过（会话+采集可建立）
- 步骤：
  1. 采集运行中锁屏 3 分钟再亮屏：接收端音乐不断流（验证前台服务 + WifiLock WIFI_MODE_FULL_LOW_LATENCY 生效；M-4 的 5 分钟版以其为准）
  2. 展开常驻通知 → 点「电池优化设置」→ 应跳到系统电池优化列表页；将本应用改为"不允许优化"后重开会话，通知上该按钮消失
  3. 未豁免状态锁屏 10 分钟，观察是否断流/掉线（各 ROM 省电策略差异如实记录）
- 预期：1 不断流；2 跳转正确、按钮随豁免状态消失；3 记录实际表现（国产 ROM 可能需手动白名单，如实记录现象）

## M-13 安卓接收端 Oboe 混音播放（第 5 期，需真机/人耳）

- 设备：Android 10 (API 29)+ 真机（arm64-v8a 优先）+ 有线耳机；同局域网采集端（Windows 或安卓，5GHz 更佳）
- 前置：`cargo ndk` 重新构建三 ABI 的 `libhb_bridge.so` 并放入 `app/android/app/src/main/jniLibs/`，再 `flutter build apk --release` 安装；确认 APK 内 `libhb_bridge.so` 已包含 Oboe 播放后端（本机无 adb 设备，构建由 CI/开发机完成）
- 步骤：
  1. 启动 App：首页采集端/接收端两张卡均为可点状态，接收端卡无「下期开放」角标；点接收端能进入混音台
  2. 接收端页点「开始接收」：状态徽章变「运行中」，无 Dart 红屏/进程崩溃；Windows 采集端填入本机 IP 并开始发送，手机扬声器或**有线耳机**应出声
  3. 单源播放 5 分钟：拖动该源增益（-60..+12 dB）、点静音，音量/静音即时生效且无爆音；电平条随音乐起伏；「欠载」计数保持 0
  4. 端到端延迟主观核对：采集端播放节拍器/视频，手机有线耳机听感与源画面/节拍对齐；记录大致延迟量级（有线目标 ≤50ms、5GHz WiFi ≤90ms，见 docs/latency-budget.md；Oboe 低延迟共享流回调 5ms）
  5. 双源混音：两台采集端同时推流，两路可同时听清、各自增益/静音独立有效
  6. 锁屏/切后台 1 分钟再回前台：声音应继续（第 6 期已启用 `mediaPlayback` 前台服务 + WifiLock/唤醒锁，状态栏应有「HarmonicBus 接收运行中」常驻通知）；如仍断流，记录机型与 ROM
  7. 输出路由切换：扬声器 ↔ 有线耳机 ↔ 蓝牙耳机，记录是否自动切换/断流；拔掉耳机或切换设备后流应优雅结束、进程不崩溃，停止后重新「开始接收」可恢复；蓝牙延迟单独记录（SBC/AAC 通常 100ms+）
  8. 点「停止接收」：≤1s 回到未运行态；采集端显示断线/bye；再次开始接收可正常重新混音
- 预期：1-3、5、8 必过；4 记录实测延迟；6-7 记录实际表现（设备热切换为已知后续项，不阻塞本期）

## M-14 Windows 安装包走查（第 6 期打包，需真机；本机已做静默安装/启动/卸载冒烟，见构建报告）

- 设备：Windows 10 1809+ / Windows 11 x64 真机（建议一台未装过本软件的机器）
- 前置：`scripts\build-windows.ps1` 产出 `dist\HarmonicBus-Setup.exe`
- 步骤：
  1. 双击安装包：SmartScreen 提示时选「更多信息 → 仍要运行」；安装向导应为**中文**，可改安装目录
  2. 默认勾选创建桌面快捷方式 → 完成页勾选「立即运行」：主窗口出现（非白屏/非「核心会话组件缺失」错误页）
  3. 开始菜单出现 `HarmonicBus` 程序组（主程序 + 卸载）；桌面出现快捷方式；任务栏/托盘出现图标
  4. 关闭主窗口（×）→ 窗口消失、托盘图标仍在、进程驻留；托盘右键「显示主窗口」可恢复，「退出」结束进程
  5. 控制面板 → 应用 → 卸载 HarmonicBus（或开始菜单卸载项）：卸载完成，安装目录与快捷方式被清除，用户设置不被误删
  6. 覆盖升级：装旧版后直接运行新版安装包，应提示已安装并覆盖升级，而不是并存两份
- 预期：1-5 全过；6 覆盖升级正常，AppId 保持 `{E395DF7E-62AB-4CF1-A686-F2D661F27868}` 不变

## M-15 Android 签名 APK 安装与证书核对（第 6 期打包，需真机；本机无 adb 设备未执行）

- 设备：Android 10+ 真机（arm64-v8a 或 armeabi-v7a）
- 前置：`scripts\build-android.ps1` 产出 `dist\HarmonicBus-Android.apk`；`app\android\key.properties` 指向占位或自有 keystore
- 步骤：
  1. 在电脑执行 `%ANDROID_HOME%\build-tools\<版本>\apksigner.bat verify --print-certs dist\HarmonicBus-Android.apk`：应显示 `Verifies`，证书 DN 与 `key.properties` 对应 keystore 一致（占位证书为 `CN=HarmonicBus Placeholder`）
  2. 真机安装 APK（允许未知来源）：安装成功，图标/名称正常；Android 13+ 首次启动按需授予通知权限
  3. 打开 App → 首页两张角色卡均可点 → 接收端页可启动（Oboe 播放）、采集端页可发起 MediaProjection 授权
  4. 若设备已装过旧签名的同包名 APK：直接覆盖安装应失败并提示签名冲突；卸载旧版后可正常安装（验证换签流程）
- 预期：1 证书指纹与 keystore 一致；2-3 正常；4 行为符合 Android 签名规则（换签必须卸载重装）


## M-16 长稳 soak 8 小时（第 5 期出口，自动化命令，无人值守；本机 10 分钟门禁版已跑）

- 设备：任意 Windows 开发/接收机；无需音频设备（8 路仿真源，走 127.0.0.1 UDP）
- 前置：仓库根 `cargo build --release -p hb_host`
- 步骤：`cargo run --release -p hb_host -- selftest --soak --sources 8 --minutes 480`（夜间执行；10 分钟门禁版把 `--minutes` 改为 10）
- 预期：退出码 0，末行 `SOAK PASS`；无 panic；每源 underrun ≤ 10 + 2×minutes；工作集自预热基线增长 ≤64 MiB、回归斜率 ≤2 MiB/min；分配速率末段/首段 ≤2×（+100/s 容差）
- 备注：8 小时版用于验证长时间资源稳定性；10 分钟版已纳入第 5 期自动化门禁；判定标准已由总指挥裁定入档（latency-budget.md「soak 长稳判定标准」）。8 小时版须独占机器且禁睡眠（共享机器的全局停顿会同时命中多源、系统睡眠停产会撞吞吐断言）

## M-17 默认输出蓝牙检测（第 5 期，需蓝牙默认输出设备）

- 设备：Windows 接收机 + 蓝牙耳机/音箱（设为默认播放设备）；另一轮换有线/HDMI 默认输出
- 前置：Flutter UI 已接入桥函数 `defaultOutputIsBluetooth()`（本期只提供 Rust/Dart 桥，UI 接线后执行）
- 步骤：分别在蓝牙、有线默认输出下调用该桥函数，观察返回值与接收端页黄条提示
- 预期：蓝牙设备名含 Bluetooth/蓝牙/Hands-Free/A2DP/AirPods 时返回 true 并出现延迟黄条；有线/HDMI 返回 false、无黄条
- 已知局限：检测按设备友好名匹配，手工改名的端点可能漏报（见桥函数文档）

## M-18 Windows 安装包"干净机器"首启（第 6 期打包，需一台未装过 VC++ 运行库的机器）

- 设备：一台未安装过 Microsoft Visual C++ 2015-2022 Redistributable 的 Windows 10 1809+ x64 机器（虚拟机快照最理想）
- 前置：`scripts\build-windows.ps1` 产出 `dist\HarmonicBus-Setup.exe`，且构建日志中出现 `VC runtime : ...\Microsoft.VC143.CRT`（不是在打包时打印警告的包）
- 步骤：
  1. 确认目标机 `C:\Windows\System32` 下**没有** `msvcp140.dll` / `vcruntime140.dll` / `vcruntime140_1.dll`（若已存在，本项退回为普通安装走查）
  2. 安装包默认"仅为我安装"或"为所有用户安装"，中文向导中选其一完成安装
  3. 启动 App，观察是否出现系统级"计算机中丢失 VCRUNTIME140.dll"弹窗
  4. 接收端启动接收 → 采集端连接 → 出声
- 预期：第 3 步无任何缺失 DLL 弹窗；App 正常进入主界面并可完成第 4 步。若出现缺失 DLL，说明打包机 VC 运行库缺失导致未随包部署（见 scripts\README.md 常见问题最后一条）
- 备注：本机 2026-10-26 静默安装已验证安装目录内含这三个 DLL，App 可启动；但本机 System32 本就有 VC 运行库，无法证明"干净机器"路径

## M-19 Android APK 覆盖升级与签名一致性（第 6 期打包，需真机）

- 设备：Android 10+ 真机
- 前置：先用占位 keystore 签名的 APK 安装并保留；再按 docs/user-guide.md 第 10 节换成自有 keystore 重新构建
- 步骤：
  1. 直接安装"自有证书"版本：预期安装失败（`INSTALL_FAILED_UPDATE_INCOMPATIBLE` / 提示签名不一致）
  2. 卸载旧版后安装新版：预期成功
  3. 后续用同一自有 keystore 再出一版覆盖安装：预期直接成功
- 预期：1 必须失败、2-3 必须成功。若 1 成功覆盖，说明两次构建实际用了同一份证书，检查 `app\android\key.properties` 是否真的被替换
- 备注：证书指纹核对可用 `%ANDROID_HOME%\build-tools\36.0.0\apksigner.bat verify --print-certs dist\HarmonicBus-Android.apk`（本机已跑：占位证书 DN 为 `CN=HarmonicBus Placeholder`，SHA-256 `9ed6962368c3cc65c1f1be4b40379a0d1ceafd1c0cf11c30e6d8422bdf1d7fbe`）

## M-20 设置持久化 / 启动错误反馈 / 蓝牙黄条与链路徽章 / 托盘双语（第 5 期 UI 打磨，需真机窗口）

- 设备：Windows 桌面；Android 10+ 真机（第 1、3、4 步的移动端路径）；蓝牙项需 Windows 默认输出为蓝牙耳机/音箱
- 前置：Windows `cargo build --release -p hb_bridge` 后 `flutter build windows --release`；Android 按第 4 期流程重建三 ABI `libhb_bridge.so` 后 `flutter build apk --release`。`flutter test` 已用 MockBridge + shared_preferences 测试替身覆盖持久化与错误映射，本项只验证真机落盘/托盘/真实设备
- 步骤：
  1. Windows 打开 App → 设置 → 设备名改为"客厅电脑"、抖动档切"有线 · 15 ms"、语言切 English → 托盘"退出"完全退出 → 重启：界面应为英文，设置页设备名与有线档保持；若上次进入的是接收端页，重启应直接进入 Receive · Mixer（返回键可回角色选择）
  2. 托盘右键：中文时菜单为"显示主窗口 / 退出"；在设置页切 English 后不重启，再右键托盘，菜单应变为 "Show main window / Quit"
  3. 启动第二个实例并点"启动接收"（或先用其他程序占用 TCP 46000）：应弹 SnackBar"控制端口 46000 已被占用…"，按钮回到"启动接收"、页面回到"接收端未运行"；点"详情"应显示原始错误文本。占用 UDP 46001 时对应"音频端口 46001…"
  4. 采集端 → 手动输入非法主机（如 `bad host`）→ 开始发送：应弹"无法解析目标主机地址…"，状态保持"未连接"；无默认播放设备时启动发送应提示"无法采集系统声音…"
  5. 接收端默认输出设为蓝牙耳机 → 打开接收端页：顶部应出现黄色延迟提示条；切回有线/HDMI 后重新进入页面，提示条消失（M-17 的 UI 接线已完成）。注：桥函数 `default_output_is_bluetooth` 仅 Windows 检测，Android 恒为 false
  6. 接收端运行中观察顶部"链路 好/中/差"徽章；用限速/丢包工具或弱 Wi-Fi 制造劣化，徽章应随 RTT/抖动/丢包变化（多源取最差一档）
  7. 设置页切 15/40 ms → 下一次启动接收，顶部"目标水位"立即为新档；运行中的会话保持启动时水位（hb_core 构造期固定，UI 文案已如实说明）
- 预期：1-5 必过；6-7 记录实际表现。设置落盘位置：Windows 为用户配置目录（shared_preferences_windows），Android 为应用 SharedPreferences XML；清除应用数据/卸载后恢复默认。若 1 失败，检查 App 是否使用了不同 Windows 用户或便携式运行导致配置目录不一致

## M-21 原生桥缺失时的启动失败界面（双语，需手动改名 DLL）

- 设备：Windows 桌面
- 前置：已按 M-20 第 1 步把界面语言持久化为 English（或中文）并完全退出 App；`flutter build windows --release` 产出 `build\windows\x64\runner\Release\harmonic_bus.exe`
- 步骤：
  1. 将 `build\windows\x64\runner\Release\hb_bridge.dll` 临时改名（如 `hb_bridge.dll.bak`）后启动 App
  2. 观察错误界面标题/说明/详情标签语言：持久化为 English 时应为 "HarmonicBus failed to start / Error details"，中文时应为「HarmonicBus 启动失败 / 错误详情」
  3. 界面应展示 `cargo build --release -p hb_bridge` 命令与可复制的底层错误，且不白屏
  4. 恢复 DLL 后重启，App 应正常进入主界面（若上次角色为接收端则直达混音台）
- 预期：1-4 均符合；若语言不符，检查 `SettingsStore` 的 `settings.locale` 是否写入成功（本次实现：桥加载失败时直读持久化语言，读失败回退中文）

## M-22 运行中切抖动档后的停止态水位显示（需真机窗口）

- 设备：Windows 桌面
- 前置：`cargo build --release -p hb_bridge` 后 `flutter build windows --release`；默认档位为 Wi-Fi（40 ms）
- 步骤：
  1. 接收端页点「启动接收」，顶部应显示「目标水位 40 ms」
  2. 运行中进入设置页把档位切到「有线 · 15 ms」，返回混音台：顶部仍应为「目标水位 40 ms」（hb_core 在会话构造期固定水位，运行中的会话不变）
  3. 点「停止接收」：顶部应变为「目标水位 15 ms」（下一次启动将采用的档位），不应停留在 40 ms
  4. 再点「启动接收」：顶部为「目标水位 15 ms」，且多次停止/启动保持一致
- 预期：1-4 均符合。第 3 步是本次修复点：旧实现停止后会显示刚结束会话的旧档位，与下一次启动实际采用的档位不一致
- 备注：自动化已用 MockBridge 覆盖同一路径（`app/test/settings_persistence_test.dart`「运行中切档」），本项只验证真实 hb_bridge 下的水位回填

## M-23 采集端 mDNS 自动发现（第 6 期，需两台真机同网）

- 设备：接收端（Windows 或 Android）+ 采集端（Windows 或 Android），同一局域网/同一网段；建议 5 GHz Wi-Fi
- 前置：第 6 期构建产物（含 `DiscoverySession` 桥与发现 UI）；接收端已启动接收；v1.1.1 起自动发现为 **mDNS + UDP 广播双通道**（协议 §0.1，UDP 46002），路由器无需配置组播/IGMP；Windows 接收端首次绑定 46002 会弹防火墙授权（允许即可）
- 步骤：
  1. 采集端进入发送页：约 1 秒内「自动发现」区应从「正在搜索接收端…」变为接收端条目（显示设备名 + `IP:46000`）
  2. 点选该条目 → 「开始发送」：应连接成功并出声；接收端混音台出现对应来源
  3. 在接收端点「停止接收」：采集端列表应在数秒内移除该条目，选中项回退「手动输入」，不会静默改发其他设备
  4. 重新启动接收端：采集端列表应重新出现；点刷新按钮（↻）后仍能选回同一接收端（刷新不应丢失选择）
  5. 负向：只关 mDNS（路由器禁组播/无 querier 的 IGMP Snooping）→ 广播兜底应仍能发现；两路都断（AP 隔离/跨网段）→ 列表为空或显示「自动发现不可用」；此时手动输入 IP 仍能连接
  6. Android 采集端额外验证：广播兜底不依赖 MulticastLock；如列表仍为空，在 PC 上跑 `hb_host.exe browse --seconds 30` 查看两条通道各自能否发现接收端，或在 App 设置页底部「诊断信息」里查看 mDNS/广播健康度与本机 IP，记录是哪一路失效
  7. 中英文切换：发现区五条文案（自动发现/搜索中/暂无/不可用/重新搜索）完整切换
- 预期：1-4 必过；5-7 记录实际表现。发现延迟受探测周期影响，1-3 秒内出现均属正常

## M-24 安卓接收端前台服务与保活（第 6 期，需真机；与 M-13 第 6 步配合）

- 设备：Android 10+ 真机（接收端）+ 同网采集端；记录机型/ROM
- 前置：第 6 期 APK；接收端已启动接收
- 步骤：
  1. 接收运行中下拉通知栏：应出现「HarmonicBus 接收运行中」常驻通知（IMPORTANCE_LOW，无声音/震动），正文「正在混音播放局域网音频」
  2. 点通知「停止接收」：声音停止、通知消失；Dart UI 在一个轮询周期（≤1s）内回到未运行态；再次开始接收可恢复
  3. 未豁免电池优化时通知应有「电池优化设置」动作，点击跳到系统白名单页；豁免后重新开始接收，该动作应消失
  4. 锁屏 3-5 分钟再亮屏：音频应持续（前台服务 + WifiLock + PARTIAL_WAKE_LOCK 生效）；记录机型/ROM 与是否断流
  5. 反复开始/停止接收 5 次：`adb shell dumpsys power` 与 `dumpsys wifi` 中 `hb-receiver` 的唤醒锁/WifiLock 应严格配对，无重复 acquire/泄漏
  6. 播放中切换扬声器 ↔ 有线耳机 ↔ 蓝牙：Oboe 输出切换后声音恢复；前台服务与锁不受影响
  7. Android 13+ 拒绝通知权限：前台服务仍应运行（通知不可见、停止动作不可用），音频不断流；记录该已知行为
  8. Android 12+ 从后台/最近任务返回后启动接收：不应因 `ForegroundServiceStartNotAllowedException` 崩溃；下一轮询应成功拉起服务
- 预期：1-5 必过；6-8 记录实际表现。厂商 ROM 深度省电仍可能断流，需按用户手册第 6 节加入白名单

## M-25 群组隔离与群组口令（需两台以上真机同网）

- 设备：至少 3 台同网设备（例：接收端 A、接收端 B、采集端 C），或 2 台设备交替改设置
- 前置：含群组功能的版本；A、B 均能启动接收
- 步骤：
  1. **默认群组兼容**：A、B、C 全部群组留空 → C 的自动发现应同时看到 A 与 B（与旧版本行为一致）
  2. **发现隔离**：A 群组设为 `客厅`，重启接收；B 保持默认。C 群组留空 → 只能看到 B；C 群组改为 `客厅` → 只能看到 A（切换后应在 1-2 秒内自动重新浏览）
  3. **连接层隔离（关键）**：C 群组留空，手动输入 A 的 IP 并开始发送 → 必须连接失败，提示「接收端拒绝：group mismatch…」，不得出声
  4. **口令**：A 群组 `客厅` + 口令 `hunter2`，重启接收。C 群组 `客厅`、口令留空 → 被拒（提示 wrong group password）；C 填 `hunter3` → 被拒；C 填 `hunter2` → 连接成功出声
  5. **口令不上网**：在 A 上抓包（Wireshark 过滤 `tcp.port==46000`）→ 抓到的 JSON 里应只有 hex 的 `nonce` / `proof`，**不得出现明文口令**；重复连接时 nonce 每次不同
  6. **UDP 广播隔离**：在 C 上用 `hb_host.exe browse --seconds 20 --group 客厅` 与不带 `--group` 各跑一次 → 两次结果应分别只包含 A 与 B（验证协议 §0.1 双格式隔离）
  7. **重连保持群组**：C 以正确群组+口令连接中，在 A 上点停止→重新启动接收 → C 应自动重连成功（群组/口令沿用配置）
  8. **UI**：采集页目标卡片显示「群组: 客厅」（或「默认群组」）；接收端头部显示所服务的群组与口令锁标识
- 预期：1-4、7-8 必过；5、6 记录抓包/命令行输出。群组名区分大小写与首尾空格（两端须完全一致）

## M-26 鸿蒙（HarmonyOS NEXT）端基础链路（需 HarmonyOS NEXT 真机）

- 设备：HarmonyOS NEXT 真机（API 12+）+ 同网 Windows/Android 接收端
- 前置：HarmonyOS 工程构建出 HAP 并安装；接收端已启动
- 步骤见 `docs/harmonyos.md` 的「真机验收」小节（采集授权、后台保活、发现、群组、延迟测量）
- 预期：同 M-1～M-3 的等价项目；记录机型、系统版本与实测延迟

## M-27 鸿蒙 UI 与 Flutter 端一致性（需鸿蒙真机 + Windows/Android 任一端）

- 设备：HarmonyOS NEXT 真机 + Windows 或 Android（并排对照）
- 前置：同一版本的 Flutter 端与鸿蒙端；两端加入同一群组
- 步骤：
  1. 首页/接收端/采集端/设置四页逐页并排截图：配色（深色底、主色蓝）、间距节奏、圆角是否一致
  2. 切换语言为 English：鸿蒙端**全部**文案应变为英文，不得有任何中文残留（重点看错误提示、诊断区、日志卡片）
  3. 接收端有源时：电平条应随声音起伏（有声时明显上涨、静音后缓慢回落），不是死条
  4. 接收端有源时：5 分钟折线图应出现两条线（RTT 与水位）和一条目标虚线；运行 2-3 分钟后曲线应滚动而非堆积
  5. 发送页日志卡片：运行中每秒新增一行，`dt≈1.00`；锁屏/切后台再回来，若出现 `!!GAP` 说明系统冻结了 JS 定时器（记录机型/ROM）
  6. 设置页诊断面板：点刷新应显示 mDNS/广播健康度、本机 IPv4、当前会话状态；点复制应提示已复制
- 预期：1-4 必过；5-6 记录实际表现。第 2 步是跨端契约的验收点，任何中文残留都算失败
