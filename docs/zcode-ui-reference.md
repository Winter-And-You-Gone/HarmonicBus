# ZCode UI 参考（HarmonicBus 视觉复刻依据）

来源：本机 `F:\ZCode\resources\app.asar` → `out/renderer/assets/styles-*.css`（470 KB，实际产品样式）。
用途：HarmonicBus 的 Flutter 主题按此复刻形状/颜色/组件样式，技术栈不变。

## 1. 色板（ZCode 实际令牌，`theme-zai-light`）

| 语义 | 值 | 用途 |
|---|---|---|
| background | `#f8f8f8` | 应用底色 |
| sidebar | `#f0f0f0` | 左侧栏（比背景更深一档） |
| header | `#ffffff` | 顶部标题栏（比背景更亮） |
| panel | `#ffffff` | 内容面板 |
| card | `#ffffff` | 卡片 |
| card-border | `#0d0d0d1a`（黑 10%） | 卡片描边 |
| border | `#0d0d0d1a` | 通用描边 |
| border-hover | `#0d0d0d26` | 描边悬停 |
| foreground | `#0d0d0d`（neutral-950 附近） | 主文字 |
| 次文字 | `#5c5c5c` / `#8a8a8a` | 说明文字 |
| accent | `#ebf4ff`（sky-50） | 选中/高亮底色 |
| brand | `#0b7fff`（sky 系） | 品牌色/主要动作 |
| hover | `#0d0d0d0d`（黑 5%） | 悬停 |
| selected | `#0d0d0d0d` | 选中 |
| input | `#ffffff` | 输入框底 |
| surface | `#0d0d0d08` | 极淡的面（分组/次级块） |
| destructive | `#e03131` | 危险/错误 |

深色主题（`theme-zai-dark`）对照：background `#161616`、sidebar `#161616`、header/panel `#202020`、
card `#2b2b2b`、input `#2b2b2b`、border `#ffffff1a`、foreground `#f8f8f8`、brand `#4099ff`、accent `#001d3d`。

## 2. 形状与尺寸

| 令牌 | 值 |
|---|---|
| radius-xs | 2px |
| radius-sm | 4px |
| radius-md | 6px |
| radius-lg | 8px |
| radius-xl | 12px |
| spacing 基准 | 0.25rem = 4px（4/8/12/16/24/32 阶梯） |
| 字号 | xs 12 / sm 14 / base 16 / lg 18 / xl 20 |
| 字重 | normal 400 / medium 500 / semibold 600 / bold 700 |

## 3. 视觉要点（从样式表归纳）

- **窗口**：无系统标题栏装饰（Electron 自绘），顶部一条 `header` 色（`#ffffff`）的细条，高度约 36–40px，右侧是窗口按钮（最小化/最大化/关闭，关闭悬停变红 `#e03131`）；整窗 `radius 0`（最大化态），非最大化时圆角约 8–12px + 1px 描边。
- **侧栏**：`sidebar` 底色，宽约 220–260px，顶部是产品名+图标，导航项高约 32–34px、左右内边距 8–12px、圆角 6px；选中项用 `accent` 底色 + `foreground` 文字；悬停用 `hover` 底色。**无边框分隔线**，靠底色差异分层。
- **卡片**：`card` 底 + 1px `card-border` + `radius-lg(8px)` + 无阴影（浅色主题靠描边而非投影）。
- **按钮**：主按钮 `brand`/黑底白字（浅色主题品牌按钮是黑 `#000`/白字），`radius-md(6px)`，高 32px，字号 14，字重 500；次按钮 `secondary` 底（`#e6e6e6`）或透明+描边；危险操作 `destructive`。
- **输入框**：`input` 底（白）+ 1px `input-border` + `radius-md`，高 32px，聚焦时描边 `border-hover`（更深的黑），**没有蓝色聚焦光晕**。
- **分段控件/标签页**：`surface` 底槽 + `radius-md`，选中项白底 + 1px 描边。
- **整体气质**：中性灰阶为主，**几乎不用彩色**（除品牌蓝 `#0b7fff` 与错误红）；层级靠"底色深浅 + 1px 描边"，不用投影和渐变；信息密度高、间距紧（8/12px 为主）。

