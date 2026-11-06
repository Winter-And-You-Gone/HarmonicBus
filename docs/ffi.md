# hb_core 引擎 API（契约，改动需总指挥批准）

引擎不做 I/O、不创建线程、不知道时间（时间由调用方传入），这样第 1 期 Agent C 可以高覆盖单测，I/O 层（hb_net/hb_audio_win/hb_host）只做搬运。**线程分区契约**：`mix_into` 在播放回调（RT）线程调用——路径上无锁、无分配，只用预分配缓冲；`on_udp_packet`/`push_pcm`/控制与统计从其他线程调用——允许内部用 SPSC 环（rtrb）+ Mutex 分区实现，锁只允许出现在非 RT 路径。对 hb_host 的具体公开形态由实现者决定并写进 crate 文档。

## ReceiverEngine（接收端）【第 1 期实现定稿，2026-10-26 总指挥裁定】

```rust
// new 返回分体：ReceiverEngine 归网络/控制线程独占，ReceiverRt 归播放回调(RT)线程独占，
// 内部经 rtrb SPSC 环 + 原子量分区（无 Mutex 于 RT 路径）。
ReceiverEngine::new(cfg: EngineConfig) -> (ReceiverEngine, ReceiverRt)
// 网络线程调用：喂一个收到的 UDP 包（含头）
fn on_udp_packet(&mut self, buf: &[u8])
// 推荐：带 socket 侧到达时间戳（`hb_core::engine::now_ns()` 取值）
fn on_udp_packet_stamped(&mut self, buf: &[u8], arrival_ns: u64)
// 引擎单调时基（ns）：跨线程打时间戳用，全进程同一基准
pub fn now_ns() -> u64
// RT 线程调用于 ReceiverRt：混音写入 out（f32 interleaved）；欠载源静音淡出，绝不清空 out 未写区域
fn mix_into(&mut self, out: &mut [f32])
// 控制线程调用（UI/远程 meta）
fn set_source_gain(&mut self, id: SourceId, db: f32)
fn set_source_mute(&mut self, id: SourceId, muted: bool)
fn set_source_name(&mut self, id: SourceId, name: &str)  // hello 后回填展示名
fn note_peer_rtt(&mut self, id: SourceId, rtt_ms: f32)   // 接 TCP stats 的 RTT
// 宿主必须周期轮询（1Hz）：不调 events() 则 SourceLeft 不发、槽位不回收
fn stats(&self) -> Vec<SourceStats>
fn events(&mut self) -> Vec<EngineEvent>
```

- `jitter_ms`（`SourceStats`）：网络侧抖动 = **累积相对延迟的峰峰值**（`r += 到达间隔 − capture_ts 间隔`，1024 包窗口内 max−min），由非 RT 侧计算；RT 侧的水位 MAD 仅作展示回退。到达时间戳由宿主在 **socket 收到包时**取 `hb_core::engine::now_ns()`，经 `on_udp_packet_stamped` 传入；`on_udp_packet` 仍可用，但时间戳=调用时刻，会把宿主线程的 mpsc 排队与批量排空延迟算进抖动。
- `hb_audio_win`：`open_default_output` 的 pull 为 **FnMut**（RT 线程需持有 ReceiverRt 的 &mut）；`AudioError` 变体为 `NoDevice(String)/Backend(String)/UnsupportedFormat{channels,sample_rate,bits}`；采集时间戳 = WASAPI QPC（开机起 ns），全网"本机单调钟"均指各机器自身 QPC/CLOCK_MONOTONIC，跨机不可直接比较。
- RT 无分配纪律第 1 期以构造性保证 + hb_host 分配计数压测验证（hb_core 自身禁 unsafe，无法自带计数分配器）。

## SenderEngine（采集端）

```rust
SenderEngine::new(cfg: EngineConfig, stream_id: SourceId) -> Self
// 采集回调写入 SPSC 环后由发送线程调用：喂 PCM（interleaved f32）+ 单调钟时间戳
// 返回待发送的完整 UDP 包（含头，按 120 帧切好）
fn push_pcm(&mut self, pcm: &[f32], ts_ns: u64) -> Vec<Box<[u8]>>
fn on_pong(&mut self, t1_ns: u64, t4_ns: u64)   // 更新 RTT
fn stats(&self) -> SenderStats
```

## 类型（已定稿于 crates/hb_core/src/types.rs、packet.rs，改动走契约流程）

- `AudioFormat`：v1 固定 48000/2ch/f32le，`HB_FORMAT` 常量。
- `PacketHeader`：见 docs/protocol.md §2，encode/decode 已实现并有回环测试。
- `ControlMsg`：见 docs/protocol.md §1 的消息表，serde 表示已定稿。
- `SourceStats` / `SenderStats` / `EngineConfig`：见 types.rs。

## 宿主接入（第 6 期定稿）

### Flutter 桥（flutter_rust_bridge，第 3/6 期）

