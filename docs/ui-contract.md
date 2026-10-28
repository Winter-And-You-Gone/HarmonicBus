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
