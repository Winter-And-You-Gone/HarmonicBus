# 下拉框 / 输入框（HbSelect + HbTextField）：ZCode 像素级复刻的实现说明

本文是 `app/lib/src/widgets/hb_select.dart` 与 `hb_field.dart` 的设计依据。上游
事实来源是 `X:\tmp\ZCode\packages\ui\src\components\ui\select.tsx` 与
`input.tsx`（ZCode 3.17.1），数值全部落在 `ui-contract/tokens.json` 的
`select.*` / `control.*`。

两个控件共用 `hb_control.dart` 里的 `hbControlDecoration()` 与
`hbControlBorderColor()`——这是"输入框和下拉框不可能长得不一样"的机械保证，
不是约定。

## 1. 为什么必须重写，而不是继续调参

v1.5.1–v1.5.5 一直在"调 Material 的参数"，但三个默认组件都把外观写死在渲染
管线里，令牌只能改到一部分：

| 组件 | 改不动的地方 |
|---|---|
| `DropdownButton` | 菜单是 `_DropdownRoute`：宽高、圆角、阴影、行高由路由自算；没有 hover；桌面语义与 ZCode 完全不同 |
| `DropdownMenu` | 内部固定 `TextField` + `MenuAnchor`，图标与内边距再包一层 |
| `MenuAnchor` + `MenuItemButton` | 弹层是带 `elevation` 的 `Material`；`MenuItemButton` 自带最小尺寸、水平内边距、`InkSparkle` 墨水扩散、`focusColor` 焦点环、200ms 淡入；`trailingIcon` 参与 Row 布局而不是绝对定位 |

具体到这个项目，`MenuAnchor` 方案里有五个**结构性问题**，无论怎么改 token 都
消不掉：

1. **内边距叠加**：`MenuStyle.padding` 与内层 `Padding` 各给一次
   `menuPadY`，面板上下实际是 16px，而 ZCode 是 `p-1` = 4px。
2. **触发器二次分配**：闭合态复用 `InputDecorator`，它的 `contentPadding`、
   `isDense`、suffix 约束会再分配一次内边距，`pl-3 / pr-2`（12/8）永远对不上。
3. **阴影不是 CSS `shadow-md`**：Material 的 `elevation` 是单层大模糊，ZCode
   是 `0 4px 6px -1px` + `0 2px 4px -2px` 两层收边，视觉上 Material 发灰发散。
4. **高亮状态重复**：`MenuItemButton` 同时画 hover、focus、splash 三种覆盖层，
   ZCode 只有一种 `data-[highlighted]` 平涂。
5. **打开时没有"高亮已选项"**：radix 打开面板会把焦点放到当前选中项，所以
   截图里那行浅灰块其实是 `highlighted`，不是"选中项自带底色"。Material
   没有这个行为，于是要么没有灰块、要么给选中项加底色——两种都错。

结论：**这是组件架构问题，不是参数问题。** 参数只负责最后 5%，前 95% 是渲染管线。

## 2. 组件分层

```
ui-contract/tokens.json        select.*  ← 唯一数值来源
        │  scripts/gen-ui-tokens.py
        ▼
theme/generated/tokens.g.dart  TokSelect
        │
        ▼
widgets/hb_select.dart
  ├─ HbSelect<T>               状态机：值 / 展开 / 高亮 / 键盘 / Overlay 生命周期
  │   ├─ _buildTrigger()       自绘触发器：Container + Border + Row
  │   ├─ _buildOverlay()       OverlayEntry → Stack → CompositedTransformFollower
  │   ├─ _HbSelectPanel        面板外壳：白底 / 1px 描边 / rounded-lg / CSS shadow-md / 100ms zoom+fade
  │   └─ _buildList()          定高 ListView（itemExtent，永远只渲染可视项）
  ├─ HbSelectItemTile          选项：hover/selected/disabled 三态 + 右侧细勾
  ├─ HbChevron / HbCheckIcon   自绘 lucide 图标（1.33px 描边，圆头）
  └─ HbSelectOption<T>         数据
        │
        ▼
widgets/hb_dropdown.dart       HbDropdown<T> / AudioDeviceDropdown —— 只做业务类型翻译
```

`HbSelect` 不依赖 `InputDecorator`、`MenuAnchor`、`PopupMenuButton`、`InkWell`，
所以它身上不会再出现任何"Material 默认值"。