- ~~Flutter（flutter_rust_bridge）~~：已实现（hb_bridge，第 3 期），事件经 1Hz 快照流回 Dart。
- Flutter 采集端发现（第 6 期）：`hb_bridge::api::discovery::DiscoverySession`
  - `start(group) -> DiscoverySession`：打开 mDNS daemon 并浏览 `_harmonicbus._tcp`；
    `group` 是浏览的群组名（`""` = 默认群组），只返回同群组接收端；
  - `snapshot_stream(sink)`：立即推一次、之后每 500 ms 推**当前全量** `Vec<DiscoveredReceiver>`（instance/name/host/port/address）；
  - `stop()`：停止浏览并结束推送线程；幂等。
  - 发现不到接收端是空列表，不是错误；daemon 启动失败才抛异常，UI 回退手动输入。
  - Android 需要 `WifiManager.MulticastLock` 才能稳定收到组播；Dart 通过平台通道
    `xyz.haoea.harmonicbus/platform#setMulticastLock(bool)` 申请/释放（Kotlin 侧引用计数）。

### 群组（2026-10-28）

- `ReceiverSession::start(name, jitter_ms, group, password)`：`group`/`password` 空串分别表示
  默认群组 / 无口令。接收端按该群组广播 mDNS（TXT `gid`）、应答 UDP 广播探测、
  并在 TCP 握手里校验群组与口令（docs/protocol.md §0.0 / §0.1 / §1）。
- `SenderSession::start(peer, name, device, group, password)`：加入指定群组；
  口令只用于回答挑战，不上网。群组不符/口令错误表现为 `busy` → 快照 `lastError`
  （`接收端拒绝：...`），重连退避继续。
- `DiscoverySession::start(group)`：只列出该群组的接收端；群组切换须重启浏览会话
  （Dart 侧在群组设置变化时自动 restart）。

### 停止/切换的时限契约（2026-10-29，修「停止发送一直转圈」）

现场反馈：运行中把采集设备换成虚拟声卡后，点「停止发送」一直转圈。根因有两层，
现都写成契约，改动这条路径必须守住：

1. **parking 槽不可在持有其锁时再调用 `open_capture`**。`open_capture` 自己会
   `lock(park)` 取环形生产者；std 互斥量不可重入，先前"先 take 再调 open_capture"
   的写法会自死锁，而它发生在持有会话锁 `inner` 期间，于是随后的 `stop()` 永远
   等不到锁 → UI 无限转圈。切换一律写成"先 drop 旧 handle（回调把生产者放回槽），
   再让 `open_capture` 自己取"。
2. **所有平台等待必须有上限**（hb_audio_win）：
   - 采集/播放 worker 的**就绪等待 5 s**（`CAPTURE_READY_TIMEOUT`）——虚拟声卡初始化
     可能永久阻塞，超时按错误返回并让 worker 自行退出；
   - handle 的 `Drop` **join 上限 500 ms**（`WORKER_JOIN_TIMEOUT`）——卡在 WASAPI
     调用里的 worker 不再冻结调用线程，超时后分离。
3. **`stop()` 与设备切换串行**：`ReceiverCore` / `SenderCore` 各有一把 `switch_lock`，
   切换与 `stop` 都先取它；切换不再持 `inner` 做慢操作（旧 worker join + 设备打开），
   因此 `stop` 最多等一次切换（≤ 一个就绪超时）。
4. **Dart 侧再兜一道**：`_teardownSender` 对 `sub.cancel()` / `session.stop()` 分别
   加了 5 s / 15 s 超时，超时写诊断日志并照常把 UI 复位——任何平台层卡死都不允许把
   按钮永远留在转圈状态。

回归测试：`crates/hb_bridge/tests/stop_bounds.rs`（不可打开的设备必须快速报错；
运行中切换后 `stop` 必须有界；死锁表现为失败而不是挂死）。

### Android JNI（第 4/6 期）
- ~~Android 采集~~：已实现（第 4 期）——Kotlin 采集线程读 AudioRecord 后经 **JNI 原生方法**（`Java_dev_harmonicbus_harmonic_1bus_CaptureBridge_native*`，GetPrimitiveArrayCritical 零拷贝）直接喂 Rust 发送引擎，不经过 Dart（与"C ABI"原案的原理一致——音频不过 UI 层）。
- ~~Android 接收~~：已实现（第 5 期）——hb_bridge 的 ReceiverSession 在安卓走 hb_audio_android（Oboe）播放，cfg 门控，Windows 路径零变化。
- Android 接收保活（第 6 期）：`ReceiverSession::start` 在 Android 上把会话注册进
  `receiver_android` 弱引用表；Kotlin `ReceiverBridge` 轮询两个 JNI 探针：
  - `nativeReceiverActive() -> bool`：接收会话 running 标志（MainActivity 150ms 轮询，
    用于 start/stop `mediaPlayback` 前台服务）；
  - `nativeRequestStopReceiverSession()`：通知「停止接收」动作走完整 Rust 停止路径
    （bye 先 flush、拆线程、清注册表），幂等、非 RT。
- Windows 宿主（hb_host）：直接用上述 Rust API。
- v2 计划项（未实现）：hb_core 运行时抖动档 setter（`set_jitter_target_now` 目前只写入 override，下次 `ReceiverSession::start` 生效，运行中会话水位在引擎构造期固定）。
