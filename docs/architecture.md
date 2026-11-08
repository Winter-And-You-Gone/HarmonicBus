# HarmonicBus 架构（第 0 期定稿；第 6 期补 UDP 广播发现与安卓接收保活；mDNS 已于 2026-11-01 移除；接收端设备列表 2026-11-01）

## 分层

```
┌─ Flutter UI（app/，第 3 期）─ 只做控制与展示，音频数据永不过 UI 层 ─┐
│  flutter_rust_bridge / JNI                                          │
│  第 6 期：采集端发现 + 安卓多播锁；2026-11-01：接收端设备列表与勾选   │
├─ hb_core（纯逻辑状态机，无 I/O）───────────────────────────────────┤
│  packet：UDP 包编解码   control：TCP 消息模型                        │
│  engine：ReceiverEngine / SenderEngine（状态机，输入输出均为数据）    │
│  jitter：每源抖动缓冲  mix：混音+增益  resample：rubato 漂移补偿      │
├─ hb_net（I/O 层）───────────────────────────────────────────────────┤
│  TCP 控制连接（长度前缀+JSON）、UDP 音频、UDP 广播/播报/邀请、重连    │
├─ hb_audio_win（平台音频·Windows，第 1 期 A）─────────────────────────┤
│  WASAPI loopback 采集回调 → hb_core；播放回调 ← hb_core              │
├─ hb_audio_android（平台音频·Android，第 5 期）───────────────────────┤
│  接收端 Oboe 播放回调 ← hb_core；采集在 Kotlin 层（第 4 期 JNI 通路）│
├─ hb_host（装配，总指挥维护）────────────────────────────────────────┤
│  CLI：解析角色/参数，把 core+net+audio 的线程接起来                   │
└──────────────────────────────────────────────────────────────────────┘
```

第 6 期新增的安卓接收端保活不属于音频数据路径：`MainActivity` 轮询
`ReceiverBridge.nativeReceiverActive`，由 `ReceiverForegroundService`
持有 `mediaPlayback` 前台服务 + WifiLock/唤醒锁；通知的「停止接收」动作
经 `nativeRequestStopReceiverSession` 走完整 Rust 停止路径（bye 先发出）。

## 关键设计决策

1. **引擎是纯状态机**：`SenderEngine::push_pcm() -> Vec<待发UDP包>`、`ReceiverEngine::on_udp_packet()` / `mix_into(&mut out)`。引擎不碰 socket/线程，全部单测可覆盖；I/O 由 hb_net 驱动。
2. **网络拓扑**：接收端=服务端（监听 TCP 46000 / UDP 46001，并在 UDP 46002 应答探测**并收集设备播报**）；采集端=客户端（连接、推流），通过 `DiscoverySession` 发 UDP 广播探测自动发现接收端。UI 措辞仍叫"采集端/接收端"。
   **2026-11-01 起接收端不再"被动等服务"**：设备列表与邀请由接收会话承载。
   **2026-11-04 用户裁定（覆盖上句的"常开"设计）**：设备列表/播报收集/邀请**随接收会话启停**——用户点"开始接收"后才绑 46002、才有设备列表与邀请；自动开始默认关闭。"先看到设备再决定收谁"的旧设想由协议 §0.1 保留能力、由产品层取舍。
   数据方向不变：接收端能"邀请"，不能"被连"——见第 7 条。
3. **音频链路线程模型**：
   - 采集回调（RT）→ SPSC 环 → 发送线程（打包/发送/统计）
   - 接收线程 → 引擎内每源抖动缓冲 → 播放回调（RT）调用 `mix_into` 拉取
   - 播放回调内：抖动缓冲出队 → 重采样 → 混音 → 增益，全程预分配、无锁、无分配。
4. **时钟漂移**：每源一个 PI 控制器，目标=抖动缓冲水位 `jitter_target_ms`，输出重采样比率微调（±1% 钳位 + 目标+30ms 高水位硬回拉），吃掉两端声卡晶振差。钳位域取 rubato 允许域的倒数域 [1/1.01, 1.01]（0.99 会被 rubato 拒绝、比率冻结）。
5. **欠载兜底**：抖动缓冲空时保持电平+淡出，underrun 计数进统计；禁止输出垃圾内存。
6. **固定音频格式 v1**：48kHz / 立体声 / f32le interleaved。全链路不做采样率协商（第 2 期以后再议 44.1k 设备兼容）。
7. **接收端设备列表（2026-11-01）**：让"接收端一打开就能看到有哪些设备、点一台就开始收它的声音"成立，同时**一条音频路径都没改**。
   - **列表从哪来**：采集端在发送页打开期间每 2 秒广播一次存在播报（协议 §0.1 `SENDER_BEACON`，kind=4）。接收端用**它本来就绑着的 46002 socket** 收，因此不多开端口、不改防火墙；按 `gid` 过滤后按**源 IP** 记账。`ttl/3` 起灰显"可能已离线"、超过 `ttl` 才淘汰——先灰着而不是漏一轮就删，否则广播丢帧必然把列表刷成闪烁。
   - **勾选就是准入**：接收端只放行被勾选的**设备名**（`AdmissionPolicy::Selected`），未勾选回 `busy{reason:"not-selected"}`；"全部接收"=`AdmissionPolicy::All`，把当前已知设备**和之后新出现的设备**一起放行。策略运行中可改（`set_admission`），但只作用于下一次 `hello`：取消勾选不会掐断正在放的那一路。
   - **为什么按设备名而不是 IP**：连接身份本来就只有 `hello.name`（协议 §1"第 1 期裁定"），按 IP 会被 DHCP 换租约打乱。代价是**改名即失效**、要用户重勾一次；存储键名与这个取舍记在 `docs/development.md`。
   - **邀请不翻转方向**：`RECEIVER_WANTED`（kind=5）是接收端发往"**播报的源地址**（ip + 采集端临时端口）"的单播通知，并非发给 46002——46002 是接收端自己的端口，发过去只会绕回自己。采集端收到后照旧主动连 `源ip:46000`。所以"数据方向不变"是硬约束：接收端能请、不能被连。

## 目录

```
crates/hb_core          纯逻辑（第 1 期 Agent C）
crates/hb_net           网络 I/O（第 1 期 Agent B）
crates/hb_audio_win     WASAPI（第 1 期 Agent A）
crates/hb_audio_android Oboe 接收端播放（第 5 期）
crates/hb_bridge        Flutter FRB 会话层 + 广播 DiscoverySession（第 3/6 期）+ 接收端设备列表（2026-11-01）
crates/hb_host          装配/CLI（总指挥）
app/                    Flutter（第 3 期；安卓采集壳第 4 期；发现 UI/接收保活第 6 期）
scripts/                构建/打包脚本与 Inno Setup（第 5 期）
docs/                   契约（本目录）
```
