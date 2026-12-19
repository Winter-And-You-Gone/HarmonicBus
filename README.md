# HarmonicBus

把局域网里多台设备的**系统声音**汇聚到一台接收端，混音后用同一副耳机/音箱播放。耳机只插接收端，电脑和手机的声音一起听。

- **N → 1 混音**：最多 8 台采集端同时接入一台接收端
- **自动发现**：UDP 广播发现（端口 46002），采集端列表里直接选，也支持手动输入 IP
- **无损传输**：48 kHz / 立体声 / f32 PCM，局域网内直传，不经过云端
- **低延迟目标**：接收端有线 ≤ 50 ms，5 GHz Wi-Fi ≤ 90 ms
- **单一软件、角色可切换**：同一 App 里选择采集端或接收端
- **Windows + Android + HarmonyOS**：三个平台都可以做采集端或接收端（群组互通）

```
采集端 A ─┐
采集端 B ─┼──▶ 接收端（混音） ──▶ 耳机 / 音箱
采集端 C ─┘
```

## 下载与安装

| 平台 | 安装包 |
|---|---|
| Windows 10/11（64 位） | `dist\HarmonicBus-Setup.exe` |
| Android 10+ | `dist\HarmonicBus-Android.apk` |
| HarmonyOS NEXT | `harmonyos/entry/build/default/outputs/default/entry-default-unsigned.hap`（需自行签名） |

安装包由本仓库的发布脚本生成；详细的安装、授权、防火墙和卸载步骤见 **[用户手册](docs/user-guide.md)**。

> 当前安装包使用开发签名：Windows 安装时 SmartScreen 需选择"更多信息 → 仍要运行"；Android APK 仅适合内部测试。

## 三分钟上手

1. 插耳机的设备打开 App → **接收端** → **启动接收**。
2. 其他设备打开 App → **采集端** → 在「自动发现」列表里选中接收端 → **开始发送**（列表为空时可手动输入 IP）。
3. 在接收端混音台为每一路调音量或静音。

接收端建议接网线或用 5 GHz Wi-Fi，输出优先有线耳机；蓝牙耳机自带 100 ms 以上延迟，会叠加到最终听感。防火墙需放行接收端的 **TCP 46000 / UDP 46001 / UDP 46002**（UDP 46002 用于发现与设备播报）。遇到连不上，先用「手动输入 IP」，详见[故障排查](docs/user-guide.md#7-故障排查)。

## 系统要求

- **Windows**：Windows 10 1809 及以上，64 位；需要默认音频输出设备（WASAPI loopback）
- **Android**：Android 10（API 29）及以上；采集端需要系统屏幕采集授权
- **HarmonyOS**：HarmonyOS NEXT（API 12+）；采集端需要系统内录授权，详见 [docs/harmonyos.md](docs/harmonyos.md)
- **网络**：同一局域网；接收端与采集端之间不要有 AP 隔离/访客网络隔离

## 已知限制

- 控制面（TCP）已具备群组 ID + HMAC-SHA256 口令挑战-应答认证；音频面（UDP）当前为明文无鉴权，只应在可信局域网使用
- 自动发现依赖 UDP 广播发现（UDP 46002）与同一网段可达；跨 VLAN 或 AP 隔离时请手动输入 IP
- 单台接收端最多 8 路来源；Android 接收端锁屏保活仍受厂商省电策略影响，建议加入电池白名单
- 设置保存在本机并在下次启动继续生效
- 安装包/APK 为开发签名，正式发布前需替换自有证书

## 从源码构建

构建环境、Windows 安装包、Android APK 与签名配置见 **[构建与打包指引](scripts/README.md)**：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-windows.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\build-android.ps1
# 本机调试：只重启自己构建的 debug 包（不会动你另外安装的那份）
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\run-windows-debug.ps1
```

产物在 `dist\`。

## 开发文档

- [用户手册](docs/user-guide.md)
- [架构与分层](docs/architecture.md)
- [线协议 v1](docs/protocol.md)
- [引擎 API / 线程契约](docs/ffi.md)
- [延迟预算](docs/latency-budget.md)
- [人工实测清单](docs/manual-test-checklist.md)
- [子 Agent 工作守则](AGENTS.md)

当前为内部开发版本（UNLICENSED），尚未对外发布。
