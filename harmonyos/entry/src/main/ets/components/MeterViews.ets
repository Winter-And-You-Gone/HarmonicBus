/**
 * Shared stateless meter and chart legend builders.
 */
import { withAlpha } from '../common/Widgets';
import { Colors, Dimens, MeterSpec, TextSize } from '../common/generated/Theme';

/**
 * 电平条：与 Flutter 的 LevelBar 同一几何——轨道色 track（不是 surface）、
 * 圆角 radiusXs(2)（不是全圆）、1px 峰值保持线（前景色 45%）。
 * 填充无 2% 下限：Flutter 是 fraction > 0.001 才画。
 */
@Builder
export function LevelBarView(fraction: number, colour: string, peak: number) {
  Stack({ alignContent: Alignment.Start }) {
    Row()
      .width('100%')
      .height(MeterSpec.height)
      .backgroundColor(Colors.track)
      .borderRadius(Dimens.radiusXs);
    Row()
      .width(`${Math.max(0, Math.min(1, fraction)) * 100}%`)
      .height(MeterSpec.height)
      .backgroundColor(colour)
      .borderRadius(Dimens.radiusXs);
    // 峰值保持：随峰值位置右移的 1px 竖线，不抢主色。
    Row() {
      Row()
        .width(1)
        .height(MeterSpec.height)
        .backgroundColor(withAlpha(Colors.foreground, 0.45));
    }
    .width(`${Math.max(0, Math.min(1, peak)) * 100}%`)
    .height(MeterSpec.height)
    .justifyContent(FlexAlign.End)
    .borderRadius(Dimens.radiusXs);
  }
  .width('100%')
  .height(MeterSpec.height);
}

/** 图例圆点：6×6 r1 + 4 间距 + 标签（与 Flutter 的 _LegendDot 同构图）。 */
@Builder
export function LegendDot(colour: string, label: string) {
  Row({ space: 4 }) {
    Row()
      .width(6)
      .height(6)
      .backgroundColor(colour)
      .borderRadius(1);
    Text(label)
      .fontSize(TextSize.bodySmall);
  }
  .alignItems(VerticalAlign.Center);
}
