# 跨端 UI 契约（Flutter ↔ HarmonyOS）

Windows/Android 用 Flutter，HarmonyOS 用 ArkTS —— 两套 UI 框架，**一套外观**。
本文说明如何保证它们不会各写各的。

## 1. 问题

两套 UI 天然会漂移：

- 同一句提示一边改了另一边忘了改
- 配色/间距/控件尺寸各自手写，看起来像两个产品
- 同一个页面里，输入框和下拉框各写一份样式，于是同一类控件高矮不同

核心逻辑（协议、群组、混音、抖动缓冲）由共享的 Rust crate 保证一致，**但 UI 层没有编译器帮你对齐**。
所以用一层"契约"把可机械对齐的部分固定下来。

## 2. 结构

```
ui-contract/
├── strings.zh.json     ← 全部用户可见文案（中文）
├── strings.en.json     ← 同一批键的英文
└── tokens.json         ← 唯一的设计令牌来源：配色 / 间距 / 圆角 / 字号 /
                          控件尺寸 / 下拉框 / 徽章 / 提示条 / 卡片 / 导航 / 电平表 / 折线图

scripts/
├── export-ui-contract.py   Flutter strings.dart → ui-contract/strings.*.json
└── gen-ui-tokens.py        ui-contract/* → Flutter 与 ArkTS 两套令牌（含一致性校验）

app/lib/src/theme/generated/tokens.g.dart      ← 生成，禁止手改（Flutter）
harmonyos/.../common/generated/
├── Strings.ets                                ← 生成，禁止手改
└── Theme.ets                                  ← 生成，禁止手改
```

**单一事实来源**：Flutter 的 `app/lib/src/l10n/strings.dart` 是文案的源头
（它已经承载了产品的措辞习惯），`ui-contract/tokens.json` 是**样式**的源头。
改文案/改样式的流程固定为：

```bash
python scripts/export-ui-contract.py   # Dart → JSON（仅文案）
python scripts/gen-ui-tokens.py        # JSON → Dart 令牌 + ArkTS 令牌与文案
```

> `tokens.json` 是 **20-10-30 之后唯一**的样式来源。Flutter 的 `AppColor` /
> `Dimens` / `TextSize` 只是生成常量的别名，页面不得再写字面量色值与尺寸。

## 3. 校验（防止漏改）

`gen-ui-tokens.py` 在生成前会检查：

- zh / en 的**键集合必须完全相同**（少一条翻译直接失败，不会静默回退）
- 三个生成文件与磁盘内容一致（`--check` 模式供构建门禁使用）

```bash
python scripts/export-ui-contract.py && python scripts/gen-ui-tokens.py --check
```

`scripts/build-ohos.ps1` 已内置这一步；Flutter 侧另有一组令牌回归断言
（`app/test/style_tokens_test.dart`）：抽查生成值与 JSON 一致、`AppColor`/`Dimens`
是令牌别名、以及"桌面 32 / 触摸 48"的控件高度档位。谁绕过令牌写死尺寸，
这些断言会先挂。

全部门禁可用一条命令跑完（Rust fmt/clippy/test + 契约导出与生成校验 +
`dart format` + `flutter analyze/test`）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\gate.ps1
```

`dart format` 自 2026-10-30 起也是门禁的一部分（`--set-exit-if-changed`）；
生成的 `tokens.g.dart` 带 `// dart format off` 豁免，避免"重新生成"与"格式化"互相打架。

## 4. 样式分三层（改样式只改第一层）

| 层 | 位置 | 职责 |
|---|---|---|
| 令牌 | `ui-contract/tokens.json`（生成到两端） | 唯一数值来源：颜色、间距、圆角、字号、控件尺寸、组件规格 |
| 主题/组件 | Flutter `app/lib/src/theme/*` + `app/lib/src/widgets/hb_*.dart`；ArkTS `common/Widgets.ets` | 把令牌组装成控件：卡片、按钮、输入框、下拉框、徽章、提示条、分段控件、导航 |
| 页面 | `pages/*.dart` / `pages/Index.ets` | **只声明业务语义**（标签、提示、回调），不写样式 |

页面里出现 `Color(0x…)`、`fontSize: 13`、`height: 44` 这类字面量即视为破坏契约。

### 4.1 控件尺寸：桌面 / 触摸两档

`tokens.json` 的 `control` 段规定了两档，`HbMetrics`（Flutter）与
`ControlSpec`（ArkTS）按平台取用：

| 项 | 桌面（Windows） | 触摸（Android / HarmonyOS） |
|---|---|---|
| 输入框 / 按钮高度 | 32 | **48**（Android 触摸目标） |
| 输入框字号 | 14 | 15 |
| 下拉框项高 | 28 | 44 |
| 底部导航 | — | 56 + 安全区 |

Flutter 侧判据是 `ThemeData.platform`（不看窗口宽度：桌面窄窗仍是鼠标，
手机接大屏仍是手指）。**安卓端输入框原本只有 32 高，就是"太小"的根因**，
现在由这一档统一放大，页面里不再各写高度。

### 4.2 下拉框（select）

全应用只有一个下拉框实现：Flutter `app/lib/src/widgets/hb_dropdown.dart`
（`HbDropdown` / `AudioDeviceDropdown`）。它复刻 ZCode 的 select：

