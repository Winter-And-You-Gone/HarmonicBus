# HarmonicBus

局域网 N→1 音频汇聚：各设备把系统声音（48kHz/立体声/无损 PCM）串流到一台接收端混音播放，耳机只连接收端。单一软件，角色可切换（采集端/接收端）。

- 延迟目标：有线 ≤50ms，5GHz WiFi ≤90ms（口径见 `docs/latency-budget.md`）
- 平台：本期 Windows + Android；鸿蒙/iOS/Linux 为后续阶段
- 架构与技术决策：`docs/architecture.md`；线协议：`docs/protocol.md`；引擎 API：`docs/ffi.md`
- 子 Agent 工作守则：`AGENTS.md`

状态：第 0 期（地基）进行中。