## 3. 状态与生命周期

| 状态 | 类型 | 说明 |
|---|---|---|
| `value` | `T?`（外部传入） | 当前值；找不到对应项时触发器显示 `placeholder` |
| `_open` | `bool` | 面板是否展开 |
| `_highlight` | `int` | ZCode 的 `data-highlighted`：**鼠标悬停与键盘选择共用一个**，所以永远只有一行灰底 |
| `_above` | `bool` | 下方空间不足且上方更宽裕时向上翻 |
| `_hovered` / `_buttonFocused` | `bool` | 触发器描边状态机（默认 / hover / focus 都走 `border-hover`） |
| `_typeBuffer` + `_typeTimer` | `String` / `Timer` | 首字母跳转，500ms 内累积 |

展开流程：

```
onTap / Enter / ArrowDown
  → _openPanel()
      ├─ 量触发器 RenderBox（宽度、上下可用空间）
      ├─ 决定 _above 与 _panelMaxHeight
      ├─ _highlight = 当前选中项（没有则第一个可用项）
      ├─ Overlay.insert(OverlayEntry(builder: _buildOverlay))
      ├─ setState(_open = true) + _focusNode.requestFocus()
      └─ 下一帧把 _highlight 滚进可视区
```

收回：`_close()` → `_entry.remove()` → `setState(_open = false)` → 可选回焦。

> **踩过的坑**：弹层是独立的 `OverlayEntry` 元素树，`setState` 只重建触发器。
> 高亮变化必须 `_entry.markNeedsBuild()`，否则鼠标划过 / 方向键移动都不会重绘
> 面板（`_setHighlight` 就是干这个的）。

## 4. Overlay 与定位

```dart
CompositedTransformTarget(link: _link, child: trigger)   // 触发器
...
Positioned(left: 0, top: 0,
  child: CompositedTransformFollower(
    link: _link,
    showWhenUnlinked: false,
    targetAnchor: _above ? Alignment.topLeft : Alignment.bottomLeft,
    followerAnchor: _above ? Alignment.bottomLeft : Alignment.topLeft,
    offset: Offset(0, _above ? -panelGap : panelGap),
    child: panel,
  ))
```

* 用 `LayerLink` 而不是算绝对坐标：页面滚动、窗口移动时弹层自动跟随，不需要
  监听 `Scrollable`。
* 面板宽度直接取触发器宽度（`_triggerWidth`），长选项不会撑宽面板。
* 上下翻转判据：下方放不下 **且** 上方更宽裕才翻；否则保持下方并滚动。
* `didChangeMetrics()`（窗口缩放 / DPI 变化）直接关闭面板，避免停在错误位置。

## 5. 桌面交互

| 输入 | 行为 |
|---|---|
| 单击触发器 | 开 / 关（toggle） |
| 点击面板外 | 关闭（`TapRegion` 同组 + `onTapOutside`） |
| `Esc` | 关闭并回焦 |
| `↑` / `↓` | 移动高亮（跳过 disabled），自动滚动到可视区 |
| `Home` / `End` | 首 / 末个可用项 |
| `PageUp` / `PageDown` | 一次 5 项 |
| `Enter` / `Space` | 提交高亮项 |
| `Tab` | 收起并让焦点正常移走 |
| 首字母 | 500ms 内累积，按前缀跳转 |
| 鼠标滚轮 | `ListView` 原生滚动（面板最大高 280，超出即滚动） |

焦点始终在触发器上，面板里的选项不参与焦点遍历——这样 `Tab` 不会在菜单项之间
打转，也不需要给每一项画焦点环。

## 6. 令牌表（`ui-contract/tokens.json` → `select.*` / `control.*`）

> 触发器圆角与输入框同用 `control.radius`（= `rounded-lg` = 8）：两者都是
> ZCode 的 `size=lg`，共用一个值才不会再出现"下拉框比输入框圆"。

