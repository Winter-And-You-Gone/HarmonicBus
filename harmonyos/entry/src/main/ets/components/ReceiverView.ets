/**
 * Receiver tab panel: device picker, status card, runtime settings, and per-source mixer cards.
 */
import { DiscoveredSender, SourceStats } from '../common/NativeCore';
import { fmt } from '../common/I18n';
import {
  Gap,
  HbBadge,
  HbButton,
  HbCard,
  HbField,
  HbGainSlider,
  HbMuteButton,
  HbNotice,
  HbSegmented,
  HbSettingsGroup,
  HbSettingsRow,
  HbSwitch,
  MetricSample,
  Tone,
  meterColour,
} from '../common/Widgets';
import { MetricsChart } from '../common/MetricsChart';
import { ChartSpec, Colors, Dimens, SettingsSpec, TextSize } from '../common/generated/Theme';
import { StringsTable, ZH } from '../common/generated/Strings';
import { dbLabel, fmtMsVal, fmtPctVal } from './Format';
import { LegendDot, LevelBarView } from './MeterViews';

@Component
export struct ReceiverPanel {
  @Prop strings: StringsTable = ZH;
  @Prop rxRunning: boolean = false;
  @Prop rxListenerReady: boolean = true;
  @Prop rxListenerError: string = '';
  @Prop rxSources: SourceStats[] = [];
  @Prop rxMaxGap: number = 0;
  @Prop rxAvgGap: number = 0;
  @Prop rxTargetMs: number = 40;
  @Prop rxLevels: number[] = [];
  @Prop rxLinkScore: number = -1;
  @Prop rxBluetoothWarn: boolean = false;
  @Prop rxSenders: DiscoveredSender[] = [];
  @Prop rxAcceptAll: boolean = true;
  @Prop rxSelected: string[] = [];
  @Prop jitterMs: number = -1;
  @Prop groupName: string = '';
  @Prop groupPassword: string = '';

  onSetAcceptAll: (value: boolean) => void = () => {};
  onToggleSender: (name: string) => void = () => {};
  onStart: () => void = () => {};
  onStop: () => void = () => {};
  onSelectJitter: (nextMs: number) => void = () => {};
  onGroupNameChange: (value: string) => void = () => {};
  onGroupPasswordChange: (value: string) => void = () => {};
  onSetMute: (streamId: number, muted: boolean) => void = () => {};
  onSetGain: (streamId: number, db: number) => void = () => {};

  getChart: (streamId: number) => MetricsChart = () => new MetricsChart();
  redrawChart: (streamId: number, chart: MetricsChart) => void = () => {};
  historySize: (streamId: number) => number = () => 0;
  lastSampleValue: (streamId: number, pick: (s: MetricSample) => number) => number = () => 0;
  chartMaxY: (streamId: number) => number = () => 60;
  peakOf: (streamId: number) => number = () => 0;

