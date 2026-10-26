# 延迟预算与验收口径（契约）

## 预算表（端到端，48k/2ch/f32，默认 2.5ms 分包）

| 环节 | 有线 | 5GHz WiFi（关省电） |
|---|---|---|
| 采集（WASAPI loopback 引擎周期） | ~10ms | ~10ms |
| 分包发送（SPSC+切片） | <1ms | <1ms |
| 网络 | <1ms | 3–10ms |
| 抖动缓冲 | 15ms（wired 档） | 40ms（wifi 档） |
| 播放缓冲（WASAPI 共享小周期） | 5–10ms | 5–10ms |
| 播放缓冲（Android Oboe，接收端，第 5 期） | 申请 5ms¹ | 申请 5ms¹ |
| **合计目标** | **≤50ms** | **≤90ms** |

¹ Oboe 侧 `FRAMES_PER_CALLBACK=240`（48kHz 下 5ms）只是**申请值**，共享模式实际缓冲深度由设备决定（部分机型可能给到 10–20ms），且 AAudio/OpenSL ES 后端选择也影响实际值。安卓端到端延迟以真机实测为准（M-13 第 4 步，见 manual-test-checklist.md）。

验收以 `tools/bench` 实测 p50 为准（方法见下），p99 允许 +30%。

## 链路质量分档口径（第 5 期总指挥裁定，2026-10-26）

UI 混音台顶部「链路质量」徽章及每源丢包/延迟徽章按下列阈值分档（多源时取最差一档）：

| 档位 | RTT | 抖动（jitter_ms） | 丢包率 |
|---|---|---|---|
| 好 | ≤30ms | ≤8ms | ≤0.5% |
| 中 | ≤80ms | ≤20ms | ≤2% |
| 差 | >80ms 或 >20ms 或 >2% | — | — |

实现：hb_bridge `link_quality()`（纯函数，含单测）；接收端每源丢包徽章阈值与之同口径（receiver_page.dart）。

## soak 长稳判定标准（第 5 期总指挥裁定，2026-10-26）

`cargo run --release -p hb_host -- selftest --soak --sources 8 --minutes M`（门禁版 M=10，夜间版 M=480）的通过判据，实现于 `crates/hb_host/src/selftest.rs`（SOAK_* 常量）：

- 全程无 panic，退出码 0，末行 `SOAK PASS`；
- 每源 underrun 总数 ≤ 10 + 2×minutes（含启动收敛期 10 次容差）；
- 工作集自预热基线增长 ≤ 64 MiB，且回归斜率 ≤ 2 MiB/min；
- 分配速率末段/首段 ≤ 2×（+100 次/s 容差）。

执行要求：夜间 8 小时版须独占机器执行（共享机器上其它进程造成的全局停顿会同时命中多源 underrun，且系统睡眠造成的停产会撞上吞吐断言）。

## 基准测量方法（tools/bench，第 2 期实现）

1. 发送端在音频流中周期发 PROBE 脉冲包（flags bit0，载荷一帧全 1.0）。
2. 接收端播放混音的同时，用 WASAPI loopback 采集本机输出。
3. 对采集信号与脉冲时刻做互相关，得到"脉冲进入采集回调→出现在输出"的真实端到端延迟。
4. 报告 p50/p95/p99，写入 `docs/bench-results.md` 追踪。

## 已知会吃延迟的外部因素（面向用户的说明，进 UI 提示）

- 蓝牙耳机（SBC/AAC 100–250ms；LC3/aptX-LL 20–50ms）——接收端检测默认输出为蓝牙时黄条提醒。
- 2.4GHz 频段——网络质量指示器标黄，建议 5GHz。
- 安卓采集端未开 WifiLock 低延迟模式 / 省电策略激进——检测并提示。
