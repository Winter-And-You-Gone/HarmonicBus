# 跨端 UI 契约（Flutter ↔ HarmonyOS）

Windows/Android 用 Flutter，HarmonyOS 用 ArkTS —— 两套 UI 框架，**一套外观**。
本文说明如何保证它们不会各写各的。

## 1. 问题

两套 UI 天然会漂移：

- 同一句提示一边改了另一边忘了改
- 配色/间距各自手写，看起来像两个产品
- 新增功能只做一端

核心逻辑（协议、群组、混音、抖动缓冲）由共享的 Rust crate 保证一致，**但 UI 层没有编译器帮你对齐**。
所以用一层"契约"把可机械对齐的部分固定下来。

## 2. 结构

```
ui-contract/
├── strings.zh.json     ← 全部用户可见文案（中文），100 条
├── strings.en.json     ← 同一批键的英文
└── tokens.json         ← 配色 / 间距 / 圆角 / 字号 / 电平表参数

scripts/
├── export-ui-contract.py   Flutter strings.dart → ui-contract/strings.*.json
└── gen-arkts-ui.py         ui-contract/* → ArkTS 常量（含一致性校验）

harmonyos/.../common/generated/
├── Strings.ets   ← 由 tokens/strings 生成，禁止手改
└── Theme.ets     ← 同上
```

**单一事实来源**：Flutter 的 `app/lib/src/l10n/strings.dart` 是文案的源头
（它已经承载了产品的措辞习惯）。改文案的流程固定为：

```bash
python scripts/export-ui-contract.py   # Dart → JSON
python scripts/gen-arkts-ui.py         # JSON → ArkTS
```

## 3. 校验（防止漏改）

`gen-arkts-ui.py` 在生成前会检查：

- zh / en 的**键集合必须完全相同**（少一条翻译直接失败，不会静默回退）
- 生成文件与磁盘内容一致（`--check` 模式供 CI 使用）

```bash
python scripts/export-ui-contract.py && python scripts/gen-arkts-ui.py --check
```

把这个命令放进发布门禁，就再也不会出现"一端有文案另一端没有"的情况。

## 4. ArkTS 侧用法

```typescript
import { table, AppLocale } from '../common/I18n';

private get s(): StringsTable { return table(this.locale); }
// 页面里只用 this.s.xxx，不允许出现字面量文案
Text(this.s.startReceiver)
```

语言切换：设置页写 `LocaleStore.set(AppLocale.En)`，`@State locale` 变化后整页重绘。

## 5. 不能机械对齐的部分

契约只覆盖**数据和常量**。以下仍需人工保证一致，改动时应对照 Flutter 实现：

| 项目 | 说明 |
|---|---|
| 布局结构 | 页面骨架各自实现（Flutter Widget vs ArkUI Builder） |
| 交互细节 | 例如"停止时是否二次确认"这类行为约定 |
| 图表曲线 | 折线算法各自实现，但窗口长度（5 分钟 / 1 Hz）、配色、目标虚线语义必须一致 |
| 动效 | 电平条的攻/放系数在 `tokens.json` 的 `meter` 段，两端读同一份数值 |

## 6. 新增功能时的检查清单

1. 新文案 → 只改 `strings.dart`（zh 和 en 都改）→ 跑两个脚本
2. 新颜色/间距 → 只改 `tokens.json` → 跑 `gen-arkts-ui.py`
3. Flutter 页面 + ArkTS 页面各自实现，但文案/尺寸只能引用生成常量
4. 更新 `docs/manual-test-checklist.md`，两端各验一次

## 5. 布局结构：桌面侧栏 / 手机底部导航（2026-10-29）

Flutter 端是**单一外壳 + 三项导航**（`app/lib/src/pages/shell_page.dart`），导航形态按平台自动选择：

- **Windows 桌面**：左侧固定 220 px（窄于 720 px 收成 72 px 纯图标）+ 右侧内容区。侧栏放不下时折叠，不改成底部条。
- **手机（Android/iOS）**：**底部导航栏**（`_BottomNav`，56 px + 安全区，白底 + 1px 顶边线，三项等分）。手机上竖屏宽度放不下"侧栏 + 混音台"，且拇指够不到屏幕顶部，所以不用侧栏。选中项用 `accent` 底色块 + `foreground` 文字，与桌面侧栏同一套令牌。

两端共用：三项为 **采集端 / 接收端 / 设置**；启动默认停在接收端，并沿用 `settings.lastRole` 记住上次角色；切页用 `IndexedStack` 保活，不触发任何会话 start/stop。`ShellPage.layout` 可强制nav形态（仅测试用）。

鸿蒙端（`harmonyos/.../pages/Index.ets`）目前仍是**按钮式首页**（接收端 / 采集端 / 设置三个按钮），与 Flutter 的结构尚未对齐 —— 已在 `docs/manual-test-checklist.md` 记为待办。两端的**文案与配色**仍由 `ui-contract/` 统一（105 键），这一层没有漂移。

> 改文案后必须运行 `python scripts/export-ui-contract.py && python scripts/gen-arkts-ui.py`；ArkTS 侧引用已删除的键会直接编译失败（`Property 'x' does not exist on type 'StringsTable'`），这是契约生效的表现。

## 6. 视觉系统：ZCode 风格（2026-10-29）

Flutter 端视觉按 ZCode 复刻，令牌与视觉要点见 `docs/zcode-ui-reference.md`（从 ZCode 真实样式表提取，不是凭印象配色）。要点：

- **中性灰阶 + 1px 描边分层**，不用投影和渐变。底色 `#f8f8f8`、侧栏 `#f0f0f0`、标题栏/面板/卡片 `#ffffff`、描边 `#0d0d0d1a`、主文字 `#0d0d0d`。
- **主按钮黑底白字**（`#000`），高 32 px、radius 6、14/500；品牌蓝 `#0b7fff` 只用于强调与信息态，危险红 `#e03131`。
- **圆角尺度固定 2/4/6/8/12**，禁止 Material 默认的胶囊（StadiumBorder）与 16+ 大圆角。
- **输入框白底 + 1px 描边**，聚焦只加深描边，没有 Material 的蓝色光晕。
- **窗口**：Windows 去系统边框（`window_manager.setAsFrameless`），顶部 38 px 自绘标题栏（品牌 + 页面标题 + 最小化/最大化/关闭），空白处可拖动、双击最大化；关闭按钮悬停变红并仍走"隐藏到托盘"（`setPreventClose` 逻辑不变）。非最大化时整窗 radius 12 + 1px 描边，原生窗口用 Win32 region 按 DPI 裁出同一半径（见 `windows/runner/win32_window.cpp`）。

页面**不得自造色值/圆角/间距**，一律从 `app/lib/src/theme/app_theme.dart` 的 `AppColor` / `Dimens` 取；`components_test.dart` 里有令牌回归断言（主按钮不是品牌蓝、radius 尺度、控件高度）。

鸿蒙端仍是深色自绘主题，未跟随本次复刻 —— 两端的**文案**由 `ui-contract/` 统一，**配色/形状**目前各自独立，已在 `docs/manual-test-checklist.md` 记为待办。
