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
