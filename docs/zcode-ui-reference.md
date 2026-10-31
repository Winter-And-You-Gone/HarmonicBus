# ZCode UI 参考（HarmonicBus 视觉复刻依据）

**来源（2026-10-30 起为源码考证，不再靠截图推断）**

1. `https://github.com/zai-org/ZCode` → 本地 `X:\tmp\ZCode`（tag/版本 3.17.1）
   - `packages/ui/src/styles.css`：Tailwind v4 `@theme` 令牌 + `.theme-zai-light` / `.theme-zai-dark` 覆盖
   - `packages/ui/src/components/ui/*.tsx`：shadcn（radix-mira）组件源码，控件的类名与状态全在这里
   - `DESIGN.md`：令牌语义与字号体系（`text-ui-*`）
2. 本机安装版 `F:\ZCode\resources\app.asar` → `out/renderer/assets/styles-*.css`（480 KB，变量已解析成具体色值，用于交叉验证 var 引用）

用途：HarmonicBus 复刻 ZCode 的**全部非布局视觉**（颜色、字体、圆角、控件形状与状态、动效），布局仍按本项目自己的信息架构。

> 上一版（v1.4.1）是从 asar 的 CSS 反推，v1.5.1–v1.5.3 又混入了截图实测（38px 控件高度等）。
> 本次逐条对照源码后，**若干处与旧版不同**，已在 §5 列出差异。

## 1. 色板（`.theme-zai-light`，编译后解析值）

| 令牌 | 值 | 说明 |
|---|---|---|
| background | `#f8f8f8` | 应用底色 |
| background-alt | `#fafafab3` | 次级底（透明） |
| sidebar | `#f0f0f0` | 侧栏 |
| header / panel | `#ffffff` | 标题栏 / 面板 |
| card | `#ffffff` | 卡片 |
| popover / menu / toast | `#ffffff` | 浮层 |
| popover-header | `#f8f8f8` | 浮层头 |
| input | `#ffffff` | 输入框底 |
| **input-focused** | `var(--color-input)` = `#ffffff` | **聚焦不改底色** |
| surface | `#0d0d0d08`（3%） | 极淡面 |
| surface-hover | `#0d0d0d0d`（5%） | 面悬停 |
| hover | `#0d0d0d0d` | 通用悬停 |
| selected | `#0d0d0d0d` | 选中 |
| menu-hover | `#f0f0f0` | 菜单项悬停（neutral-100） |
| border | `#0d0d0d1a`（10%） | 通用描边 |
| border-hover | `#0d0d0d26`（15%） | 描边悬停 |
| input-border | `var(--border)` | 输入框描边 |
| input-border-hover | `var(--border-hover)` | 悬停描边 |
| **input-border-focused** | `var(--border-hover)` | 聚焦描边（**不是**品牌蓝） |
| **foreground** | `var(--color-neutral-800)` = `#262626` | 主文字 |
| foreground-subtle | `#26262699`（60%） | 次文字 |
| foreground-subtlest | `#26262666`（40%） | 弱文字 / placeholder |
| foreground-inverse | `#ffffff` | 反色文字 |
| brand | `#000000` | 品牌=黑（Zai 主题） |
| primary / primary-foreground | `#000000` / `#ffffff` | 主按钮 |
| secondary | `#e6e6e6` | 次按钮底 |
| accent | `#ebf4ff` | 强调底（选中/信息） |
| tag | `#e6e6e6` | 标签底 |
| tooltip / tooltip-foreground | `#f0f0f0` / `#0d0d0d` | 提示（浅底深字） |
| tooltip-tag | `#e6e6e6` | 提示里的快捷键底 |
| destructive | `#e03131` | 危险/错误 |
| success | `#1e8a3e` | 成功 |
| warning | `#e07b00` | 警告 |
| info / link | `#0b7fff` | 信息蓝（终端蓝、图表、远端 SSH 前景同族） |
| muted | `#f0f0f0` | 分段槽 / 标签页槽 |
| scrollbar thumb | `border`（悬停 30% / 拖动 45% 前景色） | 见 §4.9 |

