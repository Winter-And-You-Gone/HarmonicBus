/**
 * Shared UI components, mirroring the Flutter widget set 1:1.
 *
 * The goal is that a screenshot of the HarmonyOS build and one of the Android
 * build are the same product: same palette, same card/field/button geometry,
 * same badge tones, same metre behaviour. Every number here comes from the
 * generated theme (ui-contract/tokens.json), never from a literal in a page —
 * that is what keeps the two platforms from drifting apart.
 *
 * # 为什么这些都是 @Component 而不是 @Builder（2026-11-04 实测）
 *
 * DevEco CodeLinter 的 `@performance/avoid-overusing-custom-component-check`
 * 会对本文件报 7 条「建议优先用 @Builder」。**照做会出 bug，别做。**
 *
 * 实测过程：把 `HbBadge` / `HbButton` / `HbSegmented` / `HbNotice` 改成全局
 * `@Builder` 函数（参数改为位置传值），编译通过、lint 通过、静态外观也正常，
 * 但接收端的「启动接收」点了之后：
 *
 * ```
 * 诊断: receiver: running=true    ← Rust 侧会话确实起来了
 *       ui: rxRunning=true        ← ArkTS 状态也确实是 true
 * 界面: 徽章仍显示「已停止」，按钮仍显示「启动接收」
 * ```
 *
 * 根因：全局 `@Builder` 是**普通函数调用**，`this.rxRunning` 作为实参求值后
 * 不会建立响应式依赖；而 `@Component` 的 `@Prop` 会把父组件状态绑进来。
 * 这些组件全都依赖页面状态（运行态、连接态、错误文案、选中项），所以必须
 * 保持组件形态。
 *
 * 真正该改 @Builder 的是**纯静态、无状态依赖**的装饰性片段——本文件里没有。
 * 该规则的 7 条警告属于误报，门禁只看 Error，不因它们失败。
 */

import {
  BadgeSpec,
  CardSpec,
  Colors,
  ControlSpec,
  Dimens,
  MeterSpec,
  NoticeSpec,
  SettingsSpec,
  TabsSpec,
  TextSize,
  Weights,
} from './generated/Theme';

/** Semantic tone for status badges, matching Flutter's `BadgeTone`. */
export enum Tone {
  Ok = 'ok',
  Warn = 'warn',
  Bad = 'bad',
  Info = 'info',
  Neutral = 'neutral',
}

/** 前景色（深字）。 */
export function toneColor(tone: Tone): string {
  switch (tone) {
    case Tone.Ok:
      return Colors.ok;
    case Tone.Warn:
      return Colors.warn;
    case Tone.Bad:
      return Colors.bad;
    case Tone.Info:
      return Colors.info;
    default:
      return Colors.neutral;
  }
}

/** 底色（极浅）。 */
export function toneBackground(tone: Tone): string {
  switch (tone) {
    case Tone.Ok:
      return Colors.okBg;
    case Tone.Warn:
      return Colors.warnBg;
    case Tone.Bad:
      return Colors.badBg;
    case Tone.Info:
      return Colors.infoBg;
    default:
      return Colors.neutralBg;
  }
}

const HEX_DIGITS = '0123456789ABCDEF';

/**
 * `#AARRGGBB` → 同色不同透明度（ArkUI 的 #AARRGGBB 颜色串）。
 *
 * Flutter 侧用 `withValues(alpha:)` 画描边，这里没有等价 API，于是直接换
 * alpha 字节，保证两端的"淡描边"是同一个数值。
 */
export function withAlpha(colour: string, alpha: number): string {
  let rgb = colour;
  if (colour.length === 9) {
    rgb = colour.substring(3);
  } else if (colour.length === 7) {
    rgb = colour.substring(1);
  }
  let value = Math.round(alpha * 255);
  if (value < 0) {
    value = 0;
  }
  if (value > 255) {
    value = 255;
  }
  const high = HEX_DIGITS.charAt(Math.floor(value / 16));
  const low = HEX_DIGITS.charAt(value % 16);
  return `#${high}${low}${rgb}`;
}

// ---------------------------------------------------------------------------
// 布局原子
// ---------------------------------------------------------------------------

/** 统一卡片：白底 + 1px 描边 + radius 8，无阴影（ZCode 靠描边分层）。 */
@Component
export struct HbCard {
  @Prop title: string = '';
  @BuilderParam content: () => void = this.emptyContent;

  @Builder
  emptyContent() {
  }

