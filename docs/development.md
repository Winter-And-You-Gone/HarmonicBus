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