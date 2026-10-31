# 开发说明

## 本机调试：只重启自己构建的那一份

重新构建 Windows debug 包时，**不要按进程名杀 harmonic_bus**：

```powershell
# 错误：会把用户单独安装的版本（如 T:\HarmonicBus）一起关掉
Get-Process harmonic_bus | Stop-Process -Force
```

只有 `app\build\windows\x64\runner\Debug\harmonic_bus.exe` **自己在跑**才会
导致 `LNK1168`（链接器要替换的就是这个文件）。其它位置的安装版既不阻塞构建，
也不该被结束。

用脚本代替手写命令：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\run-windows-debug.ps1
# 可选：-NoBuild 只重启、-KeepRunning 只停不启动
```

脚本按 `Process.Path` 前缀匹配构建目录；读不到路径的进程跳过并 warning，
宁可不杀也不误杀。
## 采集/播放设备切换：什么时候真正生效

设备选择有两条完全不同的路径，界面必须让用户能分辨，否则就是"选了没生效"：

| 会话状态 | 行为 | 用户应看到 |
|---|---|---|
| **未运行** | 只落盘，**下次开始才生效**（重新打开会话才会用新端点） | 「已保存，下次开始采集时生效」提示 |
| **运行中** | 立即热切换：只重开采集/播放 worker，发送链路与会话不重建 | 「已切换设备」提示 |
| **运行中切换失败** | 回滚到原设备 + 错误提示（附「详情」看原始错误） | 错误条，选择自动弹回 |

v1.7.8 之前**未运行**那条路径是静默 return：值确实存了，但界面上只有标签
换了字、听起来没有任何变化，用户会以为"点了没反应"。现在补了明确的 SnackBar。

排查结论（2026-10-31，用户报告"采集设备切换不了"）：

- 界面链路已逐项验证：点选后 `settings.captureDevice` 改变 ✔、下拉触发器文字
  更新 ✔、落盘 ✔（`SharedPreferences` 里就是新值）、新控制器 `load()` 能恢复 ✔、
  `startSender(captureDevice:)` 确实把值传给了桥 ✔
- 真实设备列表正常：`hb_host --list-devices` 返回 6 个端点，无重名/无尾随空格 ✔
- 所以"没生效"要么是**未运行时的静默保存**（本次修掉），要么是运行时
  `switch_capture_device` 打开端点失败后回滚（那会弹错误条）

如果仍然切不动，先看是哪种：切完**下拉框里的文字变了吗**？
变了 → 存储/界面没问题，是音频端点打不开（看错误条详情）；
没变 → 界面没接住点击，需要看 `HbSelect` 的点击链路。


## 回环守卫：什么时候会失效（真实踩过的坑）

A↔B 互推会哮叫（系统采集采的是扬声器回环、没有回声消除），所以**强制禁止**：
本机正在收某 IP 的音频时，不允许向该 IP 推流，手动选择也拦。

判定依据是 `SourceSnapshot.host`（源的 TCP 对端 IP）。链路：
`TCP 连接 → ServerEvent::SourceJoined.peer → RxShared.source_peers → SourceSnapshot.host`。

### 坑 1：靠页面订阅缓存会失效

最初守卫读的是采集端页里维护的一个缓存集合，它由订阅 `receiverSnapshotStream` 填充。
但 `ShellPage` 的页面是**懒构建**的（`_built` 集合）：用户直接进接收端页时采集端页从未构建，
没有订阅 → 缓存恒为空 → **守卫静默失效**。

正确做法：守卫做成**主动查询**（`ReceiverSession::source_hosts()`，FFI 到 Dart 的
`receiverSourceHosts()`），不依赖任何订阅或页面生命周期。

### 坑 2：目标地址带端口

源的 `host` 是纯 IP，而用户输入/邀请给出的目标是 `IP:port`。守卫必须
先拿 `split(':').first` 再比，否则“看得到却拦不住”。`loopback_guard_test.dart`
里有专门一条用例锁这个边界。

### 验证覆盖

| 环节 | 用例 |
|---|---|
| TCP 连接 → `SourceJoined.peer` | `hb_net/tests/loopback.rs`（真实收发，断言 127.0.0.1） |
| `peer` → `Snapshot.host` | `api/receiver.rs` 的 `peer_ip_is_carried_into_the_snapshot` |
| 本机自身播报过滤 | `session/receiver.rs` 的 `local_beacons_are_dropped_...` |
| `host` 命中 → 拦截手动发送 | `loopback_guard_test.dart`（真实页面） |

## 接收端设备列表：勾选存哪儿、为什么按设备名

**现状（2026-11-01）**：协议层已在 `hb_net` 落地并有单测——`kind=4/5` 的编解码
（`encode_sender_beacon` / `encode_receiver_wanted` / `decode`）、采集端播报器
`SenderPresence`、接收端邀请器 `ReceiverInviter`、接收端在 46002 socket 上收集播报的
`BroadcastResponder::senders`，以及准入层 `AdmissionPolicy` + `NOT_SELECTED_REASON`
（`control_server` 回 `busy{reason:"not-selected"}`）。桥层接线中：接收端
`ReceiverSession::senders()` 回 `DiscoveredSender{name, host, stale}`、
`ReceiverSession::set_selection(accept_all, names, invite)` 一次设定准入策略与邀请目标；
采集端 `PresenceSession::start(name, group)` / `wanted()` 拿 `WantedReceiver{host, port, address}`。
**尚未落地**：勾选的持久化（键名见下）、接收端列表 UI、采集端对 `not-selected` 的文案。
下面几条是这一层必须守住的约定。

**键名**：沿用现有的 `settings.*` 前缀（常量集中在
`app/lib/src/settings/settings_store.dart`）。勾选名单建议存成**字符串列表**、
键名 `settings.receiver.selectedSenders`——**待定**，以实际落地代码为准；
落地之前不要在其他文档里引用这个键名。

**为什么按设备名而不是 IP**：

- v1 的连接身份本来就只有 `hello.name`（协议 §1），勾选用的键与"谁来入会"是同一个，
  不需要再协商一个标识。
- 按 IP 会被 DHCP 换租约打乱：同一台设备换个地址就成了"新设备"，勾选白勾；
  同一地址换了设备反而继承权限。

**代价与取舍（刻意不做"改名继承"）**：

- 改名 = 新身份 = 旧勾选失效，用户要重勾一次。名字是用户可见身份，改名通常意味着
  "换了一台设备/换了用途"（例如"客厅电脑"改成"会议室投影机"），静默继承放行
  比让用户再勾一次更危险。
- 同名设备共享同一条勾选（两台都叫"电脑"就无法只放行其中一台）。v1 本来就分不清
  同名客户端（协议 §1 已记录：同名连接会互占宽限槽位），这里沿用同一限制，
  不额外发明一个 ID。

**另一条取舍：取消勾选不踢人**。`ControlServer::set_admission` 只替换策略，
下一次 `hello` 才生效——正在放的那一路继续放。掐断正在播的声音比"下次不许进"更突兀；
要立刻静音用混音台的静音/断开。

**接线清单（部分已落地，见上）**：

- 接收端：`ReceiverSession::senders()` → `DiscoveredSender{name, host, stale}` 直接推给 UI；
  `stale` **取快照里的位**，别在 UI 侧按"多久没刷新"重算——两处口径会打架。
- 勾选变化 → `set_selection(accept_all, names, invite)`：它一次做完两件事，
  `AdmissionPolicy`（谁来入会）和邀请目标（被勾选设备的 `SenderBeacon::from`，
  不是它的 `ip:46002`）。两个参数是同一份勾选的两种投影，别只更新其中一个，
  否则会出现"勾了不收"或"没勾却被反复邀请"。
- 采集端：`PresenceSession::wanted()` 里的新邀请转成一次连接尝试；已连上的同一接收端
  直接忽略（邀请每 2 秒重发）。`PresenceSession` 的生死跟"采集页打开"走，
  不要绑到发送会话上——否则收起页面就不再播报，接收端列表里会误判离线。
- 采集端：`ConnectOutcome::Busy("not-selected")` 要显示成"接收端未接收本设备"
  （本地化文案 key 待定），不要落进通用连接错误分支。
- 两个 TTL 现在都是"够宽"的取值：接收端 `SENDER_TTL=10s`（灰显出现在 ~3.3s），
  采集端邀请 TTL=6s（= 3 个播报周期，丢一两包不至于把邀请作废）。改小时注意
  别小于 2 个播报周期，否则正常丢包就会被当成离线/失效。
- **邀请目标是快照，会过期**：`set_selection` 只在**调用那一刻**按 `senders()` 算一次
  目标地址。采集端重启后临时端口就变了，列表里那一行还在（同 IP 被覆盖），
  但旧的邀请端口已经没人收——现象是"勾着却再也不连上"。所以 UI 要**每次刷新列表后**
  按当前勾选重调一次 `set_selection`（幂等，代价就是几十个字节），别只在勾选变化的
  回调里调一次。