  build() {
    Column({ space: Dimens.sm }) {
      if (this.title.length > 0) {
        Text(this.title)
          .fontSize(TextSize.titleSmall)
          .fontWeight(FontWeight.Bold)
          .fontColor(Colors.foreground);
      }
      this.content();
    }
    .width('100%')
    .padding(CardSpec.pad)
    .backgroundColor(Colors.card)
    .borderRadius(CardSpec.radius)
    .border({ width: CardSpec.borderWidth, color: Colors.border })
    .alignItems(HorizontalAlign.Start);
  }
}

/** 页内提示条（静音采集 / 连接问题 / 平台不支持）。 */
@Component
export struct HbNotice {
  @Prop message: string = '';
  @Prop tone: Tone = Tone.Warn;

  build() {
    Row({ space: NoticeSpec.iconGap }) {
      Circle({ width: NoticeSpec.iconSize / 2, height: NoticeSpec.iconSize / 2 })
        .fill(toneColor(this.tone));
      Text(this.message)
        .fontSize(TextSize.bodySmall)
        .fontColor(toneColor(this.tone))
        .layoutWeight(1);
    }
    .width('100%')
    .padding({ left: NoticeSpec.padX, right: NoticeSpec.padX, top: NoticeSpec.padY, bottom: NoticeSpec.padY })
    .backgroundColor(withAlpha(toneColor(this.tone), 0.08))
    .borderRadius(NoticeSpec.radius)
    .border({ width: 1, color: withAlpha(toneColor(this.tone), 0.25) })
    .alignItems(VerticalAlign.Top);
  }
}

/**
 * 主/次按钮：与 Flutter 的 FilledButton / OutlinedButton 同一份几何。
 *
 * ArkUI 的 `Button(label)` 默认是 **Capsule**（胶囊）形状，`borderRadius` 压不住它——
 * 实测就是一个椭圆按钮，而 Flutter 那边是 radius 8 的圆角矩形。
 * 必须`type: ButtonType.Normal` 才能拿到矩形底座。
 *
 * 宽度与 Flutter 一致是“包住内容”（minimumSize Size(0, h) + 水平内距），
 * 不是整行：状态卡里它和徽章同行，拉满会把徽章挤掉。
 */
@Component
export struct HbButton {
  @Prop label: string = '';
  @Prop primary: boolean = true;
  @Prop isEnabled: boolean = true;
  /** 自适应宽度：用于与徽章同行的状态按钮（对齐 Flutter 的 FilledButton.icon）。 */
  @Prop compact: boolean = false;
  /**
   * 开关态：决定图标是 play 还是 stop。
   *
   * Flutter 那边是 `Icon(running ? stop_outlined : play_arrow_outlined, size: 16)`，
   * 图标和文案同步切换。
   */
  @Prop running: boolean = false;
  onTap: () => void = () => {
  };

  @Styles
  pressedStyle() {
    .opacity(0.86)
  }

  /**
   * 不用 ArkUI 的 `Button`，直接用样式化的 `Row`。
   *
   * 两个实测坑：
   * 1. `Button` 对 `.borderRadius()` 不生效——`Capsule` 下是胶囊、`Normal` 下是锐角，
   *    两种都不会按传入半径圆角；而 Flutter 那边是 radius 8。
   * 2. `Button` 带 builder 子组件时 `.width('auto')` 不收紧，会把按钮撑到溢出卡片。
   *
   * `Row` 没有这两个问题：宽度默认包住内容，背景按传入半径圆角。
   */
  build() {
    Row({ space: 6 }) {
      Image(this.running ? $rawfile('ic_stop.svg') : $rawfile('ic_play.svg'))
        .width(ControlSpec.iconSize)
        .height(ControlSpec.iconSize)
        .fillColor(this.primary ? Colors.primaryForeground : Colors.foreground)
        .objectFit(ImageFit.Contain);
      Text(this.label)
        .fontSize(ControlSpec.fieldFontMobile)
        .fontWeight(Weights.regular)
        .fontColor(this.primary ? Colors.primaryForeground : Colors.foreground);
    }
    .height(ControlSpec.buttonHeightMobile)
    .width(this.compact ? 'auto' : '100%')
    .padding({ left: ControlSpec.buttonPadX, right: ControlSpec.buttonPadX })
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.primary ? Colors.brandButton : Color.Transparent)
    .borderRadius(ControlSpec.radius)
    .border({
      width: this.primary ? 0 : 1,
      color: this.primary ? Colors.brandButton : Colors.border,
    })
    .clip(true)
    .enabled(this.isEnabled)
    .opacity(this.isEnabled ? 1 : 0.5)
    .stateStyles({ pressed: this.pressedStyle })
    .onClick(() => this.onTap());
  }
}

