/**
 * Shared UI components, mirroring the Flutter widget set 1:1.
 *
 * The goal is that a screenshot of the HarmonyOS build and one of the Android
 * build are the same product: same palette, same card/field/button geometry,
 * same badge tones, same metre behaviour. Every number here comes from the
 * generated theme (ui-contract/tokens.json), never from a literal in a page —
 * that is what keeps the two platforms from drifting apart.
 *
 * # 为什么这些用 @Builder 而不是 @Component（2026-11-04）
 *
 * DevEco CodeLinter 的 `@performance/avoid-overusing-custom-component-check`
 * 要求将纯展示型小组件改为 @Builder 。**这条建议是对的**，
 * 但必须用对传参方式。
 *
 * 官方文档（FAQ faqs-arkui-1078）：@Builder 参数……
 *
 * | 传参方式 | 参数变化时能否刷新 UI |
 * | --- | --- |
 * | 按值传递（位置传原始值） | **不能** |
 * | 按引用传递（传对象字面量） | 能 |
 *
 * 所以这里一律用**单个对象参数**（`类名 Params`），调用点直接传
 * `{ ... }` 字面量——这才是按引用，状态变化才会重绘。
 *
 * 实测踩过的坑：一开始改成位置传参（`HbButton(label, true, running, ...)`），
 * 编译、lint、静态外观全部正常，但点「启动接收」后徽章仍显示「已停止」——
 * 因为按值传递不会因参数变化而刷新。当时误判为“规则误报”，实际是写法错了。
 *
 * 改成对象字面量后真机验证通过（2026-11-04）：
 * 点「启动接收」徽章已停止→运行中、按钮启动→停止；
 * 点「停止接收」反向回到已停止；点分段控件“稳定·85”选中态与
 * 顶部提示文字同步更新。
 */

