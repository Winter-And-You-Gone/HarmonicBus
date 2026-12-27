/**
 * Sender tab panel: connection status, device/group inputs, target host list, and metrics card.
 */
import { DiscoveredReceiver } from '../common/NativeCore';
import {
  Gap,
  HbBadge,
  HbButton,
  HbCard,
  HbField,
  HbNotice,
  HbSettingsGroup,
  HbSettingsRow,
  Tone,
} from '../common/Widgets';
import { Colors, ControlSpec, Dimens, SettingsSpec, TextSize, Weights } from '../common/generated/Theme';
import { StringsTable, ZH } from '../common/generated/Strings';
import { LevelBarView } from './MeterViews';

@Component
export struct SenderPanel {
  @Prop strings: StringsTable = ZH;
  @Prop deviceName: string = '';
  @Prop groupName: string = '';
  @Prop groupPassword: string = '';
  @Prop txRunning: boolean = false;
  @Prop txConnected: boolean = false;
  @Prop txRtt: number = 0;
  @Prop txSent: number = 0;
  @Prop txError: string = '';
  @Prop captureNotice: string = '';
  @Prop txSilentTicks: number = 0;
  @Prop txMeterCurrent: number = 0;
  @Prop txMeterColour: string = '';
  @Prop txMeterPeak: number = 0;
  @Prop hosts: DiscoveredReceiver[] = [];
  @Prop selectedAddress: string = '';
  @Prop manualHost: string = '';
  @Prop discoveryError: boolean = false;
  @Prop linkName: string = 'idle';

  onStart: () => void = () => {};
  onStop: () => void = () => {};
  onDeviceNameChange: (value: string) => void = () => {};
  onGroupNameChange: (value: string) => void = () => {};
  onGroupPasswordChange: (value: string) => void = () => {};
  onStartDiscovery: () => void = () => {};
  onSelectHost: (address: string) => void = () => {};
  onSelectManual: () => void = () => {};
  onManualHostChange: (value: string) => void = () => {};