- **闭合态**直接用 `InputDecorator` + 主题的 `InputDecorationTheme`，所以和
  文本输入框**同高（32）、同圆角（8）、同描边**——两者不可能长得不一样；
- **展开面板**取自主题 `menuTheme` / `menuButtonTheme`：白底、1px 描边、
  radius 8、`shadow-md`（面板有轻投影，闭合态没有）、面板内边距 4px、
  项高 28、悬停 `menu-hover`(#f0f0f0)、选中项**无底色**只在右侧显示勾；
- 禁用时不可展开；持久化的设备名已被拔掉时回落到「默认设备」，不显示幽灵项。

HarmonyOS 端目前没有设备选择（音频走系统输出），但同一套 select 规格已写进
`tokens.json` 的 `select` 段，将来加控件时直接取用。

## 5. 布局结构：桌面侧栏 / 手机底部导航（2026-10-29，2026-10-30 拉齐鸿蒙）

两端都是**单一外壳 + 三项导航**，导航形态按平台选择：

- **Windows 桌面**（`shell_page.dart`）：左侧固定 220 px（窄于 720 px 收成 72 px 纯图标）+ 右侧内容区。
- **手机（Android/iOS）**：**底部导航栏**（56 px + 安全区，白底 + 1px 顶边线，三项等分）。选中项用 `accent` 底色块 + `foreground` 文字，与桌面侧栏同一套令牌。
- **HarmonyOS**（`Index.ets`）：自 2026-10-30 起与 Android **同构** —— 顶部
  标题栏（品牌 + 页面标题）+ 内容区 + **底部导航三项**，浅色 ZCode 主题，
  控件全部来自 `common/Widgets.ets` 的 `HbCard` / `HbButton` / `HbField` /
  `HbSegmented` / `HbBadge` / `HbNotice`。不再有"按钮式首页"。

两端共用：三项为 **采集端 / 接收端 / 设置**；启动默认停在接收端，并记住上次角色；
切页保活（Flutter 用 `IndexedStack`），不触发任何会话 start/stop。
`ShellPage.layout` 可强制导航形态（仅测试用）。

> 改文案后必须运行 `python scripts/export-ui-contract.py && python scripts/gen-ui-tokens.py`；
> ArkTS 侧引用已删除的键会直接编译失败（`Property 'x' does not exist on type 'StringsTable'`），
> 这是契约生效的表现。

## 6. 视觉系统：ZCode 风格（2026-10-29，令牌化 2026-10-30）

两端视觉按 ZCode 复刻，令牌与视觉要点见 `docs/zcode-ui-reference.md`
（从 ZCode 真实样式表提取，不是凭印象配色）。要点：

- **中性灰阶 + 1px 描边分层**，不用投影和渐变。底色 `#f8f8f8`、侧栏 `#f0f0f0`、标题栏/面板/卡片 `#ffffff`、描边 `#0d0d0d1a`、主文字 `#0d0d0d`。
- **主按钮黑底白字**（`#000`），高 32（触摸 48）、radius 8，悬停 black@80%；品牌色在 Zai Light 里就是**黑色**，`#0b7fff` 只用于信息/链接与图表，危险红 `#e03131`。
- **圆角尺度固定 2/4/6/8/12**，禁止 Material 默认的胶囊（StadiumBorder）与 16+ 大圆角。
- **输入框白底 + 1px 描边**，聚焦只加深描边，没有 Material 的蓝色光晕。
- **窗口**：Windows 去系统边框（`window_manager.setAsFrameless`），顶部 38 px 自绘标题栏（品牌 + 页面标题 + 最小化/最大化/关闭），空白处可拖动、双击最大化；关闭按钮悬停变红并仍走"隐藏到托盘"（`setPreventClose` 逻辑不变）。非最大化时整窗 radius 12 + 1px 描边，原生窗口用 Win32 region 按 DPI 裁出同一半径（见 `windows/runner/win32_window.cpp`）。

## 7. 不能机械对齐的部分

契约覆盖了数据和常量，以及"控件长什么样"。以下仍需人工保证一致：

| 项目 | 说明 |
|---|---|
| 布局细节 | 仍是各自实现（Flutter Widget vs ArkUI Builder）：分行/换行点、卡片顺序需对照 |
| 交互细节 | 例如"停止时是否二次确认"这类行为约定 |
| 字体族 | Windows 用微软雅黑（`Microsoft YaHei`，只 400/700 两档）；鸿蒙用系统字体（无雅黑）。跨端字形完全一致需打包开源中文字体，属明确取舍，未做 |
| 浮动标签 | Flutter 是真正的浮动标签（空态在框内、填充后上浮）；ArkUI 无此原语，鸿蒙用"浮到描边上"的静态标签。高度/字号/描边/圆角仍同源 |
| 动效 | 电平条攻/放系数在 `tokens.json` 的 `meter` 段，两端读同一份数值 |

## 8. 新增功能时的检查清单

1. 新文案 → 只改 `strings.dart`（zh 和 en 都改）→ 跑两个脚本
2. 新颜色/尺寸/控件规格 → 只改 `tokens.json` → 跑 `gen-ui-tokens.py`
3. 新控件 → 先加到 `widgets/hb_*.dart` 与 `common/Widgets.ets`，页面只调用
4. Flutter 页面 + ArkTS 页面各自实现布局，但样式只能引用令牌/组件
5. 更新 `docs/manual-test-checklist.md`，两端各验一次