| 令牌 | 值 | ZCode 类名 | 说明 |
|---|---|---|---|
| `triggerPadLeft` | 12 | `pl-3` | |
| `triggerPadRight` | 8 | `pr-2` | |
| `triggerGap` | 6 | `gap-1.5` | 文本与箭头之间 |
| `chevronSize` | 16 | `size-4` | |
| `chevronStrokeWidth` | 1.33 | lucide 2/24 视口 | 16px 下折算 |
| `panelPad` | 4 | `p-1` | |
| `panelRadius` | 8 | `rounded-lg` | |
| `panelGap` | 4 | radix `sideOffset` | 触发器与面板的缝 |
| `panelMaxHeight` | 280 | `max-h-(--radix-select-content-available-height)` | 本项目取固定上限 |
| `panelEdgeMargin` | 8 | — | 距视口边缘的最小留白 |
| `shadowOffsetY/Blur/Spread/Alpha` | 4 / 6 / -1 / 0.10 | `shadow-md` 第一层 | |
| `shadow2OffsetY/Blur/Spread/Alpha` | 2 / 4 / -2 / 0.10 | `shadow-md` 第二层 | |
| `itemGap` | 2 | `gap-0.5` | 项与项之间 |
| `itemMinHeight` | 28 | `min-h-7` | 实际高度由行高撑开（≈30.75） |
| `itemPadX` / `itemPadY` | 8 / 4 | `px-2 py-1` | |
| `itemRadius` | 6 | `rounded-md` | |
| `itemFont` | 14 | `text-ui-base` | 触摸 15 |
| `itemLineHeight` | 1.625 | `text-ui-base/relaxed` | 撑开高度的真正来源 |
| `checkSize` / `checkStrokeWidth` | 16 / 1.33 | `size-4` lucide `Check` | |
| `checkInsetRight` | 8 | `right-2` | 勾距项右边缘 |
| `animationMs` | 100 | `duration-100` | fade + zoom-95 |

颜色不新增令牌，复用既有语义色：

| 用途 | 令牌 | 值 |
|---|---|---|
| 触发器底 | `input` | `#FFFFFF` |
| 触发器描边 / 面板描边 | `border` | `#0D0D0D1A` |
| 触发器 hover / focus / 展开描边 | `borderHover` | `#0D0D0D26` |
| 面板底 | `menu` | `#FFFFFF` |
| 高亮块 | `menuHover` | `#F0F0F0` |
| 正文 | `foreground` | `#262626` |
| 箭头 / 勾 | `foregroundSubtle` | `#26262699` |
| 禁用文字 | `foregroundSubtlest` | `#26262666` |

## 7. 与 ZCode 的类名对照

| ZCode | 本项目 |
|---|---|
| `selectTriggerVariants({variant:'input', size:'lg'})` | `_buildTrigger` + `select.trigger*` |
| `SelectPrimitive.Portal` | `OverlayEntry(rootOverlay: true)` |
| `SelectPrimitive.Content`（`p-1 rounded-lg border bg-menu shadow-md duration-100`） | `_HbSelectPanel` |
| `SelectPrimitive.Viewport`（`flex flex-col gap-0.5`） | `ListView` + `itemExtent = itemH + itemGap` |
| `SelectItem`（`min-h-7 rounded-md px-2 py-1 data-[highlighted]:bg-menu-hover`） | `HbSelectItemTile` |
| `ItemIndicator <CheckIcon size-4 right-2>` | `HbCheckIcon` + `Row` 尾部 |
| `CollisionFilter` / 自动翻转 | `_above` 判据 |
| `aria-expanded` 焦点保持 | `Focus` 常驻触发器 + `TapRegion` |

## 8. 与源码的刻意差异

| 项 | ZCode | 本项目 | 原因 |
|---|---|---|---|
| 面板定位 | 默认 `position="item-aligned"`（面板盖住触发器，选中项对齐触发器） | 默认在下方展开，空间不足才上翻 | 本项目的下拉是"设置项"，盖住字段会让用户失去上下文；宽度仍严格等于触发器 |
| 面板最大高 | 由视口可用高度决定 | 280 上限 | 设备列表通常 3–10 项，固定上限更好预测 |
| 面板宽度 | `min-w-(--radix-select-trigger-width)` | 严格等于触发器宽度 | 长设备名不应撑宽面板（本项目设备名可能很长） |
| 箭头旋转 | 不旋转 | 不旋转（v1.5.5 之前的"展开上翻"已移除） | 对齐源码 |

## 9. 如果还需要继续微调，按这个顺序

1. **`itemLineHeight` / `itemFont`**：观感"挤不挤"的第一来源。ZCode 的参考截图
   里 `--ui-font-size` 是 18（不是默认 14），若按 14 复刻仍显小，先动这两个
   （18 → `itemFont=18`、`itemMinHeight=34`、`triggerHeight` 需同步到 36）。