深色主题（`.theme-zai-dark`）：background `#161616`、sidebar `#161616`、header/panel `#202020`、
card `#2b2b2b`、input `#2b2b2b`、border `#ffffff1a`、foreground `#e5e5e5`、brand `#ffffff`、accent `#001d3d`、
menu `#0a0a0a`（neutral-950）、menu-hover `#171717`（neutral-900）。本期不启用。

## 2. 字号体系（`DESIGN.md` · UI font tokens）

`--ui-font-size` 默认 **14px**，其余按加减计算；界面字号设置只改这一个变量。

| 令牌 | 公式 | 默认 | 用途 |
|---|---|---|---|
| text-ui-xl | +4 | **18** | Markdown h1 / 一级标题 |
| text-ui-lg | +2 | **16** | Markdown h2 / 二级标题 |
| text-ui-base | — | **14** | 正文、按钮、区块标题 |
| text-ui-caption | −1 | **13** | 紧凑说明 |
| text-ui-sm | −2 | **12** | 次要说明、tooltip、行内代码 |
| text-ui-xs | −4 | **10** | 徽章、计数器、极弱元数据 |
| text-ui-2xs | −5 | 9 | **仅**工作流图轴面刻度 |
| settings-title | +10 / +16 | 24 / 30 | 设置页大标题 |

字重：ZCode 用 `font-normal 400` / `font-medium 500` / `font-semibold 600`。
**本项目只有 400 / 700 两档**（微软雅黑无 500 字面，见 `docs/ui-contract.md` §7）：
ZCode 的 500（卡片标题、徽章）映射为 **700**，其余 400。

字体栈：
- sans：系统默认（Windows 落到 Segoe UI Variable / 微软雅黑）
- mono：`ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, "Liberation Mono", "Courier New", "Microsoft YaHei UI", "Microsoft YaHei", "PingFang SC", "Noto Sans CJK SC", monospace`
  （Windows 的 Consolas 没有中文字形，必须显式补 CJK 族，否则中文落到宋体）

## 3. 形状与间距

| 令牌 | 值 | 用途 |
|---|---|---|
| rounded-sm | 4 | 小徽标、checkbox、kbd |
| rounded-md | 6 | 默认按钮/输入框、下拉项 |
| rounded-lg | 8 | 大号控件、下拉面板、tooltip、标签页槽 |
| rounded-xl | 12 | 卡片、对话框 |
| rounded-2xl | 16 | toast |
| rounded-full | 9999 | 徽章、switch、滚动条 |
| spacing | 4px 基准 | 4/8/12/16/24/32 |

## 4. 控件规格（源码类名 → 逻辑像素）

### 4.1 输入框 `input.tsx`

基础态：`border border-input-border bg-input text-foreground transition-colors outline-none
placeholder:text-foreground-subtlest hover:border-input-border-hover
focus-visible:border-input-border-focused focus-visible:bg-input-focused focus-visible:ring-0
disabled:opacity-50 aria-invalid:border-destructive`

| size | 高 | 圆角 | 内边距 | 字号 |
|---|---|---|---|---|
| xs | 20 (h-5) | 4 | 8 / 2 | 14 |
| sm | 24 (h-6) | 6 | 8 / 2 | 14 |
| default | **28 (h-7)** | 6 | 8 / 2 | 14 |
| **lg**（设置类界面主流，`settings/` 用了 98 次） | **32 (h-8)** | **8** | **12 / 6** | **14** |

- 聚焦：只换描边（`border-hover`），底色 `input-focused` 在 Zai Light 里**等于** `input`，即**不变色**
- 悬停：描边 `border-hover`
- 禁用：整体 `opacity-50`，不是换色
- 非法：描边 `destructive` + 2px `destructive/20` 环

### 4.2 下拉框 `select.tsx`（variant=input，size=lg）

- 触发器：`h-8 rounded-lg border bg-input pl-3 pr-2 gap-1.5 text-ui-base/relaxed`；
  悬停 `border-input-border-hover`；展开**不换底色**（input 变体没有 `aria-expanded` 底色规则）