/**
 * 文本输入框：与 Flutter 的 HbTextField 同一份几何。
 *
 * 标签用"浮到描边上"的静态样式（ArkUI 没有浮动标签原语），视觉上等同
 * Flutter 输入框填充后的状态；高度/字号/描边/圆角/内边距全部取令牌。
 */
@Component
export struct HbField {
  @Prop label: string = '';
  @Prop hint: string = '';
  @Prop text: string = '';
  @Prop isEnabled: boolean = true;
  @Prop password: boolean = false;
  onText: (value: string) => void = () => {
  };

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      TextInput({ text: this.text, placeholder: this.hint })
        .height(ControlSpec.fieldHeightMobile)
        .width('100%')
        .fontSize(ControlSpec.fieldFontMobile)
        .fontColor(Colors.foreground)
        .placeholderColor(Colors.foregroundSubtlest)
        .backgroundColor(Colors.input)
        .borderRadius(Dimens.radiusMd)
        .border({ width: 1, color: Colors.border })
        .padding({ left: ControlSpec.fieldPadXMobile, right: ControlSpec.fieldPadXMobile })
        .enabled(this.isEnabled)
        .type(this.password ? InputType.Password : InputType.Normal)
        .onChange((value: string) => this.onText(value));
      if (this.label.length > 0) {
        Text(this.label)
          .fontSize(ControlSpec.fieldLabelFontMobile)
          .fontColor(Colors.foregroundSubtle)
          .backgroundColor(this.isEnabled ? Colors.card : Colors.sidebar)
          .padding({ left: 4, right: 4 })
          .margin({ left: ControlSpec.fieldPadXMobile, top: -7 });
      }
    }
    .width('100%')
    .alignContent(Alignment.TopStart);
  }
}

/** 分段控件：浅灰槽 + 白底选中项（对应 Flutter 的 HbSegmentedGroove）。 */
@Component
export struct HbSegmented {
  @Prop options: string[] = [];
  @Prop selected: number = 0;
  onSelect: (index: number) => void = () => {
  };

  build() {
    Row({ space: 2 }) {
      ForEach(
        this.options,
        (label: string, index: number) => {
          Text(label)
            .fontSize(TextSize.labelMedium)
            .fontColor(this.selected === index ? Colors.foreground : Colors.foregroundSubtle)
            .padding({ left: Dimens.sm, right: Dimens.sm, top: 4, bottom: 4 })
            .backgroundColor(this.selected === index ? Colors.panel : Color.Transparent)
            .borderRadius(TabsSpec.itemRadius)
            .border({
              width: this.selected === index ? 1 : 0,
              color: Colors.border,
            })
            .onClick(() => this.onSelect(index));
        },
        (label: string) => label,
      );
    }
    .padding(TabsSpec.pad)
    .backgroundColor(Colors.muted)
    .borderRadius(TabsSpec.radius);
  }
}

/** 状态徽章：ZCode `badge` —— 胶囊（rounded-full）、高 20、px-2、10px 字、无圆点。 */
@Component
export struct HbBadge {
  @Prop label: string = '';
  @Prop tone: Tone = Tone.Neutral;

  build() {
    Row() {
      Text(this.label)
        .fontSize(BadgeSpec.font)
        .fontWeight(FontWeight.Bold)
        .fontColor(toneColor(this.tone));
    }
    .height(BadgeSpec.height)
    .alignItems(VerticalAlign.Center)
    .padding({
      left: BadgeSpec.padX,
      right: BadgeSpec.padX,
      top: BadgeSpec.padY,
      bottom: BadgeSpec.padY,
    })
    .backgroundColor(toneBackground(this.tone))
    .borderRadius(Dimens.radiusFull);
  }
}

// ---------------------------------------------------------------------------
// 电平表 / 指标历史（命令式，页面持有实例）
// ---------------------------------------------------------------------------

/** Level metre colours: green → amber → red across -60..0 dBFS. */
export function meterColour(fraction: number): string {
  if (fraction < 0.5) {
    return Colors.ok;
  }
  if (fraction < 0.8) {
    return Colors.warn;
  }
  return Colors.bad;
}

/**
 * Smoothing state for one metre, mirroring Flutter `LevelBarState`:
 * attack fast (0.55), release slow (0.18), peak held ~1 s then decayed.
 *
 * Kept as a plain class so a page can hold one per source and drive it from
 * the 1 Hz snapshot without allocating per frame.
 */
export class LevelMeter {
  private fraction: number = 0;
  private peak: number = 0;
  private holdTicks: number = 0;