2. **`panelPad`（4 → 6）**：面板留白；ZCode 是 4，但 18px 字号下 4 显得紧。
3. **`panelRadius`（8 → 10）**：想更"圆润"就加，但控件圆角要一起加，否则
   下拉框比输入框圆。
4. **`shadowAlpha`（0.10 → 0.08）**：觉得浮层"重"就减。
5. **`itemGap`（2 → 1）**：想更紧凑。

**不要**再动 `triggerPadLeft/Right` 与 `checkInsetRight`——它们是像素对位的锚点，
改了会连带破坏文字基线。

## 10. 输入框（HbTextField）：同样的病，同样的药

`input.tsx` 的 `size=lg` 是 `h-8 rounded-lg border border-input-border bg-input
px-3 py-1.5 text-ui-base`，再加上 `hover:border-input-border-hover`、
`focus-visible:border-input-border-focused focus-visible:bg-input-focused`、
`transition-colors`、`disabled:opacity-50`。

旧实现把这一切交给 `InputDecorationTheme`，结果有三个改不掉的问题：

1. **高度是算出来的**：`isDense` + `contentPadding(12,6)` + `constraints.minHeight`
   三者共同决定，改一个另两个跟着动；
2. **没有 hover 状态位**：`InputDecorator` 只有 focus/error/disabled 的边框，
   ZCode 的 `hover:border-input-border-hover` 无法表达 → 悬停零反馈；
3. **主题边框会二次绘制**：`InputDecoration.border: none` 只是兜底，
   主题里的 `enabledBorder`（`OutlineInputBorder` 圆角 8）优先级更高，会在
   自绘外框里**再画一圈内嵌圆角矩形**（表现为输入框中央多出一条浅灰横线）。

现在：外层是自绘 `AnimatedContainer`（高 32 / 圆角 8 / 描边 1px / 内边距 12），
内部是"零装饰"的 `TextField`（`isCollapsed` + 六个状态边框全 `none` +
`filled: false` + `contentPadding: zero`），文字靠 `alignment: centerLeft` 居中。
聚焦/悬停只用 `hbControlBorderColor()` 换描边色，底色恒为 `input`。

> 顺带修掉一条：桌面平台的 `MaterialScrollBehavior` 会给**每一个** Scrollable
> 自动套 `Scrollbar`，单行 `TextField` 内部那个横向 Scrollable 也在其中——文本
> 不长时它照样画一条占满宽的浅灰 thumb。输入框用
> `ScrollConfiguration(scrollbars: false)` 关掉，下拉面板则按"是否真的溢出"决定。

## 11. 两个真实 bug 的复盘（v1.6.1）

### 11.1 鼠标在选项间移动时，相邻两行同时变灰

`HbSelectItemTile` 当时用 `AnimatedContainer(duration: 80ms)` 做底色过渡。
鼠标从 A 移到 B：A 在 80ms 里从 `#f0f0f0` 淡到透明，B 同时从透明淡到
`#f0f0f0`——**过渡期间两行都是灰的**。ZCode 的 `bg-menu-hover` 是瞬时切换，
没有 transition。改回普通 `Container` 后任何一帧都只有一行灰底。

回归用例：`hb_form_test` 的「鼠标在两项之间移动：任何一帧都只能有一行高亮」，
逐项移动且每步只 `pump(16ms)`（不 settle），同时断言 `highlighted` 个数与
`menuHover` 色块个数都为 1。

### 11.2 输入框里出现一条贯穿整宽的浅灰线

不是滚动条（试过 `ScrollConfiguration` 无效），而是主题的
`InputDecorationTheme.enabledBorder` 在自绘外框里又画了一个 `OutlineInputBorder`
圆角矩形。定位方法：用最小变量测试并排渲染「纯 Text + TextField 五种装饰组合」，
一眼就能看出只有带 TextField 的那几行有内嵌框。修法见 §10，并把
`inputDecorationTheme` 整块从 `AppTheme` 删除（新增断言：主题里
`border/enabledBorder/focusedBorder` 必须为 null）。

## 12. 输入框的下一轮微调顺序