- 箭头：`ChevronDownIcon size-4`（16px），`text-foreground-subtle`，**不旋转**
- 面板：`rounded-lg border border-popover-border bg-menu p-1 shadow-md duration-100`
  + 打开动画 `fade-in-0 zoom-in-95`（100ms）
- 选项：`min-h-7 rounded-md px-2 py-1 text-ui-base/relaxed`；高亮 `bg-menu-hover`（#f0f0f0）；
  禁用 `text-foreground-subtlest`；选中勾 `CheckIcon size-4 text-foreground-subtle` 右对齐
- 选项之间 `gap-0.5`（2px）；面板与视口 `p-1`（4px）

> **2026-10-31 重写（v1.6.0）**：v1.5.1–v1.5.5 一直在 `MenuAnchor` +
> `MenuItemButton` + `InputDecorator` 上调参，但面板内边距被叠加成 16、触发器被
> `InputDecorator` 二次分配内边距、阴影是 Material `elevation` 而非 CSS 两层
> `shadow-md`、高亮还混着 focus/splash —— 这些是渲染管线决定的，改令牌改不掉。
> 现已整体重写为自绘组件 `HbSelect`（`OverlayEntry` +
> `CompositedTransformFollower`），**回到严格源码值**：面板 `p-1`(4)、选项
> `min-h-7`(28，实际由 14×1.625+8 撑到约 30.75)、面板圆角 8、`shadow-md` 用两个
> `BoxShadow` 还原、箭头不旋转。v1.5.5 那批"观感对齐"数值（8/34/10/elevation 6）
> 已全部作废。详见 `docs/select-replication.md`。

> **选中态口径澄清**：源码里选中项与普通项同底，只有右侧勾；截图里那行浅灰块是
> `data-[highlighted]` —— radix 打开面板时会把高亮放到当前选中项上。所以正确行为是
> "打开即高亮已选项，选中本身无底色"，而不是给选中项加底色（v1.5.3）也不是
> "打开时一片白"（v1.5.5）。

### 4.3 按钮 `button.tsx`

基础：`rounded-md border border-transparent text-ui-base/relaxed transition-colors
disabled:pointer-events-none disabled:opacity-50`

| size | 高 | 圆角 | 横向内边距 |
|---|---|---|---|
| xs | 20 | 4 | 8 |
| sm | 24 | 6 | 8 |
| default | 28 | 6 | 8 |
| **lg** | **32** | **8** | **10** |

变体（浅色）：
- `default`（主）：`bg-primary(#000) text-white`，悬停 `bg-primary/80`（黑 80% → 视觉 `#333`）
- `outline`：透明 + `border-border`，悬停 `border-hover` + `bg-input/50`
- `secondary`：`bg-secondary(#e6e6e6)`，悬停 80%
- `ghost`：透明，悬停 `bg-hover`
- `destructive`：`bg-destructive`，悬停 90%

### 4.4 开关 `switch.tsx`

`h-[18px] w-[32px] rounded-full p-px transition-all`；开 `bg-primary`、关 `bg-primary/30`；
滑块 `size-4`（16）圆，`bg-primary-foreground`，选中 `translate-x-[calc(100%-2px)]`；
禁用 `opacity-50`；聚焦 2px 环 `input-border-focused/30`。

### 4.5 复选 `checkbox.tsx`

`size-4`（16）`rounded-sm`（4）`border border-input-border bg-input transition-colors`；
选中 `bg-primary border-primary`，勾为白；禁用 `opacity-50`。

### 4.6 徽章 `badge.tsx`

**胶囊**：`h-5 rounded-full px-2 py-0.5 text-ui-xs(10px) font-medium`，
`gap-1`、`border border-transparent`；变体 `default`（黑底白字）/`secondary`（#e6e6e6）/`destructive`（10% 红底红字）/`outline`（描边）。
**没有圆点**。

### 4.7 卡片 `card.tsx`

`rounded-xl(12) border border-card-border bg-card py-4 gap-4 text-ui-base/relaxed`；
标题 `text-ui-base font-medium`；描述 `text-ui-base/relaxed text-foreground-subtle`；内边距 `px-4`。