  @Builder
  ChartBlock(streamId: number, maxGapMs: number, avgGapMs: number) {
    if (this.historySize(streamId) >= 2) {
      Column({ space: 4 }) {
        Row({ space: Gap.md }) {
          LegendDot(Colors.chartRtt, this.strings.rtt);
          Text(`${this.lastSampleValue(streamId, (s: MetricSample) => s.rttMs).toFixed(0)} ms`)
            .fontSize(TextSize.bodySmall);
          LegendDot(Colors.chartSecond, this.strings.buffer);
          Text(`${this.lastSampleValue(streamId, (s: MetricSample) => s.bufferedMs).toFixed(0)} ms`)
            .fontSize(TextSize.bodySmall);
          LegendDot(Colors.foregroundSubtlest, this.strings.gapLabel);
          Text(`${maxGapMs.toFixed(0)}/${avgGapMs.toFixed(1)} ms`)
            .fontSize(TextSize.bodySmall);
        }
        .width('100%')
        .alignItems(VerticalAlign.Center);

        Text(`${this.strings.chartWindow} · 0–${this.chartMaxY(streamId).toFixed(0)} ms`)
          .fontSize(TextSize.bodySmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%');

        Canvas(this.getChart(streamId).context())
          .width('100%')
          .height(ChartSpec.height)
          .onAreaChange((_old: Area, now: Area) => {
            const chart = this.getChart(streamId);
            chart.resize(Number(now.width), Number(now.height));
            this.redrawChart(streamId, chart);
          })
          .onReady(() => {
            this.redrawChart(streamId, this.getChart(streamId));
          });
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start);
    } else {
      Row() {
        Text(this.strings.chartWindow)
          .fontSize(TextSize.bodySmall)
          .fontColor(Colors.foregroundSubtlest);
      }
      .width('100%')
      .height(40)
      .justifyContent(FlexAlign.Center);
    }
  }

  build() {
    Column() {
      // 蓝牙延迟横幅：全幅、钉在页面顶（检测失败静默隐藏，与 Flutter 一致）。
      if (this.rxBluetoothWarn) {
        Row({ space: Gap.sm }) {
          Image($rawfile('ic_bluetooth.svg'))
            .width(16)
            .height(16)
            .fillColor(Colors.warn)
            .objectFit(ImageFit.Contain);
          Text(this.strings.bluetoothWarning)
            .fontSize(TextSize.bodySmall)
            .fontColor(Colors.warn)
            .layoutWeight(1);
        }
        .width('100%')
        .padding({ left: Dimens.lg, right: Dimens.lg, top: Dimens.sm, bottom: Dimens.sm })
        .backgroundColor(Colors.warnBg)
        .alignItems(VerticalAlign.Top);
      }

      Scroll() {
        Column({ space: Gap.md }) {
          // 设备列表
          HbCard() {
            Column({ space: Gap.sm }) {
              Row({ space: Gap.sm }) {
                Text(this.strings.receiverDevicesTitle)
                  .fontSize(TextSize.titleSmall)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Colors.foreground)
                  .layoutWeight(1);
                Text(this.strings.receiverAcceptAll)
                  .fontSize(TextSize.bodySmall);
                HbSwitch({
                  isOn: this.rxAcceptAll,
                  isEnabled: true,
                  onSwitch: (value: boolean) => this.onSetAcceptAll(value),
                });
              }
              .width('100%')
              .alignItems(VerticalAlign.Center);

              if (this.rxSenders.length === 0) {
                Text(this.strings.receiverNoSenders)
                  .fontSize(TextSize.bodySmall)
                  .fontColor(Colors.foregroundSubtlest);
              } else {
                ForEach(this.rxSenders, (sender: DiscoveredSender) => {
                  Row({ space: Gap.sm }) {
                    Checkbox()
                      .select(this.rxAcceptAll || this.rxSelected.indexOf(sender.name) >= 0)
                      .selectedColor(Colors.primary)
                      .width(16)
                      .height(16)
                      .enabled(!this.rxAcceptAll)
                      .onChange(() => this.onToggleSender(sender.name));
                    Column({ space: 2 }) {
                      Text(sender.name)
                        .fontSize(TextSize.titleSmall)
                        .fontColor(sender.stale ? Colors.foregroundSubtlest : Colors.foreground);
                      Text(sender.stale ?
                        `${sender.host} · ${this.strings.deviceMaybeOffline}` : sender.host)
                        .fontSize(TextSize.labelSmall - 1)
                        .fontColor(Colors.foregroundSubtlest);
                    }
                    .alignItems(HorizontalAlign.Start)
                    .layoutWeight(1);
                  }
                  .width('100%')
                  .padding({ top: 2, bottom: 2 });
                }, (sender: DiscoveredSender) => sender.name);
              }
            }
            .width('100%');
          }

          // 状态卡
          HbCard() {
            Column({ space: Gap.sm }) {
              Row({ space: Gap.sm }) {
                HbBadge({
                  label: !this.rxRunning
                    ? this.strings.statusStopped
                    : (this.rxListenerReady
                      ? this.strings.statusRunning
                      : this.strings.statusListenerDegraded),
                  tone: !this.rxRunning
                    ? Tone.Neutral
                    : (this.rxListenerReady ? Tone.Ok : Tone.Bad),
                });
                if (this.rxRunning && this.rxListenerReady) {
                  HbBadge({
                    label: this.rxLinkScore < 0
                      ? this.strings.linkScoreWaiting
                      : fmt(this.strings.linkScoreFmt, 'v', `${this.rxLinkScore}`),
                    tone: this.rxLinkScore < 0 ? Tone.Neutral
                      : this.rxLinkScore >= 80 ? Tone.Ok
                      : this.rxLinkScore >= 60 ? Tone.Warn : Tone.Bad,
                  });
                }
                Blank();
                HbButton({
                  isEnabled: true,
                  label: this.rxRunning ? this.strings.stopReceiver : this.strings.startReceiver,
                  primary: true,
                  running: this.rxRunning,
                  compact: true,
                  onTap: () => {
                    if (this.rxRunning) {
                      this.onStop();
                    } else {
                      this.onStart();
                    }
                  },
                });
              }
              .width('100%');

              if (this.rxRunning && !this.rxListenerReady) {
                HbNotice({
                  message: this.rxListenerError.length > 0
                    ? this.rxListenerError
                    : this.strings.receiverListenerDegradedHint,
                  tone: Tone.Bad,
                  icon: $rawfile('ic_warning.svg'),
                });
              }

              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
                Row({ space: 5 }) {
                  Image($rawfile('ic_graphic_eq.svg'))
                    .width(14)
                    .height(14)
                    .fillColor(Colors.foregroundSubtlest)
                    .objectFit(ImageFit.Contain);
                  Text(fmt(this.strings.bufferTargetFmt, 'ms', this.rxTargetMs.toFixed(0)))
                    .fontSize(TextSize.bodySmall)
                    .fontColor(Colors.foregroundSubtle)
                    .maxLines(1);
                }
                .alignItems(VerticalAlign.Center)
                .constraintSize({ maxWidth: 260 })
                .margin({ right: Gap.md });
                Row({ space: 5 }) {
                  Image($rawfile('ic_groups.svg'))
                    .width(14)
                    .height(14)
                    .fillColor(Colors.foregroundSubtlest)
                    .objectFit(ImageFit.Contain);
                  Text(
                    `${this.strings.group}: ${this.groupName.length > 0 ? this.groupName : this.strings.defaultGroup}` +
                      (this.groupPassword.length > 0 ? ' · 🔒' : ''),
                  )
                    .fontSize(TextSize.bodySmall)
                    .fontColor(Colors.foregroundSubtle)
                    .maxLines(1);
                }
                .alignItems(VerticalAlign.Center)
                .constraintSize({ maxWidth: 260 })
                .margin({ right: Gap.md });
              }
              .width('100%');
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start);
          }

          // 运行设置
          HbSettingsGroup({
            title: this.strings.runtimeSettings,
            description: this.rxRunning
              ? fmt(this.strings.jitterLockedHintFmt, 'ms', this.rxTargetMs.toFixed(0))
              : this.strings.presetHint,
          }) {
            Column() {
              HbSettingsRow({
                title: this.strings.jitterTier,
                controlWidth: SettingsSpec.controlWidthWide,
                minControlWidth: 240,
                isFirst: true,
              }) {
                HbSegmented({
                  options: [
                    this.strings.autoTier,
                    this.strings.wired,
                    this.strings.wifi,
                    this.strings.stable,
                  ],
                  subLabels: [
                    this.jitterMs < 0 ? `${this.rxTargetMs.toFixed(0)} ms` : '',
                    '15 ms',
                    '40 ms',
                    '85 ms',
                  ],
                  stretch: true,
                  selected: this.jitterMs < 0 ? 0 : this.jitterMs === 15 ? 1 : this.jitterMs === 40 ? 2 : 3,
                  onSelect: (index: number) => {
                    if (this.rxRunning) {
                      return;
                    }
                    const next = index === 0 ? -1 : index === 1 ? 15 : index === 2 ? 40 : 85;
                    this.onSelectJitter(next);
                  },
                });
              }

              HbSettingsRow({
                title: this.strings.groupNameLabel,
                controlWidth: SettingsSpec.controlWidthWide,
              }) {
                HbField({
                  hint: this.strings.groupNameHint,
                  text: this.groupName,
                  isEnabled: !this.rxRunning,
                  onText: (value: string) => {
                    this.onGroupNameChange(value);
                  },
                });
              }

              HbSettingsRow({
                title: this.strings.groupPassword,
                controlWidth: SettingsSpec.controlWidthWide,
              }) {
                HbField({
                  hint: this.strings.groupPasswordHint,
                  text: this.groupPassword,
                  password: true,
                  isEnabled: !this.rxRunning,
                  onText: (value: string) => {
                    this.onGroupPasswordChange(value);
                  },
                });
              }

              HbSettingsRow({
                title: this.strings.outputDevice,
                controlWidth: SettingsSpec.controlWidthWide,
              }) {
                Text('')
                  .fontSize(TextSize.bodySmall);
              }
            }
            .width('100%');
          }

          // 空态
          if (this.rxSources.length === 0) {
            Column({ space: Gap.md }) {
              Stack({ alignContent: Alignment.Center }) {
                Row()
                  .width(40)
                  .height(40)
                  .backgroundColor(Colors.sidebar)
                  .borderRadius(Dimens.radiusMd);
                Image($rawfile('ic_graphic_eq.svg'))
                  .width(20)
                  .height(20)
                  .fillColor(Colors.foregroundSubtlest)
                  .objectFit(ImageFit.Contain);
              }
              Column({ space: 4 }) {
                Text(this.strings.waitingSources)
                  .fontSize(TextSize.titleSmall)
                  .fontColor(Colors.foreground);
                Text(this.strings.waitingSourcesHint)
                  .fontSize(TextSize.bodySmall)
                  .fontColor(Colors.foregroundSubtlest)
                  .textAlign(TextAlign.Center);
              }
              .alignItems(HorizontalAlign.Center);
            }
            .width('100%')
            .padding({ top: 96, left: Dimens.xl, right: Dimens.xl })
            .alignItems(HorizontalAlign.Center);
          }

          ForEach(
            this.rxSources,
            (source: SourceStats, index: number) => {
              HbCard() {
                Column({ space: Gap.sm }) {
                  Row({ space: Gap.sm }) {
                    Text(source.name)
                      .fontSize(TextSize.titleSmall)
                      .fontWeight(FontWeight.Bold)
                      .fontColor(Colors.foreground)
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1);
                    HbBadge({
                      label: fmt(this.strings.underrunsFmt, 'n', `${source.underruns}`),
                      tone: source.underruns > 0 ? Tone.Warn : Tone.Neutral,
                    });
                    if (source.overruns > 0) {
                      HbBadge({
                        label: fmt(this.strings.overrunsFmt, 'n', `${source.overruns}`),
                        tone: Tone.Warn,
                      });
                    }
                  }
                  .width('100%');

                  Row({ space: Gap.sm }) {
                    HbBadge({
                      label: `${this.strings.latency} ${fmtMsVal(source.rttMs)}`,
                      tone: source.rttMs <= 30 ? Tone.Ok
                        : source.rttMs <= 80 ? Tone.Warn : Tone.Bad,
                    });
                    HbBadge({
                      label: `${this.strings.loss} ${fmtPctVal(source.lossPct)}`,
                      tone: source.lossPct <= 0.5 ? Tone.Ok
                        : source.lossPct <= 2 ? Tone.Warn : Tone.Bad,
                    });
                    HbBadge({
                      label: `${this.strings.buffer} ${fmtMsVal(source.bufferedMs)}`,
                      tone: Math.abs(source.bufferedMs - this.rxTargetMs) <= this.rxTargetMs * 0.5
                        ? Tone.Ok
                        : Math.abs(source.bufferedMs - this.rxTargetMs) <= this.rxTargetMs
                          ? Tone.Warn : Tone.Bad,
                    });
                  }
                  .width('100%');

                  this.ChartBlock(source.streamId, this.rxMaxGap, this.rxAvgGap);

                  LevelBarView(
                    index < this.rxLevels.length ? this.rxLevels[index] : 0,
                    meterColour(index < this.rxLevels.length ? this.rxLevels[index] : 0),
                    this.peakOf(source.streamId),
                  );

                  Row({ space: Gap.sm }) {
                    HbMuteButton({
                      muted: source.muted,
                      onTap: () => this.onSetMute(source.streamId, !source.muted),
                    });
                    Row() {
                      HbGainSlider({
                        value: source.gainDb,
                        onChanged: (db: number) => this.onSetGain(source.streamId, db),
                      });
                    }
                    .layoutWeight(1);
                    Text(dbLabel(source.gainDb))
                      .width(58)
                      .textAlign(TextAlign.End)
                      .fontSize(13)
                      .fontColor(Colors.foreground)
                      .fontFeature('tnum on');
                  }
                  .width('100%')
                  .alignItems(VerticalAlign.Center);
                }
                .width('100%')
                .alignItems(HorizontalAlign.Start);
              }
            },
            (source: SourceStats) => `${source.streamId}`,
          );
        }
        .width('100%')
        .padding(Dimens.lg)
        .alignItems(HorizontalAlign.Start)
        .constraintSize({ minHeight: '100%' })
        .justifyContent(FlexAlign.Start);
      }
      .layoutWeight(1)
      .scrollBar(BarState.Auto);
    }
    .layoutWeight(1);
  }
}
