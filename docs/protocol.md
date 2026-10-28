# HarmonicBus 线协议 v1（契约，改动需总指挥批准）

## 0. 总则

- 音频固定 **48kHz / 立体声 / f32le interleaved**，v1 不协商。
- 多字节整数一律**小端**。
- 接收端=服务端：监听 TCP 46000（控制）+ UDP 46001（音频）；mDNS 服务类型 `_harmonicbus._tcp`，TXT: `v=1`、`name=<展示名>`、可选 `gid=<群组指纹>`。
- 采集端=客户端：连 TCP 握手，拿到会话后向 UDP 46001 推流。

### 0.0 群组（2026-10-28 引入）

同一局域网内可以并存多个**群组**；不同群组的设备在**发现**与**连接**两个层面都完全隔离（互相看不到、连不上）。

- **群组标识**：群组由展示名（任意 UTF-8 串，建议 ≤32 字节）标识。上网的指纹
  `gid = SHA256("harmonicbus/group/v1" ‖ name)[0..8]`，16 位小写 hex 表示。
  **空群组名 = 默认群组**，没有 gid（报文里不带该字段）——因此 v1 报文天然就是
  默认群组报文，旧版本客户端只与默认群组互通。
- **口令**：群组可设口令。口令**永不上网**，加入时走挑战–应答（§1 `challenge`/`auth`）：
  `key = SHA256("harmonicbus/auth/v1" ‖ group ‖ 0x00 ‖ password)`，
  应答 `proof = HMAC-SHA256(key, nonce)`。每次连接用新 nonce，抓到的应答无法重放。
- **隔离强度**：发现层（mDNS TXT / UDP 广播）按群组过滤，是**可用性**措施；
  连接层的群组校验 + 口令质询才是**准入**边界——即使有人手工填对 IP，
  群组不符或口令错误也进不了会（回 `busy`）。

### 0.1 UDP 广播发现（v1.1 兜底，2026-10-27 总指挥裁定；群组隔离 2026-10-28）

实测多台路由器/手机会过滤 mDNS 组播（IGMP Snooping 无 querier、AP 组播过滤、安卓 MulticastLock 缺失），故在 mDNS 之外增加**UDP 广播发现**兜底，两条路径结果合并、按控制地址去重（mDNS 名优先）：

- 端口：**UDP 46002**。接收端会话运行期间绑定 `0.0.0.0:46002` 应答；采集端浏览期间发送探测。
- 报文（小端），两种格式，按**长度 + 格式字节**区分（v1 的保留字节必须为 0）：

  | 报文 | v1（默认群组） | v2（命名群组） |
  |---|---|---|
  | DISCOVER（采集端→） | `magic(4)="HBD1"` + `kind(1)=1` + 3 字节 0（共 8 字节） | `magic` + `kind=1` + `fmt(1)=1` + `gid(8)`（共 14 字节） |
  | ANNOUNCE（接收端←） | `magic` + `kind=2` + `u16 ctrl_port` + `fmt=0` + 1 字节 0 + `u8 name_len` + UTF-8 name | `magic` + `kind=2` + `u16 ctrl_port` + `fmt=1` + `gid(8)` + `u8 name_len` + UTF-8 name |

- 流程：采集端发 DISCOVER 到 `255.255.255.255:46002` **以及每个本机 IPv4 的 /24 定向广播**（多网卡主机 255.255.255.255 只出默认路由网卡）；接收端收到 DISCOVER 后把 ANNOUNCE 单播回源地址。采集端按**报文源 IP + 载荷 ctrl_port** 组装 `ip:46000`。
- **群组隔离**：接收端**只应答同群组的探测**，并按探测的格式回（v1 探测 → v1 应答，v2 探测 → v2 应答）；采集端**只采信与所探测群组 gid 相同的应答**。双方各校验一次，跨群组的设备连应答都不会收到。
- 防火墙：接收端需放行入站 UDP 46002（Windows 首次绑定会弹窗，允许即可）。
- 不加密不鉴权，与 mDNS 同级：仅用于局域网内定位接收端，连接仍走 TCP 握手（群组+口令在那里把关）。

## 1. TCP 控制通道

帧格式：`u32 LE 长度 + UTF-8 JSON`（长度只计 JSON 字节）。空闲 10s 无消息发 ping 保活，30s 无响应判超时。

消息模型（serde tag=`t`, content=`d`）：

| 消息 | 方向 | 载荷 | 说明 |
|---|---|---|---|
| `hello` | C→S | `{name, proto:1, group?}` | 请求入会；`group` 缺省/空 = 默认群组。群组与本端不符直接 `busy` 拒绝 |
| `challenge` | S→C | `{nonce}` | 群组设了口令时发出；nonce 为 16 字节 hex，一次性 |
| `auth` | C→S | `{proof}` | 对 challenge 的应答（32 字节 hex）；错则 `busy` 拒绝 |
| `welcome` | S→C | `{session_id, udp_port}` | 准许；session_id 即 stream_id |
| `busy` | S→C | `{reason}` | 拒绝（源已满 / 群组不符 / 口令错误 / 版本不符） |
| `ping` | C→S | `{t1_ns}` | 1Hz，本机单调钟 |
| `pong` | S→C | `{t1_ns, t4_ns}` | RTT=(t4-t1)；单程估计=RTT/2 |
| `stats` | 双向 | `{rtt_ms, jitter_ms, loss_pct, buffered_ms}` | 1Hz，各自视角 |
| `meta_upd` | S→C | `{gain_db, muted}` | 接收端把该源增益/静音回推给采集端（仅展示用） |
| `bye` | 双向 | `{reason}` | 主动退出 |