### 4.8 Tooltip / Toast / Dialog

- **Tooltip**：`rounded-lg border border-border bg-tooltip(#f0f0f0) px-3 py-1.5 text-ui-sm(12) text-tooltip-foreground(#0d0d0d)`，最大宽 320，动画 fade+zoom-95
- **Toast**：`rounded-2xl(16) border bg-toast/60(#fff 60%) shadow-lg backdrop-blur-xl`，
  文案 `text-ui-base font-medium`，进出 200ms `cubic-bezier(0.77,0,0.175,1)`
- **Dialog**：`rounded-xl` + 1px 描边 + `shadow-lg`，遮罩为半透明黑；关闭按钮 32×32 悬停 `bg-surface-hover`

### 4.9 滚动条

宽 8px（内边距 2px → 实际 thumb 约 4px），`rounded-full`，thumb 默认 `border`，
悬停 `foreground 30%`、拖动 `foreground 45%`；不滚动时淡出。

## 5. 与旧版（v1.5.3 及以前）的差异清单

| 项 | 旧版 | 源码事实 | 影响 |
|---|---|---|---|
| 前景色 | `#0d0d0d` | `#262626`（neutral-800） | 全局正文颜色变柔和 |
| 输入框聚焦底色 | `#fafafa` | `#ffffff`（zai-light 覆盖为 input 本身） | 聚焦只加深描边 |
| 聚焦描边 | 曾用 brand 蓝 | `border-hover`（#0d0d0d26） | 不出现蓝框 |
| 控件高度（桌面） | 38 | **32**（`size=lg`，settings 主流） | 更紧凑、与 ZCode 一致 |
| 控件圆角 | 6 | **8**（lg 档统一 rounded-lg） | 与输入/按钮/下拉一致 |
| 输入框字号 | 14 | 14 ✓ | — |
| 下拉项高 | 38 | **28**（min-h-7） | 面板更紧凑 |
| 下拉面板圆角 | 6 | **8** | — |
| 下拉项内缩 | 额外 inset 6 | 面板 p-1(4) + 项自身 px-2 | 视觉等效 |
| 徽章 | 圆角矩形 + 圆点 | **胶囊、无圆点** | 形状与信息密度变化 |
| Toast | 黑底白字 | **白底 60% + 毛玻璃 + 16 圆角** | 浮层更轻 |
| Tooltip | 深色 | **浅灰 #f0f0f0 深字** | 反转 |
| 卡片圆角 / 内边距 | 8 / 12 | **12 / 16** | 更松弛 |
| 卡片标题字重 | 700 | 500（本项目映射 700） | 见 §2 说明 |
| 分段槽底色 | surface(3%) | `bg-muted` = **#f0f0f0** | 更明显 |
| 滚动条 | 6px 圆角 | **8px 轨道 / 4px thumb** | 更细 |

## 6. 实施约束

- 令牌仍以 `ui-contract/tokens.json` 为唯一来源，`scripts/gen-ui-tokens.py` 生成
  Flutter `tokens.g.dart` 与 ArkTS `Theme.ets`；页面与组件不得写字面量。
- 布局（侧栏宽度、页面结构、信息排布）**不在本次复刻范围**。
- 触摸平台（Android / HarmonyOS）没有对应的 ZCode 规范：沿用桌面规格 + 触摸目标放大
  （高度 48、字号 15），只在 `control.*Mobile` / `select.*Mobile` 里体现。

## 7. 颜色写法约定（踩过的坑，务必遵守）

ZCode 的样式表用 **CSS 8 位写法 `#RRGGBBAA`**（如 `--color-border:#0d0d0d1a` = 黑 10%），
而 Dart 的 `Color(0xAARRGGBB)` 与 ArkUI 的 `#AARRGGBB` 都是 **alpha 在前**。