  /** Push a new dBFS reading and return the interpolated fraction. */
  update(dbfs: number): number {
    const target = LevelMeter.normalise(dbfs);
    const k = target > this.fraction ? MeterSpec.attack : MeterSpec.release;
    const next = this.fraction + (target - this.fraction) * k;
    if (Math.abs(next - target) < 0.002) {
      this.fraction = target;
      this.peak = target;
      this.holdTicks = 0;
      return this.fraction;
    }
    this.fraction = next;
    if (this.fraction >= this.peak) {
      this.peak = this.fraction;
      this.holdTicks = 0;
    } else {
      this.holdTicks++;
      if (this.holdTicks > MeterSpec.peakHoldTicks) {
        const decayed = this.peak - 0.04;
        this.peak = decayed > this.fraction ? decayed : this.fraction;
      }
    }
    return this.fraction;
  }

  get current(): number {
    return this.fraction;
  }

  get peakMark(): number {
    return this.peak;
  }

  get colour(): string {
    return meterColour(this.fraction);
  }

  static normalise(dbfs: number): number {
    const span = MeterSpec.maxDb - MeterSpec.minDb;
    const f = (dbfs - MeterSpec.minDb) / span;
    return f < 0 ? 0 : f > 1 ? 1 : f;
  }
}

/** One point of the metrics history. */
export interface MetricSample {
  /** ms since epoch; used only for ordering/decimation. */
  at: number;
  rttMs: number;
  bufferedMs: number;
}

/**
 * Ring buffer of 1 Hz samples (5 minutes, same capacity as the Flutter chart)
 * with plain min/max scaling. No third-party chart dependency on either side.
 */
export class MetricHistory {
  static readonly CAPACITY: number = 300;
  private samples: MetricSample[] = [];

  push(sample: MetricSample): void {
    this.samples.push(sample);
    if (this.samples.length > MetricHistory.CAPACITY) {
      this.samples.shift();
    }
  }

  clear(): void {
    this.samples = [];
  }

  get size(): number {
    return this.samples.length;
  }

  /** Downsample to at most `maxPoints` for the canvas. */
  points(maxPoints: number, pick: (s: MetricSample) => number): number[] {
    if (this.samples.length === 0) {
      return [];
    }
    const step = Math.max(1, Math.ceil(this.samples.length / maxPoints));
    const out: number[] = [];
    for (let i = 0; i < this.samples.length; i += step) {
      out.push(pick(this.samples[i]));
    }
    return out;
  }

  static max(values: number[]): number {
    let m = Number.NEGATIVE_INFINITY;
    for (const v of values) {
      if (v > m) {
        m = v;
      }
    }
    return m === Number.NEGATIVE_INFINITY ? 0 : m;
  }
}

/** Spacing helper so pages never invent their own numbers. */
export class Gap {
  static readonly xs: number = Dimens.xs;
  static readonly sm: number = Dimens.sm;
  static readonly md: number = Dimens.md;
  static readonly lg: number = Dimens.lg;
  static readonly xl: number = Dimens.xl;
  static readonly radiusSm: number = Dimens.radiusSm;
  static readonly radiusMd: number = Dimens.radiusMd;
  static readonly radiusLg: number = Dimens.radiusLg;
  static readonly title: number = TextSize.titleLarge;
  static readonly heading: number = TextSize.titleSmall;
  static readonly body: number = TextSize.bodyMedium;
  static readonly label: number = TextSize.labelLarge;
  static readonly caption: number = TextSize.bodySmall;
  static readonly micro: number = TextSize.labelSmall;
  static readonly regular: number = Weights.regular;
  static readonly strong: number = Weights.strong;
}

/**
 * 设置项分组：**分组标题/描述在卡片外面**，卡片里只有行。
 *
 * 与 Flutter 的 `HbSettingsGroup` 同一份版式：
 * ```
 * 运行设置                       ← 16px / 700 / 正文色（卡片外）
 * 描述文字。                     ← 14px / 60% 前景色（卡片外）
 * ┌───────────────────────────┐
 * │ 抖动档位            [有线·15 Wi-Fi·40 稳定·85] │
 * ├───────────────────────────┤
 * │ 群组名称            [            ] │
 * └───────────────────────────┘
 * ```
 * 标题**不要**放进卡片里——ZCode 的分组标题始终在卡片外侧。
 */
@Component
export struct HbSettingsGroup {
  @Prop title: string = '';
  @Prop description: string = '';
  @BuilderParam content: () => void = this.emptyContent;

  @Builder
  emptyContent() {
  }