1. **`control.fieldPadX`（12）**：ZCode 是 `px-3`；嫌字离边框近就加到 14。
2. **`control.fieldFont`（14）**：与下拉项同档，改就一起改。
3. **`control.fieldHeight`（32）**：改高度必须同步 `select.*` 的触发器高度
   （两者现在都读 `control.fieldHeight`，只需要改一处）。
4. 不要单独改 `HbTextField` 的内部 `InputDecoration`——那里必须保持"零装饰"。
## 13. 第三轮修正（v1.6.2）：居中 / 默认高亮 / 字体 / 锚定方式

用户实测反馈四条，逐条对应：

### 13.1 输入框文字纵向不居中

**真凶不是行高，是 `textAlignVertical: TextAlignVertical.center`。**
在 `isCollapsed: true` 的装饰下，它会把文字直接推到框底。最小变量实验（四个
变体并排渲染 + 逐行量墨迹）给出确定数据：

| 写法 | 上留 / 下留 |
|---|---|
| `isCollapsed` + 默认对齐 | 10 / 6（偏上 2px，可补偿） |
| 同上 + `textAlignVertical.center` | 16 / 1（压到底，错的） |
| 非 `isCollapsed` + `contentPadding: zero` | 文字溢出框外 |
| `height: 1.0` + `forceStrutHeight` | 偏下 6px |

最终：**去掉 `textAlignVertical`**，行高保持 1.2，再用
`fieldOpticalBottomOffset = 4`（下内边距比上多 4px → 居中后整体上移 2px）
抵消中文基线偏上。实测结果 **上 8 / 下 8，零偏差**。

> 教训：`height` / `strutStyle` / `leadingDistribution` / `textAlignVertical`
> 四个旋钮互相干扰，任何一个"顺手加上"都可能把另一个的效果抵消。改居中
> 必须量，不能推。

### 13.2 展开时不应默认高亮当前选项

`item-aligned` 的面板会**盖住触发器**，如果一打开就把选中项点亮，那一行正好
压在触发器位置，看起来像"输入框自己变灰了"。现在 `_highlight = -1`：
选中只由右侧勾表达；鼠标悬停或第一次按 ↓ 才出现灰块（第一次 ↓ 落在第 1 项，
不是从选中项开始）。

### 13.3 字体与 ZCode 对齐

两处根因：

1. **字体栈错了**：ZCode 用 CSS `system-ui`，Windows 上拉丁字符走 **Segoe UI**、
   汉字回退 **Microsoft YaHei**。我们此前整族设成雅黑，于是**拉丁字母也用了
   雅黑的拉丁字面**——更宽、更粗，同样 14px 看着更重。现在改为
   `fontFamily: 'Segoe UI'` + `fontFamilyFallback: ['Microsoft YaHei', ...]`。
2. **字段标签规格错了**：ZCode 的 `SettingsPageParts` 是 `text-ui-base
   font-medium text-foreground`，即 **14px / 500 / 正文色**；我们原来是
   **13px / 400 / 次要灰**。现在 `HbMetrics.fieldLabelStyle` 按源码还原。

字重档位也随之补到三档：`w400 / w500 / w600`（Segoe UI 有 400/600 真实字面，
`seguisb.ttf` 提供 500；汉字没有 500/600，引擎回落 Regular，与 ZCode 在
Windows 上的表现一致）。

### 13.4 展开位置改为 item-aligned（锚定选中项）

这是之前读源码读漏的一层：`SelectContent` 的默认 `position` 就是
`"item-aligned"`，不是 popper。正确表现是——**面板盖住触发器展开，当前选中项
正好压在触发器那一行上**，选中项之前的选项因此露在触发器上方。

实现（`_openPanel`）：

```
panelOuter  = min(内容高 + 2px 描边, 视口高 - 2×边距)
viewport    = panelOuter - 2×描边 - 2×panelPad
maxScroll   = max(0, 选项总高 - viewport)
scroll      = clamp(选中项序号 × 行距, 0, maxScroll)
itemTopInside = 描边 + panelPad + 选中项序号 × 行距 - scroll
panelTop    = clamp(触发器顶 - itemTopInside, 边距, 视口高 - 边距 - panelOuter)
```

面板用 `CompositedTransformFollower(targetAnchor: topLeft, followerAnchor:
topLeft, offset: (0, panelTop - 触发器顶))`。几何断言见 `hb_form_test` 的
「item-aligned：选中项的顶边与触发器顶边对齐」——选中第 3 项时，第 1 项底边
必须在触发器顶边之上，且第 3 项顶边与触发器顶边误差 ≤1px。