v1.5.0–v1.5.3 的生成器直接把 CSS 串塞进 Dart，导致 `#26262699`（黑 60%）被读成
"alpha 0x26、颜色 #2626 99"——15% 透明度的深蓝；`#0d0d0d1a` 的描边变成 alpha 0x0D。
症状是整页文字发灰、描边几乎看不见（v1.5.4 首张实机截图才暴露）。

现在约定：**`ui-contract/tokens.json` 里所有颜色一律 `#RRGGBB` 或 `#RRGGBBAA`（CSS 约定）**，
由 `scripts/gen-ui-tokens.py` 的 `css_to_argb()` 统一转换成两端的 alpha 前置格式。
新增/修改颜色时照此写，不要手写 `#AARRGGBB`。

## 8. 暗色主题（v1.7.0 实装）

**取值来源**：`packages/ui/src/styles.css` 的 `.theme-zai-dark`。neutral 系列
来自 Tailwind 默认调色板（neutral-200 `#e5e5e5` / 300 `#d4d4d4` / 900 `#171717`）。

### 8.1 架构：为什么不是"再加一套常量"

`AppColor` 是一堆 `static const`——静态常量在编译期定死，**不可能随主题切换**。
所以暗色不是"复制一份颜色"，而是把取色方式换掉：

```
ui-contract/tokens.json  color / dark 两段（59 个语义色，键完全对称）
        │  scripts/gen-ui-tokens.py
        ▼
TokColor / TokColorDark
        │
        ▼
theme/palette.dart   HbPalette（ThemeExtension）
   ├─ HbPalette.light  ← TokColor
   ├─ HbPalette.dark   ← TokColorDark
   └─ context.palette  ← Theme.of(context).extension<HbPalette>()
        │
        ▼
所有 widgets / pages：`final c = context.palette;` 后一律用 `c.xxx`
```

`AppTheme.light()` / `AppTheme.dark()` 共用同一个 `_build(palette, brightness)`，
把 palette 挂到 `ThemeData.extensions`。切换主题只换 ThemeData，页面状态（保活、
输入内容、滚动位置）不受影响。

### 8.2 与旧 dark 段的三处修正

| 令牌 | 旧值（错） | 源码值（对） |
|---|---|---|
| `menu` | `#0a0a0a` | **`#2b2b2b`** |
| `menuHover` | `#171717` | **`#363636`** |
| `foreground` | `#e5e5e5`（neutral-200） | **`#d4d4d4`**（neutral-300） |
| `secondary` | `#404040` | **`#363636`** |
| `inputFocused` | `#0a0a0a` | **`#2b2b2b`**（= `--color-input`） |

旧值直接导致"暗色下菜单比面板还黑、悬浮块几乎看不见"。

### 8.3 主题模式

`AppThemeMode { system, light, dark }`，持久化在 `settings.themeMode`
（存枚举名而不是 int，将来插值不会读错）。设置页「外观」小节三个分段选项，
默认跟随系统。`MaterialApp` 用 `theme` / `darkTheme` / `themeMode` 三件套。

### 8.4 迁移时踩到的坑

1. **`const` 与运行时颜色互斥**：`const BoxDecoration(color: c.x)` 全部要拆
   `const`，否则编译不过（41 处）。
2. **CustomPainter 不能取 context**：`_MeterPainter`、`_ChartPainter` 的颜色
   必须由外部传入（`meter: [c.ok, c.warn, c.bad]`），否则暗色下电平平条还是
   浅色主题的绿/黄/红。
3. **`Container(alignment: ...)` 会撑满**：它与 `Align(widthFactor: null)`
   等价，在有界约束下按最大宽度布局。`StatusBadge` 因此在 `Wrap` 里被拉成
   一条长条——改成 `Center(widthFactor: 1, heightFactor: 1)` 才按内容收缩。
4. **弹层没有 Material 祖先**：`Overlay` 里的文字会退回根部 DefaultTextStyle，
   已在面板里补透明 `Material`（见 §4.2 注）。
## 9. 设置页行式布局（v1.7.2 实装）

**取值来源**：`packages/ui/src/settings/SettingsPageParts.tsx` 的 `SettingsRow` /
`SettingsGroupCard`。