**握手顺序**：`hello` →（口令群组：`challenge` → `auth`）→ `welcome` / `busy`。
群组校验先于口令质询：群组不符时不发 challenge（不泄露“该群组有口令”）。
质询与 hello 共用同一个 `handshake_timeout`（3s），超时静默断开。

重连：TCP 断开后采集端按 0.5s→8s 指数退避重连并重新握手；接收端保留源槽位 5s 宽限期（期间静音）再释放。
重连沿用配置里的群组与口令，口令错误会一直收到 `busy`（UI 呈现为连接问题，不会静默重试到成功）。

**第 1 期裁定（2026-10-26）**：
- ping/pong **对称复用**：双方都在空闲 10s 时发 ping，任意来包刷新对端存活判定。
- **RTT 由 ping 方本地计时**（收到 pong 的本地单调钟 − t1）。`t4_ns` 仍回带但跨机钟域不可直接相减，仅供参考。各机"单调钟"= 本机 QPC / CLOCK_MONOTONIC。
- 重连身份目前仅靠 `hello.name`，同名客户端可能互占宽限槽位；v2 计划在 hello 增加客户端 uuid。
- PROBE 脉冲为**额外插入包**：占一个 seq、frames=1、载荷 [1.0,1.0]，不占用采集时间轴；接收端按普通音频混入，使脉冲出现在输出供基准互相关。
- 发送端在系统静音期合成零数据包（loopback 无数据是 Windows 已知行为），保证下游流连续。
- 漂移补偿重采样 ratio 语义（**拉型拓扑**，极易写反）：ratio = 输出/输入；播放回调固定拉 N 帧时输入消耗 = N/ratio，故"水位低于目标 → ratio>1"。

**第 2 期接线裁定（2026-10-26）**：
- 发送端 `stats` 的 jitter/loss/buffered 恒为 0：无逐包 ACK，发送端原理上不可观测，三项以接收端视角为准；字段保留。
- RTT 由 ping 方（宿主）本地计时，经 hb_net `ClientEvent::RttSample` 上报；`SenderEngine::on_pong` 当前无宿主通路，v2 决定去留。
- `ControlServer::drop_session` 发 bye 后，宿主 `shutdown()` 前须留 ~50ms flush 余量，否则可能截断 bye 帧（宿主已实现；v2 库内处理）。
- `set_source_name` 对尚未收到首包的槽位静默忽略：宿主以 1Hz 幂等重设全部源名称；v2 库侧做 pending 名称回放。

## 2. UDP 音频包（24 字节头 + 载荷）

```
偏移  长度  字段
0     2    magic = 0x4842
2     1    version = 1
3     1    flags（bit0=PROBE：延迟基准脉冲，载荷全 1.0 一帧）
4     4    stream_id（= welcome.session_id）
8     4    seq（每流自增，从 0 起）
12    8    capture_ts_ns（发送端单调钟，本 chunk 采集时刻）
20    2    frames（本包帧数，1..=120）
22    2    reserved（必须 0，接收端忽略）
24    ..   载荷：frames × 2ch × f32le
```

- **默认分包 120 帧（2.5ms，960B 载荷）**，保证单包 < MTU 1500，禁 IP 分片。
- WASAPI 回调通常 10ms 一块（480 帧）：回调线程写入 SPSC 环，发送线程切成 4 个连续 seq 的包立即发出。
- 无逐包 ACK。丢包=seq 缺口，由接收端统计并在 `stats` 回报；欠载/丢包的听感兜底在接收端（保持+淡出），v2 再加 Opus/PLC。
- `capture_ts_ns` 只用于抖动估计与统计显示，**不**用于对齐混音（混音对齐以到达序+抖动缓冲为准）。

## 3. 抖动缓冲与漂移（接收端行为契约）

- 每源一个缓冲，目标水位 `jitter_target_ms`（配置：wired 15ms / wifi 40ms，运行时自适应可调）。
- PI 控制器：误差=目标水位−实际水位 → 重采样比率（1.0 ± 1% 钳位），吃掉两端晶振差。
  **2026-10-27 裁定**：钳位由 ±2000ppm 放宽到 ±1%。真机 Android↔Windows 时钟差实测超过 0.2%，旧钳位让缓冲钉在容量上限（现场：buf 109ms、overruns 9840、drift 顶到 −2000ppm）；另加高水位硬回拉（水位 > 目标+30ms 时每次回调最多丢 20ms 最老帧）兜底，保证延迟不随时钟差发散。
- 欠载：输出上一帧电平并线性淡出（≤10ms 到零），underruns 计数。
- 溢出：丢最老数据，overruns 计数。
