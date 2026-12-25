# HarmonicBus 子 Agent 工作守则

所有参与本项目的子 Agent 必须先读本文件及 `docs/` 下与任务相关的契约文档，再动手。

## 项目一句话

局域网 N→1 音频汇聚：采集端把本机系统声音（48kHz/立体声/f32）发给接收端混音播放。单一软件、角色可切换。延迟目标：有线 ≤50ms、5GHz WiFi ≤90ms。

## 构建环境（每次 shell 都要 export，shell 状态不跨调用保留）

```bash
export RUSTUP_HOME='X:\rustup' CARGO_HOME='X:\cargo'
export PATH="/x/cargo/bin:$PATH"
cd /x/HarmonicBus
cargo fmt --all && cargo clippy --workspace --all-targets -- -D warnings && cargo test --workspace
```

三条全绿才算完成。禁止写 C 盘；依赖装在 X:\cargo（已由 CARGO_HOME 指定）。

## 分工边界（不得越界修改）

- **hb_core**：纯逻辑状态机（包编解码、抖动缓冲、重采样、混音、会话引擎、统计）。禁止任何 I/O、socket、线程、unsafe。
- **hb_net**：TCP 控制/UDP 音频/mDNS/重连，纯 I/O 层。只调用 hb_core 的公开类型，引擎状态机逻辑不在这里写。
- **hb_audio_win**：WASAPI loopback 采集与播放。隔离所有 Windows API/unsafe。
- **hb_host**：装配层（总指挥维护，子 Agent 原则上不动）。
- **docs/**：契约文档，子 Agent **只读**。认为契约有问题，在任务报告里提出，不要自行修改。

## 音频实时纪律

回调线程（采集回调、播放回调）内**禁止**：内存分配、加锁、syscall、日志打印。与外界只允许通过预分配缓冲和无锁 SPSC 环（`rtrb`）。普通逻辑全部放在网络/控制线程。

## 测试纪律

- 单元测试必须确定性：用假时钟/注入数据，不 sleep、不依赖真实网络（127.0.0.1 回环除外）。
- 抖动/丢包场景用固定的伪随机序列（固定种子）复现。
- 每个公开函数的 panic 路径要么消除要么有测试覆盖。

## 风格

- 标识符与文档注释英文；允许少量中文行内注释解释契约约束。
- 注释只写"代码看不出来的约束"，不写"这行在干什么"。
- 新增依赖须在任务报告里列出并说明理由；hb_core 依赖保持个位数。

## 实测边界

凡是需要真机、真音箱、人耳的验证项，**不要**尝试自动化，把步骤追加到 `docs/manual-test-checklist.md`（此文件子 Agent 可追加、不可删改已有条目），由总指挥汇总后交用户实测。

## Git 提交流程

- HarmonicBus 项目以后默认直接提交（commit）、合回 `main`（merge）和推送（push）到 `origin/main`。
- 仅在遇到真实合并冲突、门禁/测试失败或破坏性变更时停下汇报。
- 禁止 `force push`。
