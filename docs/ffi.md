# hb_core 引擎 API（契约，改动需总指挥批准）

引擎不做 I/O、不创建线程、不知道时间（时间由调用方传入），这样第 1 期 Agent C 可以高覆盖单测，I/O 层（hb_net/hb_audio_win/hb_host）只做搬运。**线程分区契约**：`mix_into` 在播放回调（RT）线程调用——路径上无锁、无分配，只用预分配缓冲；`on_udp_packet`/`push_pcm`/控制与统计从其他线程调用——允许内部用 SPSC 环（rtrb）+ Mutex 分区实现，锁只允许出现在非 RT 路径。对 hb_host 的具体公开形态由实现者决定并写进 crate 文档。

## ReceiverEngine（接收端）

```rust
ReceiverEngine::new(cfg: EngineConfig) -> Self
// 网络线程调用：喂一个收到的 UDP 包（含头）
fn on_udp_packet(&mut self, buf: &[u8])
// 播放回调调用（RT 线程）：把当前应输出的混音写进 out（f32 interleaved），长度=frames*2
// 欠载源静音淡出，绝不清空 out 的未写区域（调用方预清零）
fn mix_into(&mut self, out: &mut [f32])
// 控制线程调用（UI/远程 meta）
fn set_source_gain(&mut self, id: SourceId, db: f32)
fn set_source_mute(&mut self, id: SourceId, muted: bool)
// 查询（UI 1Hz 轮询）
fn stats(&self) -> Vec<SourceStats>     // 含 level_dbfs/buffered_ms/jitter_ms/rtt_ms/loss_pct/underruns/drift_ppm
fn events(&mut self) -> Vec<EngineEvent> // SourceJoined/SourceLeft/UnderrunBurst（UI 提示用）
```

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

## 未来宿主接入（预告，不实现）

- Flutter（flutter_rust_bridge）：包一层 `hb_receiver_start(cfg) -> Handle` 风格 API，事件经轮询/流回 Dart。
- Android JNI：Kotlin 采集线程拿 PCM 后直接 `push_pcm`（c ABI 导出 `hb_push_pcm`），不经过 Dart。
- Windows 宿主（hb_host）：直接用上述 Rust API。