```tsx
<div className="border-t border-border px-4 py-3 first:border-t-0">
  <div className="grid items-center gap-4 grid-cols-[minmax(0,1fr)_192px]">
    <div className="min-w-0">
      <div className="text-ui-base font-medium text-foreground">{label}</div>
      <div className="mt-1 text-ui-base leading-6 text-foreground-subtle">{description}</div>
    </div>
    <div className="flex items-center justify-end gap-2">{control}</div>
  </div>
</div>
```

### 9.1 映射到 Flutter

| CSS | 令牌 | 值 |
|---|---|---|
| `grid-cols-[…_192px]` | `TokSettings.controlWidth` | 192（wide 变体 280） |
| `gap-4` | `TokSettings.columnGap` | 16 |
| `px-4 py-3` | `rowPadX / rowPadY` | 16 / 12 |
| `mt-1` | — | 4 |
| `leading-6` | — | 行高 24px（24/14 ≈ 1.714） |

`HbSettingsRow`：左列 `Expanded`（标题 14/500/正文色 + 描述 14/行高24/60%），
右列固定 192 且控件右对齐；除首行外顶部 1px 分隔线；可选 `detail` 整宽区块。
`HbSettingsGroup`：`rounded-xl + border + bg-card`，行之间靠行自身的上边框分隔
（不是 `Divider`）。设置页据此改成：设备名（输入框）/ 界面语言（下拉）/ 外观
（下拉）/ 开机自启（开关）/ 日志目录（按钮）一行一项。

### 9.2 语言与外观从分段按钮改成下拉框

ZCode 设置页的设置项一律用 `Select`，不用分段控件。改过来之后，语言选项的
文字必须**始终用各自语言**显示（中文 / English）——否则用户切到看不懂的语言
就再也找不回来。

### 9.3 一个连带的真 bug：组件主题里的 TextStyle 不带 CJK 回退

改完行式布局后，「打开日志目录」整串显示成 6 个方块。原因不是按钮本身：
**组件主题里的独立 `TextStyle` 不会继承 `ThemeData` 级的 `fontFamilyFallback`**，
而 `textButtonTheme` 的 `textStyle` 只写了 `fontSize/fontWeight/height`，没写字体族，
于是解析到一个没有中文字形的默认字体。

修法：加 `AppTheme.baseTextStyle`（`fontFamily` + `fontFamilyFallback`），凡是自建
`TextStyle` 一律从它 `copyWith` 起手。受影响并已修的三处：`textButtonTheme`、
`filledButtonTheme`、`segmentedButtonTheme`；另外 `valueIndicatorTextStyle`、
`tooltipTheme.textStyle`、`snackBarTheme.contentTextStyle` 原来只写了
`fontFamily` 没写回退，也一并改掉。已加回归测试守住。
### 9.4 运行页也统一（v1.7.3）

行式布局不能只落在设置页——采集端的「本机」「群组」原来是「卡片标题 + 标签在上、
控件在下、多个控件 320 宽并排」，和设置页两套观感。已改成同一套：

* `HbSettingsGroup(title: …)` 新增卡片标题参数（ZCode 卡片顶部的分组标题，
  下边框分隔）；
* 采集端「本机」= 设备名 / 采集设备 两行；「群组」= 群组名称 / 群组口令 两行；
* 这两处控件列用 `controlWidthWide`（280）而不是 192——设备友好名
  （「扬声器 (FxSound Audio Enhancer)」）在 192 下会被截断，280 是 ZCode 的
  wide 变体，仍在同一套规格内；
* `AudioDeviceDropdown.label` 改为可选（行式布局里标签由行标题承担）。

**副作用**：行式布局比原来的横排高约 40px，1120×780 下「开始发送」按钮被推到
视口外。页面本来就是可滚动的，真实用户会滚动；测试里的 `tester.tap` 不会自动
滚动，所以相关用例补了 `ensureVisible`。这是测试写法问题，不是布局缺陷。
### 9.5 分组标题必须在卡片外（v1.7.4 修正）

v1.7.2 我把分组标题做进了卡片里（卡内标题 + 下边框）——**方向错了**。ZCode 的
分组标题/描述始终在卡片**外侧**：

