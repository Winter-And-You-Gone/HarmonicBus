/**
 * Shared UI components, mirroring the Flutter widget set 1:1.
 *
 * The goal is that a screenshot of the HarmonyOS build and one of the Android
 * build are the same product: same palette, same card/field/button geometry,
 * same badge tones, same metre behaviour. Every number here comes from the
 * generated theme (ui-contract/tokens.json), never from a literal in a page —
 * that is what keeps the two platforms from drifting apart.
 */

import {
  BadgeSpec,
  CardSpec,
  Colors,
  ControlSpec,
  Dimens,
  MeterSpec,
  NoticeSpec,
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

/** 主/次按钮：主按钮黑底白字，次按钮透明底 + 1px 描边。 */
@Component
export struct HbButton {
  @Prop label: string = '';
  @Prop primary: boolean = true;
  @Prop isEnabled: boolean = true;
  onTap: () => void = () => {
  };

  build() {
    Button(this.label)
      .height(ControlSpec.buttonHeightMobile)
      .width('100%')
      .fontSize(ControlSpec.fieldFontMobile)
      .fontColor(this.primary ? Colors.onBrand : Colors.foreground)
      .backgroundColor(this.primary ? Colors.brandButton : Color.Transparent)
      .borderRadius(Dimens.radiusMd)
      .border({
        width: this.primary ? 0 : 1,
        color: this.primary ? Colors.brandButton : Colors.border,
      })
      .enabled(this.isEnabled)
      .opacity(this.isEnabled ? 1 : 0.5)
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
        .placeholderColor(Colors.textTertiary)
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
          .fontColor(Colors.textSecondary)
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
            .fontColor(this.selected === index ? Colors.foreground : Colors.textSecondary)
            .padding({ left: Dimens.sm, right: Dimens.sm, top: 4, bottom: 4 })
            .backgroundColor(this.selected === index ? Colors.panel : Color.Transparent)
            .borderRadius(Dimens.radiusSm)
            .border({
              width: this.selected === index ? 1 : 0,
              color: Colors.border,
            })
            .onClick(() => this.onSelect(index));
        },
        (label: string) => label,
      );
    }
    .padding(2)
    .backgroundColor(Colors.surface)
    .borderRadius(Dimens.radiusMd);
  }
}

/** 状态徽章：小圆角 rect（radius 4），浅底 + 深字 + 同色圆点，不是胶囊。 */
@Component
export struct HbBadge {
  @Prop label: string = '';
  @Prop tone: Tone = Tone.Neutral;

  build() {
    Row({ space: BadgeSpec.dotGap }) {
      Circle({ width: BadgeSpec.dotSize, height: BadgeSpec.dotSize })
        .fill(toneColor(this.tone));
      Text(this.label)
        .fontSize(BadgeSpec.font)
        .fontColor(toneColor(this.tone));
    }
    .padding({
      left: BadgeSpec.padX,
      right: BadgeSpec.padX,
      top: BadgeSpec.padY,
      bottom: BadgeSpec.padY,
    })
    .backgroundColor(toneBackground(this.tone))
    .borderRadius(Dimens.radiusSm)
    .border({ width: 1, color: withAlpha(toneColor(this.tone), BadgeSpec.borderAlpha) });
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