## 4. 表单控件：令牌化后的统一规格（2026-10-30）

ZCode 的输入框/下拉框是同一套"白底 + 1px 描边 + radius 6"的表单语言，只是高度按密度分档。
本项目的控件规格已全部落到 `ui-contract/tokens.json`（`control` / `select` / `badge` / `notice` / `card` / `nav` 段），
由 `scripts/gen-ui-tokens.py` 同时生成 Flutter 与 ArkTS 常量。

| 项 | 桌面 | 触摸（Android / HarmonyOS） | 出处 |
|---|---|---|---|
| 输入框高度 | **38** | **48** | `control.fieldHeight` / `fieldHeightMobile` |
| 按钮高度 | 34 | 46 | `control.buttonHeight` / `buttonHeightMobile` |
| 输入框字号 | 14 | 15 | `control.fieldFont` / `fieldFontMobile` |
| 输入框内边距（横/纵） | 10 / 9 | 12 / 12 | `control.fieldPadX*` / `fieldPadY*` |
| 字段标签字号 | 12 | 13 | `control.fieldLabelFont*` |
| 下拉框项高 | 38 | 48 | `select.itemHeight` / `itemHeightMobile` |
| 下拉项高亮缩进 / 圆角 | 6 / 6 | 同左 | `select.itemInsetX` / `itemRadius` |
| 下拉面板 | 白底 + 1px 描边 + radius 6 + **无阴影** | 同左 | `select.menuRadius`、主题 `menuTheme` |
| 徽章 | 内边距 6/2、圆点 5、字号 11、描边 alpha 0.16 | 同左 | `badge` |
| 提示条 | 内边距 8、radius 6、图标 16 | 同左 | `notice` |
| 卡片 | 内边距 12、radius 8、描边 1 | 同左 | `card` |

设计要点：

0. **控件高度按 ZCode 实测（38 / 48）**：早期版本用了 32 / 44，现场反馈"输入框和
   选择框太矮"。ZCode 的设置页截图（2361×1460，1.68x）里输入框 64px、下拉面板项
   约 64px，折算逻辑高 38；颜色与圆角不变，只是高度与字号抬了一档。
   字段标签一律**在框外上方**独立一行（不是 Material 的浮动标签），中文标签不会
   再压到 1px 描边上。
0b. **聚焦/展开态换底色**（ZCode `--color-input-focused` = `--color-neutral-50` = #fafafa）：
   输入框聚焦、下拉框展开时底色由纯白转 #fafafa、描边转 `border-hover`。
   这是 ZCode 表单"一眼看出被激活"的主要反馈，Material 的 `InputDecoration`
   没有这个状态位（`filled` 的 fillColor 是常量），所以由 `HbTextField` /
   `HbDropdown` 各自监听焦点与展开态切换 `fillColor`。
   下拉箭头是 1px 折线自绘（Material `expand_more` 是实心字形、笔画偏粗）；
   菜单项高亮整行铺满、不自带圆角（面板本身已有 1px 描边 + radius 6）。

1. **下拉框复用输入框的装饰层**（Flutter `InputDecorator`），两者不存在"各写一份"的可能；
   展开面板走主题的 `menuTheme` / `menuButtonTheme`，所以"白底、细描边、无阴影、项高一致"只写一次。
2. **触摸平台整体放大一档**，不只是字号：高度、内边距、按钮、下拉项一起改，
   否则会出现"字大了但点击区还是 32"这种半吊子适配。
3. 页面里不再出现 `InputDecoration(...)` 字面量——统一用 `HbTextField` / `HbDropdown`。