  build() {
    Column({ space: 0 }) {
      if (this.title.length > 0) {
        Text(this.title)
          .fontSize(TextSize.headlineMedium)
          .fontWeight(Weights.strong)
          .fontColor(Colors.foreground)
          .width('100%')
          .textAlign(TextAlign.Start);
      }
      if (this.description.length > 0) {
        Text(this.description)
          .fontSize(TextSize.bodyMedium)
          .fontColor(Colors.foregroundSubtle)
          .width('100%')
          .margin({ top: Dimens.sm })
          .textAlign(TextAlign.Start);
      }
      Column() {
        this.content();
      }
      .width('100%')
      .margin({ top: Dimens.lg })
      .backgroundColor(Colors.card)
      .borderRadius(CardSpec.radius)
      .border({ width: CardSpec.borderWidth, color: Colors.border })
      .clip(true);
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start);
  }
}

/**
 * 设置项单行：左标题（+描述），右控件，非首行带上分隔线。
 *
 * **永远不堆叠**：宽度不够时收窄右列控件，而不是把整行变成上下两行。
 * 之前照搬 ZCode 的窄屏单列规则，输入框会占满整行，
 * 卡片被拉得很长，与 Flutter 实际观感不符。
 */
@Component
export struct HbSettingsRow {
  @Prop title: string = '';
  @Prop description: string = '';
  /** 右列宽度上限；ZCode 默认 192，wide 变体 280。 */
  @Prop controlWidth: number = SettingsSpec.controlWidth;
  @Prop isFirst: boolean = false;
  /**
   * 右列能被压到的最小宽度。
   *
   * 窄屏时不堆叠、改为收窄控件列；但三档分段控件压窄会变成
   * 「有…」「Wi-…」「稳…」。所以每类控件自报下限：
   * 输入框 140，分段控件 240。连「标签下限 + 它」都放不下时才堆叠。
   */
  @Prop minControlWidth: number = 140;
  /** 测得行内容宽后算出的右列实际宽度。 */
  @State private fittedWidth: number = 0;
  /** 容器太窄、连最小标签 + 最小控件都放不下时改上下堆叠。 */
  @State private stacked: boolean = false;
  /** 右侧控件；为空时整行只有文字（纯说明行）。 */
  @BuilderParam control: () => void = this.emptyControl;

  @Builder
  emptyControl() {
  }

  @Builder
  labelBlock() {
    Column({ space: 0 }) {
        Text(this.title)
          .fontSize(TextSize.bodyMedium)
          // Flutter 用 weightMedium；令牌里 font-medium(500) 映射到 700，
          // 两端才是同一档。
          .fontWeight(Weights.strong)
          .fontColor(Colors.foreground)
          .lineHeight(TextSize.bodyMedium * 1.2)
          .width('100%')
          .textAlign(TextAlign.Start);
        if (this.description.length > 0) {
          Text(this.description)
            .fontSize(TextSize.bodyMedium)
            .fontColor(Colors.foregroundSubtle)
            .lineHeight(24)
            .width('100%')
            .margin({ top: 4 })
            .textAlign(TextAlign.Start);
        }
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start);
  }

  build() {
    Column() {
      if (this.stacked) {
        Column() {
          this.labelBlock();
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start);

        Row() {
          this.control();
        }
        .width('100%')
        .margin({ top: Dimens.sm })
        .justifyContent(FlexAlign.Start);
      } else {
        Row() {
          this.labelBlock();

          Blank().width(SettingsSpec.columnGap);

          Row() {
            this.control();
          }
          .width(this.fittedWidth > 0 ? this.fittedWidth : this.controlWidth)
          .justifyContent(FlexAlign.End);
        }
        .width('100%')
        .alignItems(VerticalAlign.Center);
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding({
      left: SettingsSpec.rowPadX,
      right: SettingsSpec.rowPadX,
      top: SettingsSpec.rowPadY,
      bottom: SettingsSpec.rowPadY,
    })
    .border(
      this.isFirst
        ? { width: { top: 0 } }
        : { width: { top: CardSpec.borderWidth }, color: Colors.border },
    )
    .onAreaChange((_old: Area, area: Area) => {
      // Flutter 的 LayoutBuilder 在 padding 内侧量；onAreaChange 给的是含 padding 的外宽。
      const inner = Number(area.width) - SettingsSpec.rowPadX * 2;
      const available = inner - SettingsSpec.columnGap;
      // 与 Flutter 同一判据：放不下「标签下限 96 + 控件下限」就堆叠。
      const stack = available < 96 + this.minControlWidth;
      const fitted = available - 96;
      const next = fitted > this.controlWidth
        ? this.controlWidth
        : (fitted < this.minControlWidth ? this.minControlWidth : fitted);
      if (next !== this.fittedWidth) {
        this.fittedWidth = next;
      }
      if (stack !== this.stacked) {
        this.stacked = stack;
      }
    });
  }
}