import {
  BadgeSpec,
  CardSpec,
  Colors,
  ControlSpec,
  Dimens,
  MeterSpec,
  NoticeSpec,
  SelectSpec,
  SettingsSpec,
  SwitchSpec,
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

/** 页内提示条（静音采集 / 平台不支持）。 */
/** HbNotice 参数。调用点直接传字面量以触发按引用传递。 */
export class HbNoticeParams {
  message: string = '';
  tone: Tone = Tone.Warn;
  /**
   * 可选图标（$rawfile 的 svg）。Flutter 侧传的是具名图标（volume_off 等）；
   * 不传（null）则退化为同色圆点。用 Resource | null 而不是 ResourceStr：
   * 联合类型上取 .length 需要收窄，ArkTS 对 Resource 没有该属性。
   */
  icon: Resource | null = null;
}

@Builder
export function HbNotice(p: HbNoticeParams) {
  Row({ space: NoticeSpec.iconGap }) {
    if (p.icon !== null) {
      Image(p.icon)
        .width(NoticeSpec.iconSize)
        .height(NoticeSpec.iconSize)
        .fillColor(toneColor(p.tone))
        .objectFit(ImageFit.Contain);
    } else {
      Circle({ width: NoticeSpec.iconSize / 2, height: NoticeSpec.iconSize / 2 })
        .fill(toneColor(p.tone));
    }
    Text(p.message)
      .fontSize(TextSize.bodySmall)
      .fontColor(toneColor(p.tone))
      .layoutWeight(1);
  }
  .width('100%')
  .padding({ left: NoticeSpec.padX, right: NoticeSpec.padX, top: NoticeSpec.padY, bottom: NoticeSpec.padY })
  .backgroundColor(withAlpha(toneColor(p.tone), 0.08))
  .borderRadius(NoticeSpec.radius)
  .border({ width: 1, color: withAlpha(toneColor(p.tone), 0.25) })
  .alignItems(VerticalAlign.Top);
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
/** HbButton 参数。调用点直接传字面量以触发按引用传递。 */
export class HbButtonParams {
  label: string = '';
  primary: boolean = true;
  isEnabled: boolean = true;
  /** 自适应宽度：用于与徽章同行的状态按钮（对齐 Flutter 的 FilledButton.icon）。 */
  compact: boolean = false;
  /**
   * 开关态：决定图标是 play 还是 stop。
   *
   * Flutter 那边是 `Icon(running ? stop_outlined : play_arrow_outlined, size: 16)`，
   * 图标和文案同步切换。
   */
  running: boolean = false;
  onTap: () => void = () => {
  };
}

/**
 * 按下反馈。全局 @Styles：@Builder 里没有 `this`，
 * 原来写在组件内部的 @Styles 方法用不了。
 */
@Styles
function pressedStyle() {
  .opacity(0.86)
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
@Builder
export function HbButton(p: HbButtonParams) {
  Row({ space: 8 }) {
    Image(p.running ? $rawfile('ic_stop.svg') : $rawfile('ic_play.svg'))
      .width(ControlSpec.iconSize)
      .height(ControlSpec.iconSize)
      .fillColor(p.primary ? Colors.primaryForeground : Colors.foreground)
      .objectFit(ImageFit.Contain);
    Text(p.label)
      .fontSize(ControlSpec.fieldFontMobile)
      .fontWeight(Weights.regular)
      .fontColor(p.primary ? Colors.primaryForeground : Colors.foreground);
  }
  .height(ControlSpec.buttonHeightMobile)
  .width(p.compact ? 'auto' : '100%')
  // 触摸档内距是 buttonPadXMobile(12)；桌面档 10 只在 Windows 生效。
  .padding({ left: ControlSpec.buttonPadXMobile, right: ControlSpec.buttonPadXMobile })
  .justifyContent(FlexAlign.Center)
  .backgroundColor(p.primary ? Colors.brandButton : Color.Transparent)
  .borderRadius(ControlSpec.radius)
  .border({
    width: p.primary ? 0 : 1,
    color: p.primary ? Colors.brandButton : Colors.border,
  })
  .clip(true)
  .enabled(p.isEnabled)
  .opacity(p.isEnabled ? 1 : 0.5)
  .stateStyles({ pressed: pressedStyle })
  .onClick(() => p.onTap());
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
        // 圆角与 Flutter 的 hbControlDecoration 同源：control.radius = 8，
        // 不是 Dimens.radiusMd(6)。两者不一致时输入框和下拉框会高矮胖瘦不同。
        .borderRadius(ControlSpec.radius)
        .border({ width: 1, color: Colors.border })
        .padding({ left: ControlSpec.fieldPadXMobile, right: ControlSpec.fieldPadXMobile })
        .enabled(this.isEnabled)
        .type(this.password ? InputType.Password : InputType.Normal)
      // 关掉系统自带的「显示/隐藏密码」眼睛图标：用户在 2026-11-08 要求去掉，
      // 两端输入框只保留纯文本/密文输入，不带额外按钮。
      .showPasswordIcon(false)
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
/** HbSegmented 参数。调用点直接传字面量以触发按引用传递。 */
export class HbSegmentedParams {
  options: string[] = [];
  /**
   * 可选副文案（与 options 等长，缺省项可为空串）：给了就排成上下两行。
   *
   * 四档并排时「有线 · 15」这种单行串在窄屏上会被压成「有线 ·…」；
   * 拆成两行后每档只需容纳最宽的一个词（Wi-Fi / 稳定），宽度立刻够用。
   */
  subLabels?: string[];
  /** 各段等宽撑满（四档并排时用；语言/主题这种短文案用默认自适应即可）。 */
  stretch?: boolean = false;
  selected: number = 0;
  onSelect: (index: number) => void = () => {
  };
}

/** 分段控件：浅灰槽 + 白底选中项（对应 Flutter 的 HbSegmentedGroove）。 */
@Builder
export function HbSegmented(p: HbSegmentedParams) {
  Row({ space: 2 }) {
    ForEach(
      p.options,
      (label: string, index: number) => {
        Column({ space: 1 }) {
          Text(label)
            .fontSize(TextSize.labelSmall)
            .fontColor(p.selected === index ? Colors.foreground : Colors.foregroundSubtle)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
          if (p.subLabels !== undefined && p.subLabels.length > index &&
            p.subLabels[index].length > 0) {
            Text(p.subLabels[index])
              // 与 Flutter 的 HbSegmentChip 同源：labelSmall - 1 = 11。
              .fontSize(TextSize.labelSmall - 1)
              .fontColor(p.selected === index ? Colors.foregroundSubtle : Colors.foregroundSubtlest)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis });
          }
        }
        .alignItems(HorizontalAlign.Center)
        .justifyContent(FlexAlign.Center)
        .layoutWeight(p.stretch === true ? 1 : 0)
        .padding({ left: Dimens.sm, right: Dimens.sm, top: 3, bottom: 3 })
        .backgroundColor(p.selected === index ? Colors.panel : Color.Transparent)
        .borderRadius(TabsSpec.itemRadius)
        .border({
          width: p.selected === index ? 1 : 0,
          color: Colors.border,
        })
        .onClick(() => p.onSelect(index));
      },
      (label: string) => label,
    );
  }
  .width(p.stretch === true ? '100%' : 'auto')
  .padding(TabsSpec.pad)
  .backgroundColor(Colors.muted)
  .borderRadius(TabsSpec.radius);
}

/** 状态徽章：ZCode `badge` —— 胶囊（rounded-full）、高 20、px-2、10px 字、无圆点。 */
/** HbBadge 参数。调用点直接传字面量以触发按引用传递。 */
export class HbBadgeParams {
  label: string = '';
  tone: Tone = Tone.Neutral;
}

@Builder
export function HbBadge(p: HbBadgeParams) {
  Row() {
    Text(p.label)
      .fontSize(BadgeSpec.font)
      .fontWeight(FontWeight.Bold)
      .fontColor(toneColor(p.tone));
  }
  .height(BadgeSpec.height)
  .alignItems(VerticalAlign.Center)
  .padding({
    left: BadgeSpec.padX,
    right: BadgeSpec.padX,
    top: BadgeSpec.padY,
    bottom: BadgeSpec.padY,
  })
  .backgroundColor(toneBackground(p.tone))
  .borderRadius(Dimens.radiusFull);
}

// ---------------------------------------------------------------------------
// 开关 / 静音钮 / 增益滑条 / 下拉框 —— 与 Flutter 侧同名控件同一份几何
// ---------------------------------------------------------------------------

/**
 * 开关：令牌 SwitchSpec（32×18 胶囊、thumb 16、开=primary、关=primary@30%、
 * thumb=primary-foreground）。替代系统 Toggle：原生 Toggle 尺寸配色是
 * 系统默认，与安卓的令牌开关对不上。
 */
@Component
export struct HbSwitch {
  @Prop isOn: boolean = false;
  @Prop isEnabled: boolean = true;
  onSwitch: (value: boolean) => void = () => {
  };

  build() {
    Stack({ alignContent: Alignment.Start }) {
      Row()
        .width(SwitchSpec.width)
        .height(SwitchSpec.height)
        .backgroundColor(this.isOn
          ? Colors.primary
          : withAlpha(Colors.primary, SwitchSpec.trackOffAlpha))
        .borderRadius(SwitchSpec.height / 2);
      Circle({ width: SwitchSpec.thumbSize, height: SwitchSpec.thumbSize })
        .fill(Colors.primaryForeground)
        .margin({ left: this.isOn ? SwitchSpec.width - SwitchSpec.thumbSize - 1 : 1 })
        .animation({ duration: 100, curve: Curve.EaseOut });
    }
    .width(SwitchSpec.width)
    .height(SwitchSpec.height)
    .opacity(this.isEnabled ? 1 : SwitchSpec.disabledOpacity)
    .enabled(this.isEnabled)
    .onClick(() => {
      if (this.isEnabled) {
        this.onSwitch(!this.isOn);
      }
    });
  }
}

/** 静音按钮参数。 */
export class HbMuteButtonParams {
  muted: boolean = false;
  onTap: () => void = () => {
  };
}

/**
 * 静音按钮：未静音为白底描边图标钮，静音后浅红底红图标（rect，非胶囊）。
 * 与 Flutter 的 MuteButton 同一规格：32×32、radius 6、图标 16。
 */
@Builder
export function HbMuteButton(p: HbMuteButtonParams) {
  Row() {
    Image(p.muted ? $rawfile('ic_volume_off.svg') : $rawfile('ic_volume_up.svg'))
      .width(ControlSpec.iconSize)
      .height(ControlSpec.iconSize)
      .fillColor(p.muted ? Colors.bad : Colors.foregroundSubtle)
      .objectFit(ImageFit.Contain);
  }
  .width(ControlSpec.buttonHeight)
  .height(ControlSpec.buttonHeight)
  .justifyContent(FlexAlign.Center)
  .backgroundColor(p.muted ? Colors.badBg : Colors.panel)
  .borderRadius(Dimens.radiusMd)
  .border({
    width: 1,
    color: p.muted ? withAlpha(Colors.bad, 0.24) : Colors.border,
  })
  .stateStyles({ pressed: pressedStyle })
  .onClick(() => p.onTap());
}

/** 增益滑条参数（dB）。 */
export class HbGainSliderParams {
  value: number = 0;
  /** 1dB 步进的整数回调（与 Flutter 的 divisions 一致）。 */
  onChanged: (db: number) => void = () => {
  };
}

/**
 * 增益滑条：UI 契约 -60..+12 dB、1dB 步进；细轨 3px + 12px 圆形滑块，
 * 主色前景黑。与 Flutter 的 DbSlider 同一份几何。
 */
@Builder
export function HbGainSlider(p: HbGainSliderParams) {
  Slider({
    value: p.value,
    min: -60,
    max: 12,
    step: 1,
    style: SliderStyle.OutSet,
  })
    .width('100%')
    .trackThickness(3)
    .blockSize({ width: 12, height: 12 })
    .blockColor(Colors.foreground)
    .trackColor(Colors.track)
    .selectedColor(Colors.foreground)
    .padding({ left: 6, right: 6 })
    .onChange((value: number) => p.onChanged(Math.round(value)));
}

/**
 * 下拉框：ZCode select 的复刻（触发器=输入框同款外框，箭头 chevron 14px；
 * 展开面板白底 1px 描边 radius 8 轻投影，项高 44（触摸），选中项无底色
 * 只在右侧显示勾）。触发器描边随展开加深，与 Flutter 的 hbControlBorderColor
 * 同一状态机。
 */
@Component
export struct HbSelect {
  @Prop options: string[] = [];
  @Prop selected: number = 0;
  /** 面板宽度：与触发器同宽（设置行右列宽）。 */
  @Prop panelWidth: number = 280;
  onSelect: (index: number) => void = () => {
  };
  @State private open: boolean = false;

  @Builder
  panel() {
    Column({ space: 2 }) {
      ForEach(this.options, (label: string, index: number) => {
        Row() {
          Text(label)
            .fontSize(ControlSpec.fieldFontMobile)
            .fontColor(Colors.foreground)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1);
          if (index === this.selected) {
            Image($rawfile('ic_check.svg'))
              .width(16)
              .height(16)
              .fillColor(Colors.foreground)
              .objectFit(ImageFit.Contain);
          }
        }
        .width('100%')
        .height(SelectSpec.itemMinHeightMobile)
        .padding({ left: SelectSpec.itemPadX, right: SelectSpec.itemPadX })
        .borderRadius(Dimens.radiusMd)
        .onClick(() => {
          this.open = false;
          this.onSelect(index);
        });
      }, (label: string) => label)
    }
    .width(this.panelWidth)
    .padding(SelectSpec.panelPad)
    .backgroundColor(Colors.menu)
    .borderRadius(ControlSpec.radius)
    .border({ width: 1, color: Colors.border })
    .shadow({ radius: 8, color: '#1A000000', offsetY: 3 });
  }

  build() {
    Row() {
      Text(this.options.length > this.selected && this.selected >= 0
        ? this.options[this.selected] : '')
        .fontSize(ControlSpec.fieldFontMobile)
        .fontColor(Colors.foreground)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1);
      Image($rawfile('ic_expand_more.svg'))
        .width(14)
        .height(14)
        .fillColor(Colors.foregroundSubtle)
        .objectFit(ImageFit.Contain);
    }
    .height(ControlSpec.fieldHeightMobile)
    .width('100%')
    .padding({ left: ControlSpec.fieldPadXMobile, right: 8 })
    .backgroundColor(Colors.input)
    .borderRadius(ControlSpec.radius)
    .border({ width: 1, color: this.open ? Colors.borderHover : Colors.border })
    .bindPopup(this.open, {
      builder: (): void => {
        this.panel();
      },
      placement: Placement.Bottom,
      popupColor: Color.Transparent,
      mask: false,
      onStateChange: (event: PopupStateChangeParam) => {
        if (!event.isVisible) {
          this.open = false;
        }
      },
    })
    .onClick(() => {
      this.open = !this.open;
    });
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

  /** Reset smoothed level and peak to zero (called on session start/stop). */
  reset(): void {
    this.fraction = 0;
    this.peak = 0;
    this.holdTicks = 0;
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

  /** 全量样本（不下采样）里按 pick 取最大值；空历史返回 0。 */
  maxOf(pick: (s: MetricSample) => number): number {
    let m = Number.NEGATIVE_INFINITY;
    for (const s of this.samples) {
      const v = pick(s);
      if (v > m) {
        m = v;
      }
    }
    return m === Number.NEGATIVE_INFINITY ? 0 : m;
  }

  /** 最近一个样本按 pick 的值；空历史返回 0（图例「当前值」用）。 */
  lastValue(pick: (s: MetricSample) => number): number {
    if (this.samples.length === 0) {
      return 0;
    }
    return pick(this.samples[this.samples.length - 1]);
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