### 13.5 这一轮沉淀的两条经验

* **别用截图目测判定对齐**：面板盖住触发器后没有参照物，我一度误判"偏下"；
  用 `tester.getRect` 量 + 在图上按描边行做标定才可靠。
* **渲染管线的坑要用最小变量实验定位**：并排渲染 4 个变体、逐行统计墨迹，
  比读一百行 Flutter 源码更快得到答案。
## 14. 第四轮（v1.6.3）：去动画 + 文字零位移 + 选中项高亮

依据是用户提供的两张 ZCode 实拍（触发器 `GitHub Dark` / 展开面板含
`GitHub Light / GitHub Dark / Vitesse Light / Vitesse Dark`）。

### 14.1 去掉展开动画

ZCode 的 `SelectContent` 在 item-aligned 模式下带
`data-[align-trigger=true]:animate-none` —— **面板是瞬时出现的**。之前保留的
100ms `fade-in-0 zoom-in-95` 会让文字在打开瞬间缩放/淡入，既不像 ZCode，也
违反"文字位置丝毫不变"。现在 `_HbSelectPanel` 退化成无状态的纯 `Container`，
没有任何 `AnimationController`。

回归用例：打开后**只 `pump()` 一帧**就截图/断言，此时面板必须已完全成形。

### 14.2 文字零位移（本轮最硬的一条）

要求：展开瞬间，选中项那行文字必须与展开前触发器里的文字**逐像素重合**。

踩过两次坑：

1. **按中线对齐不行**。触发器行盒 = 14×1.2 = 16.8，选项行盒 = 14×1.625 =
   22.75，高度不同；中线一对齐，顶边仍差 (22.75−16.8)/2 ≈ 3px，打开时文字
   会跳 3px。
2. **按行盒顶边对齐还差 1px**，来自 `Row(crossAxisAlignment: center)` 把
   22.75 的行盒居中在 30.75 高的 item 里的小数舍入。

最终公式：

```
triggerTextTop = (fieldHeight − fieldOpticalBottomOffset − 14×1.2) / 2
itemTextTop    = 描边 + panelPad + 序号×extent − scroll + itemPadY
panelTop       = 触发器顶 + triggerTextTop − itemTextTop − 1   // −1 为舍入补偿
```

**硬约束测试**：`hb_form_test` 的「item-aligned：选中项文字与触发器文字位置
完全重合（零跳动）」直接比较展开前后两个 `Text` 的 `getRect`：
`left` 253.0 → 253.0、`top` 300.0 → 300.0，误差 ≤0.5px。
（高度允许不同——那是 `text-ui-base` vs `text-ui-base/relaxed` 的既有差异。）

### 14.3 选中项高亮回来了（以实拍为准）

上一版按"展开不预置高亮"改成了 `_highlight = -1`，但 ZCode 实拍里
`GitHub Dark` 那一行**明确是浅灰块 + 右侧勾**。正确理解是：

> 面板盖住触发器，选中项正好落在触发器位置上；因为**文字已经零位移**，
> 这一块灰底看起来是"输入框原地变成了列表行"，而不是"输入框自己变灰了"。

所以 `_highlight = _selectedIndex` 恢复；之前那种"像输入框变灰"的错觉，根源
其实是文字跳位，不是高亮本身。

键盘行为也随之回到 radix 口径：展开即高亮选中项，第一次 ↓ 走到下一项。

### 14.4 与实拍的其余比对结论

| 项 | 实拍 | 实现 |
|---|---|---|
| 触发器中线高 | 64px @2x = 32 | 32 ✓ |
| 选项行距 | 60px @2x = 30 | 30.75 ✓ |
| 选中块 | 左右内缩、圆角 6、`#f0f0f0` | ✓ |
| 勾 | 16px、`foreground-subtle`、右边距 8 | ✓ |
| 面板 | 盖住触发器、白底、1px 描边、柔和双层投影 | ✓ |
## 15. 第五轮（v1.7.1）：文字零跳动（真修）+ 图标规格

### 15.1 为什么上一轮的"零位移"其实没做到

上一轮只把「Text 矩形顶边」对齐了，但两边的**行盒高度不同**：