```
界面设置                            ← 卡片外，16px / 700 / 正文色
设置应用主题和界面文字大小。          ← 卡片外，14px / 60% 前景色
┌──────────────────────────────┐
│ 界面主题              [🌙 深色] │   ← 行，首行无上边框
├──────────────────────────────┤
│ 界面字号               [14 px] │
└──────────────────────────────┘
```

字号是**从实拍截图量的**（我们的源码快照 v3.17.1 里没有这一版设置页）：
2x 图下分组标题墨迹高 31px ≈ **16px 字号**，描述 28px = **14px**；
标题→描述间距 ≈13 逻辑，描述→卡片 ≈18 逻辑（实现取 8 与 16）。

`HbSettingsGroup` 因此改成：`title` / `description` 渲染在卡片外（`Column`
里先标题后描述再卡片），卡片只装行。全站统一应用：

| 页面 | 分组（标题在卡外） |
|---|---|
| 设置 | 界面设置（语言 / 外观）、通用（设备名 / 开机自启 / 日志）、诊断信息 |
| 采集端 | 本机（设备名 / 采集设备）、群组（名称 / 口令）、目标主机 |
| 接收端 | 运行设置（抖动档位 / 群组名称 / 群组口令 / 播放设备） |

接收端原来把「状态徽章 + 运行设置」塞在一张卡里，这次拆成两张：状态卡只放徽章，
运行设置独立成组。

### 9.6 窄屏必须堆叠（这次踩到的真溢出）

`HbSettingsRow` 第一版是固定「左列 + 16 + 右列 192/280」，360dp 窄屏下右列放不下，
**横向溢出 74px**。ZCode 的 wide 变体本来就是响应的：
`grid-cols-1 sm:grid-cols-[minmax(0,1fr)_280px]`——窄屏单列。

所以 `HbSettingsRow` 加了 `LayoutBuilder`：当可用宽度 < `controlWidth + 16 + 140`
时改为上下堆叠（标题在上、控件在下占满整宽）。默认变体（192）阈值 348、
wide 变体（280）阈值 436。
### 9.7 列表选中底色：用中性 selected，不要用 accent（v1.7.5）

目标主机的选中主机、侧栏导航、底部导航原来都用 `c.accent` 铺底。浅色下
`accent = #EBF4FF`（很淡的蓝）还行，**暗色下 `accent = #001D3D`（深海军蓝）**
就成了一大块蓝底，和目标主机的整体中性灰调性格格不入。

`accent` 是强调色（ZCode 里用于 focus/个别强调场景），不是列表选中底色。
ZCode 的列表项强调一律用中性 `bg-menu-hover`。这里改成中性的 `selected`：

| | 浅色 | 暗色 |
|---|---|---|
| `accent`（弃用） | `#EBF4FF` | `#001D3D` |
| `selected`（改用） | `#0D0D0D0D`（5% 黑 ≈ `#F2F2F2`） | `#FFFFFF1A`（10% 白 ≈ `#424242`） |

改动点三处：`sender_page` 的主机行、`shell_page` 的侧栏项与底部导航项。
文字/图标本来就是 `selected ? foreground : textSecondary`，换底色后对比度没问题。
回归测试断言"选中底色 R=G=B（无色相偏移）且不等于 accent"。
## 10. 左侧栏（v1.7.6 像素级对齐）

**取值来源**：ZCode 设置页侧栏的**实拍截图**（2x / 1181×730 逻辑）。源码快照
v3.17.1 里没有这一版设置导航面板，所以所有数值都是从图上量的，再用 Flutter
渲染回读像素校验（见下"双向校验"）。

### 10.1 量得的规格