  build() {
    Scroll() {
      Column({ space: Gap.md }) {
        // 状态行：徽章 + 按钮，不套卡片。
        Row({ space: Gap.sm }) {
          HbBadge({
            label: this.linkName === 'connected'
              ? this.strings.linkConnected
              : this.linkName === 'reconnecting'
                ? this.strings.linkReconnecting
                : this.linkName === 'connecting'
                  ? this.strings.linkConnecting
                  : this.strings.linkIdle,
            tone: this.linkName === 'connected'
              ? Tone.Ok
              : this.linkName === 'reconnecting'
                ? Tone.Warn
                : this.linkName === 'connecting' ? Tone.Info : Tone.Neutral,
          });
          Blank();
          HbButton({
            isEnabled: this.txRunning || this.selectedAddress.length > 0 ||
              this.manualHost.trim().length > 0,
            label: this.txRunning ? this.strings.stopSending : this.strings.startSending,
            primary: true,
            running: this.txRunning,
            compact: true,
            onTap: () => {
              if (this.txRunning) {
                this.onStop();
              } else {
                this.onStart();
              }
            },
          });
        }
        .width('100%');

        if (this.txRunning && this.txError.length > 0) {
          Row({ space: 6 }) {
            Image($rawfile('ic_warning.svg'))
              .width(16)
              .height(16)
              .fillColor(Colors.bad)
              .objectFit(ImageFit.Contain);
            Text(`${this.strings.connectionIssue}：${this.txError}`)
              .fontSize(TextSize.bodySmall)
              .fontColor(Colors.bad)
              .layoutWeight(1);
          }
          .width('100%')
          .alignItems(VerticalAlign.Top);
        }

        if (this.txRunning && this.captureNotice.length > 0) {
          HbNotice({
            message: this.captureNotice,
            tone: Tone.Bad,
            icon: $rawfile('ic_warning.svg'),
          });
        }

        if (this.txRunning && this.captureNotice.length === 0 && this.txSilentTicks >= 5) {
          HbNotice({
            message: this.strings.silentCaptureHint,
            tone: Tone.Warn,
            icon: $rawfile('ic_volume_off.svg'),
          });
        }

        // 设备
        HbSettingsGroup({ title: this.strings.deviceSection }) {
          Column() {
            HbSettingsRow({
              title: this.strings.deviceName,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbField({
                hint: this.strings.deviceNameHint,
                text: this.deviceName,
                isEnabled: !this.txRunning,
                onText: (value: string) => {
                  this.onDeviceNameChange(value);
                },
              });
            }
          }
          .width('100%');
        }

        // 群组
        HbSettingsGroup({
          title: this.strings.group,
        }) {
          Column() {
            HbSettingsRow({
              title: this.strings.groupNameLabel,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbField({
                hint: this.strings.groupNameHint,
                text: this.groupName,
                isEnabled: !this.txRunning,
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
                isEnabled: !this.txRunning,
                onText: (value: string) => {
                  this.onGroupPasswordChange(value);
                },
              });
            }
          }
          .width('100%');
        }

        // 目标主机标题 + 刷新
        Row({ space: Gap.sm }) {
          Text(this.strings.targetHost)
            .fontSize(TextSize.headlineMedium)
            .fontWeight(Weights.strong)
            .fontColor(Colors.foreground)
            .layoutWeight(1)
            .textAlign(TextAlign.Start);
          Image($rawfile('ic_refresh.svg'))
            .width(ControlSpec.iconSize)
            .height(ControlSpec.iconSize)
            .fillColor(this.txRunning ? Colors.foregroundSubtlest : Colors.foreground)
            .objectFit(ImageFit.Contain)
            .opacity(this.txRunning ? 0.5 : 1)
            .onClick(() => {
              if (this.txRunning) {
                return;
              }
              this.onStartDiscovery();
            });
        }
        .width('100%')
        .alignItems(VerticalAlign.Center);

        HbCard() {
          Column({ space: Gap.sm }) {
            if (this.discoveryError) {
              Row({ space: Gap.sm }) {
                Text(this.strings.discoveryUnavailable)
                  .fontSize(TextSize.bodySmall)
                  .fontColor(Colors.bad)
                  .layoutWeight(1);
                Text(this.strings.discoveryRetry)
                  .fontSize(14)
                  .fontColor(Colors.foreground)
                  .onClick(() => {
                    if (!this.txRunning) {
                      this.onStartDiscovery();
                    }
                  });
              }
              .width('100%')
              .alignItems(VerticalAlign.Center);
            } else if (this.hosts.length === 0) {
              Row({ space: Gap.sm }) {
                LoadingProgress()
                  .width(14)
                  .height(14)
                  .color(Colors.foregroundSubtle);
                Text(this.strings.discoverySearching)
                  .fontSize(TextSize.bodySmall)
                  .fontColor(Colors.foregroundSubtlest)
                  .layoutWeight(1);
              }
              .width('100%');
              Text(this.strings.discoveryEmpty)
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtlest)
                .width('100%');
            }
            ForEach(
              this.hosts,
              (host: DiscoveredReceiver) => {
                Row({ space: Gap.sm }) {
                  Stack() {
                    Circle({ width: 14, height: 14 })
                      .fill(this.selectedAddress === host.address
                        ? Colors.foreground
                        : Colors.foregroundSubtle);
                    if (this.selectedAddress !== host.address) {
                      Circle({ width: 10, height: 10 })
                        .fill(Colors.panel);
                    }
                  }
                  .width(14)
                  .height(14);
                  Column({ space: 2 }) {
                    Text(host.name)
                      .fontSize(TextSize.bodyMedium - 1)
                      .fontColor(this.txRunning || host.stale
                        ? Colors.foregroundSubtlest : Colors.foreground);
                    Text(host.address)
                      .fontSize(TextSize.labelSmall - 1)
                      .fontColor(Colors.foregroundSubtlest);
                    if (host.stale) {
                      Text(this.strings.deviceMaybeOffline)
                        .fontSize(TextSize.labelSmall - 1)
                        .fontColor(Colors.foregroundSubtlest);
                    }
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start);
                }
                .width('100%')
                .padding({ left: Dimens.sm, right: Dimens.sm, top: 6, bottom: 6 })
                .backgroundColor(
                  this.selectedAddress === host.address ? Colors.selected : Color.Transparent,
                )
                .borderRadius(Dimens.radiusMd)
                .onClick(() => {
                  this.onSelectHost(host.address);
                });
              },
              (host: DiscoveredReceiver) => host.instance,
            );

            Row({ space: Gap.sm }) {
              Row({ space: Gap.sm }) {
                Stack() {
                  Circle({ width: 14, height: 14 })
                    .fill(this.selectedAddress.length === 0
                      ? Colors.foreground
                      : Colors.foregroundSubtle);
                  if (this.selectedAddress.length !== 0) {
                    Circle({ width: 10, height: 10 })
                      .fill(Colors.panel);
                  }
                }
                .width(14)
                .height(14);
                Text(this.strings.hostManual)
                  .fontSize(TextSize.bodyMedium - 1)
                  .fontColor(this.txRunning ? Colors.foregroundSubtlest : Colors.foreground);
              }
              .onClick(() => {
                if (this.txRunning) {
                  return;
                }
                this.onSelectManual();
              });

              HbField({
                hint: this.strings.hostManualHint,
                text: this.manualHost,
                isEnabled: !this.txRunning,
                onText: (value: string) => {
                  this.onManualHostChange(value);
                },
              })
                .layoutWeight(1);
            }
            .width('100%')
            .alignItems(VerticalAlign.Center);
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start);
        }

        // 指标卡常显
        HbCard() {
          Column({ space: Gap.sm }) {
            Row() {
              Column({ space: 2 }) {
                Text(this.strings.rtt)
                  .fontSize(TextSize.labelSmall)
                  .fontColor(Colors.foregroundSubtlest);
                Text(this.txRunning && this.txConnected ? `${this.txRtt.toFixed(0)} ms` : '—')
                  .fontSize(TextSize.displaySmall)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Colors.foreground);
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start);
              Column({ space: 2 }) {
                Text(this.strings.packetsSent)
                  .fontSize(TextSize.labelSmall)
                  .fontColor(Colors.foregroundSubtlest);
                Text(this.txRunning ? `${this.txSent}` : '—')
                  .fontSize(TextSize.displaySmall)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Colors.foreground);
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start);
              Column({ space: 2 }) {
                Text(this.strings.level)
                  .fontSize(TextSize.labelSmall)
                  .fontColor(Colors.foregroundSubtlest);
                Row() {
                  LevelBarView(
                    this.txRunning ? this.txMeterCurrent : 0,
                    this.txMeterColour,
                    this.txMeterPeak,
                  );
                }
                .width('100%')
                .padding({ top: 6 });
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start);
            }
            .width('100%')
            .alignItems(VerticalAlign.Top);
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start);
        }

        Text(this.strings.senderFootnote)
          .fontSize(TextSize.bodySmall)
          .fontColor(Colors.foregroundSubtle)
          .width('100%');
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
}