| | 行高 | 行盒高 | 结果 |
|---|---|---|---|
| 触发器 | 1.2 | 16.8 | 基线在盒内偏上 |
| 选项（ZCode `relaxed`） | 1.625 | 22.75 | 基线在盒内偏下 |

同样 14px 的字，行盒高 16.8 vs 22.75，字形在盒内的位置差约 1.5px——
顶边对齐了，**墨迹仍然跳**。这就是"看起来还有一点点移动"的来源。

修法（三条一起）：

1. **选项文字也用 1.2 行盒**（与触发器完全一致）。行高不再承担"行距"，
   行距由 item 的固定高度 + gap 控制，视觉节奏不变。
2. **每一行都留同样的 bottom gap**（原来最后一行不留，导致它被 `itemExtent`
   撑高 2px，文字居中位置与其它行不同——这一条让对齐误差从 2px 变成 0）。
3. 对齐公式改为按行盒中心求解：
   `itemTextTop = itemTopInside + (itemHeight − line) / 2`。

硬约束测试现在同时断言 `left / top / height` 三者一致：
`left 253.0→253.0`、`top 300.0→300.0`、`height 17.0→17.0`（±0.5px）。

### 15.2 箭头：`size-3.5`，不是 `size-4`

对照 ZCode 实拍量出来的：

| | 字段高 | 箭头墨迹 |
|---|---|---|
| ZCode | 64px @2x = 32 | 16×8 px = **8×4 逻辑** |
| 我们（修正前） | 32 | 8×4 逻辑（16px 盒子） |

尺寸其实接近，但**笔画粗细不同**：ZCode 的 SelectTrigger 指示器写的是
`size-3.5`（14px），而 `size` 变体的 `[&_svg:not([class*='size-'])]:size-4`
被这条显式类覆盖——所以真实规格是 **14px + stroke 2×(14/24)=1.17**。
我们用了 16px + 1.33，比参考大 14%、也更粗，肉眼看就是"箭头偏大偏重"。

已改为 `chevronSize: 14` / `chevronStrokeWidth: 1.17`，并加 token 断言防漂移：
勾仍然是 `size-4`(16) / 1.33（ZCode 的 ItemIndicator 明确是 `size-4`）。

### 15.3 图标统一到"线性"语言

ZCode 全站是 lucide 线性图标（`stroke-width: 2`，尺寸只用 `size-4`(16) 与
`size-3`(12) 两档）。我们之前混用 Material 的**实心**图标，笔画明显更重。
已把 11 个实心图标换成 outlined 变体：

`play_arrow / stop / volume_up / volume_off / speaker / graphic_eq / refresh /
terminal / bluetooth / groups / folder_open / waterfall_chart`

尺寸维持 16（主）/ 12（辅）两档，与 ZCode 一致。
## 16. 真 bug：弹层没加入 TapRegion 组（v1.7.9）

**现象**：真实鼠标点开下拉、点另一个选项 → 什么都没发生，触发器文字不变、勾也不动。
但所有单测都是绿的。

**根因**：触发器用 `TapRegion(groupId: _tapGroup, onTapOutside: _close)` 实现
"点外面关闭"，但**弹层没有加入同一个组**。于是弹层里的每一次指针按下都被判成
"点在外面"：

```
鼠标按下（落在选项上）
  → TapRegion 认为在组外 → _close() → _removeEntry() 移除 OverlayEntry
  → 面板消失
  → 抬起事件落空 → GestureDetector.onTap 不触发 → _commit 从未执行
```

**为什么单测没抓到**：`tester.tap()` 的按下与抬起在**同一帧**完成，中间不 pump，
弹层还没被真正移除，抬起仍然命中选项，于是"测试通过、真机失败"。真实鼠标的
按下与抬起之间隔了几十毫秒、跨了帧，弹层先消失。

**修法**：弹层外面套同一组的 `TapRegion`：

```dart
child: TapRegion(groupId: _tapGroup, child: _HbSelectPanel(...)),
```

**回归测试**：`hb_form_test.dart` 里新增一条手工跨帧的点击用例——
`startGesture(center)` → `pump(80ms)` → `gesture.up()`，断言必须选中。
去掉修复后这条用例立刻红（`Expected 'c', Actual null`），加上后绿，能真正守住。

**教训**：涉及指针的交互，"点得到"要用跨帧的 gesture 测，`tester.tap` 只验证
"同一帧内点得到"。同理适用于所有 Overlay + TapRegion 组合的弹层。