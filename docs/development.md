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