| 项 | 值 | 依据 |
|---|---|---|
| 栏宽 | **270** | 侧栏/内容分界在 x=540（2x） |
| 侧栏底色 | **#2B2B2B** | 与 card 同色，比内容区亮 |
| 内容区底色 | #161616 | 采样 |
| 选中底 | **#414141** | 选中块采样 |
| 项高 | **32** | 选中块 y 348..411（2x） |
| 行距 | **36** | 相邻项文字中心差 36（153.8→189.8→226.0） |
| 圆角 | **12** | 角点内缩序列 17/14/12/9/5 反解出 R=24px(2x) |
| 列表左内距 | **9** | 项左边缘 |
| 项宽 | **237** | 项 9..246 |
| 图标 | **14** | 图标墨迹 x 20..34、y 高 14（`size-3.5`） |
| 图标与文字间距 | **9** | 图标右 34 → 文字左 43 |
| 文字 | **14px** | 字形带高 13 逻辑 |
| 小节标题 | 12px / #B3B3B3 | 「基础设置」字形带 11 逻辑 |

侧栏右边留 24 而不是 9，是因为 ZCode 那一侧固定留了滚动条槽位；照抄这个几何，
导航块宽度才和参考图一致。

### 10.2 双向校验

改完不是"看着像"，而是把 Flutter 的实测几何打出来对：

| | ZCode（截图量得） | 我们（RenderBox 实测） |
|---|---|---|
| 项 rect | 9..246 | `Rect 9.0..246.0` |
| 项高 | 32 | 32.0 |
| 图标 | x 20..34 | `Rect 20.0..34.0` |
| 文字 left | 43 | 43.0 |
| 侧栏底色 | #2B2B2B | 渲染像素 (43,43,43) |
| 内容底色 | #161616 | (22,22,22) |
| 选中底 | #414141 | (65,65,65) |

一条恒等式把这几个数字锁在一起：
`listPadLeft(9) + itemPadLeft(11) + iconSize(14) + iconGap(9) = 文字 left(43)`，
以及 `栏宽(270) − 左(9) − 右(24) = 项宽(237)`。两条都写成了断言。

### 10.3 结构性差异（有意保留）

ZCode 那一版侧栏还有：顶部品牌方块、`← 返回工作区` 按钮、分组标题
（基础设置 / 远程设备 / Agent 能力）、底部用户行。本项目的侧栏只有三个导航项
（采集端 / 接收端 / 设置），没有对应内容，所以只复刻**样式与几何**，没有凭空
造出分组和用户行。如果以后导航项变多，直接加 `TokNav.sectionFont` 的小节标题即可。
### 10.4 修正：图标盒是 16 不是 14（v1.7.7）

v1.7.6 我从截图量到图标**墨迹** 14（x 20..34），就把图标盒设成了 14 —— 这是
把"墨迹"当成了"盒子"。

lucide 图标是 24 视口、路径内缩约 2：`size-4`(16) 的图标墨迹约 13.3，正好
四舍五入到量到的 14。所以**盒子是 16、墨迹才是 14**。设成 14 的后果是整个
侧栏图标小一圈（用户第一眼就看出来了）。

修正后要保持"文字起点 43"不变，靠内外边距吸收多出来的 2px：

| | v1.7.6（盒 14） | v1.7.7（盒 16） |
|---|---|---|
| 图标盒 | 14 | **16** |
| 项内左距 | 11 | **10** |
| 图标与文字间距 | 9 | **8** |
| 恒等式 | 9+11+14+9 = 43 | **9+10+16+8 = 43** |

同理适用于下拉箭头那次修正（那里源码明确写 `size-3.5`，是另一回事，别再套用这里的换算）。

### 10.5 字体：中文回退要用 Microsoft YaHei **UI**

ZCode 的字体栈是 CSS `system-ui`。Windows 下 Latin 落 Segoe UI，中文落
**Microsoft YaHei UI**（系统 UI 变体，字形比普通 YaHei 稍窄/更"屏显"）。

我们原来的回退链把 `Microsoft YaHei` 排在 `Microsoft YaHei UI` 前面，实际
用的是普通雅黑，观感会偏粗、字面偏宽 —— 这就是"字体好像不太一样"的来源。
v1.7.7 把 UI 变体提到第一位。

（字号本身是对的：用户给的对比图里，我们每字符 28px、高 28，ZCode 每字符
28px、高 27 —— 差异在字形不在大小。）