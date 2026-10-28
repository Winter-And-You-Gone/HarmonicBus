/**
 * HarmonicBus for HarmonyOS (ArkTS).
 *
 * One app, two roles (matching Windows/Android):
 *   - Receiver: mixes this LAN group's senders and plays them on the device
 *     output (native OHAudio inside libhb_bridge.so).
 *   - Sender: captures this device's system playback (AVScreenCapture, native)
 *     and streams it to a receiver in the same group.
 *
 * Design contract: all copy comes from the generated string table
 * (ui-contract/strings.*.json, shared with Flutter) and all colours/spacing
 * from the generated theme (ui-contract/tokens.json). No literals in this file
 * except layout structure — see docs/ui-contract.md.
 */
import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import {
  DiscoverySession,
  DiscoveredReceiver,
  ReceiverSession,
  ReceiverState,
  SenderSession,
  SenderState,
  SourceStats,
  diagnostics,
} from '../common/NativeCore';
import { AppLocale, LocaleStore, fmt, table } from '../common/I18n';
import { DiagnosticsLog } from '../common/DiagnosticsLog';
import { Gap, LevelMeter, MetricHistory, MetricSample, Tone, toneColor } from '../common/Widgets';
import { MetricsChart } from '../common/MetricsChart';
import { DarkColors } from '../common/generated/Theme';
import { StringsTable } from '../common/generated/Strings';
import libCapture from 'libhb.so';

type Role = 'home' | 'receiver' | 'sender' | 'settings';

interface CaptureStats {
  running: boolean;
  chunks: number;
  dropped: number;
  error: number;
}

/** Persisted settings: same keys and semantics as the Flutter store. */
class Prefs {
  static get(key: string, fallback: string): string {
    const raw = AppStorage.get<string>(`hb.${key}`);
    return raw === undefined ? fallback : raw;
  }

  static set(key: string, value: string): void {
    AppStorage.setOrCreate(`hb.${key}`, value);
  }
}

@Entry
@Component
struct Index {
  @State role: Role = 'home';
  @State locale: AppLocale = LocaleStore.current();
  @State deviceName: string = Prefs.get('deviceName', 'HarmonyOS');
  @State groupName: string = Prefs.get('groupName', '');
  @State groupPassword: string = Prefs.get('groupPassword', '');
  @State jitterMs: number = Number(Prefs.get('jitterMs', '40'));

  // Receiver
  @State rxRunning: boolean = false;
  @State rxSources: SourceStats[] = [];
  @State rxMaxGap: number = 0;
  @State rxAvgGap: number = 0;
  @State rxTargetMs: number = 40;
  @State rxLevels: number[] = [];
  private rx: ReceiverSession | null = null;
  private rxMeters: Map<number, LevelMeter> = new Map();
  private rxHistory: Map<number, MetricHistory> = new Map();
  private rxCharts: Map<number, MetricsChart> = new Map();

  // Sender
  @State txRunning: boolean = false;
  @State txConnected: boolean = false;
  @State txRtt: number = 0;
  @State txSent: number = 0;
  @State txError: string = '';
  @State hosts: DiscoveredReceiver[] = [];
  @State selectedAddress: string = '';
  @State manualHost: string = Prefs.get('manualHost', '');
  @State captureChunks: number = 0;
  @State captureError: number = 0;
  private tx: SenderSession | null = null;
  private txMeter: LevelMeter = new LevelMeter();
  private discovery: DiscoverySession | null = null;

  // Timers
  private rxTimer: number = -1;
  private txTimer: number = -1;
  private discoveryTimer: number = -1;
  private captureTimer: number = -1;
  private logTimer: number = -1;

  // Diagnostics
  @State diagText: string = '';
  @State logVersion: number = 0;

  private get s(): StringsTable {
    return table(this.locale);
  }

  aboutToDisappear(): void {
    this.stopReceiver();
    this.stopSender();
  }

  private setLocale(next: AppLocale): void {
    this.locale = next;
    LocaleStore.set(next);
  }

  // ---- Receiver ----------------------------------------------------------

  private startReceiver(): void {
    try {
      this.rx = ReceiverSession.start(
        this.deviceName.length > 0 ? this.deviceName : 'HarmonyOS',
        this.jitterMs,
        this.groupName,
        this.groupPassword,
      );
      this.rxTargetMs = this.jitterMs;
      this.rxRunning = true;
      this.rxMeters.clear();
      this.rxHistory.clear();
      this.rxCharts.clear();
      this.rxTimer = setInterval(() => this.pollReceiver(), 1000);
    } catch (error) {
      promptAction.showToast({
        message: this.s.errStartFailedFmt.replace('{detail}', error.message),
      });
    }
  }

  private pollReceiver(): void {
    if (this.rx === null) {
      return;
    }
    const state: ReceiverState = this.rx.snapshot();
    this.rxRunning = state.running;
    this.rxSources = state.sources;
    this.rxMaxGap = state.maxArrivalGapMs;
    this.rxAvgGap = state.avgArrivalGapMs;

    // Advance each meter one step towards its target and append one history
    // sample. Driven by the 1 Hz snapshot rather than a 20 fps timer per
    // source: the attack/release constants still give readable motion, and a
    // page with 8 sources stays cheap.
    const levels: number[] = [];
    for (const source of state.sources) {
      let meter = this.rxMeters.get(source.streamId);
      if (meter === undefined) {
        meter = new LevelMeter();
        this.rxMeters.set(source.streamId, meter);
      }
      levels.push(meter.update(source.levelDbfs));

      let history = this.rxHistory.get(source.streamId);
      if (history === undefined) {
        history = new MetricHistory();
        this.rxHistory.set(source.streamId, history);
      }
      if (!this.rxCharts.has(source.streamId)) {
        this.rxCharts.set(source.streamId, new MetricsChart());
      }
      const sample: MetricSample = {
        at: Date.now(),
        rttMs: source.rttMs,
        bufferedMs: source.bufferedMs,
      };
      history.push(sample);
    }
    this.rxLevels = levels;

    // ArkUI Canvas does not repaint on state change: the drawing context is
    // imperative, so redraw explicitly once per 1 Hz snapshot.
    for (const source of state.sources) {
      const chart = this.rxCharts.get(source.streamId);
      if (chart !== undefined) {
        this.redrawChart(source.streamId, chart);
      }
    }
  }

  private stopReceiver(): void {
    if (this.rxTimer >= 0) {
      clearInterval(this.rxTimer);
      this.rxTimer = -1;
    }
    if (this.rx !== null) {
      this.rx.stop();
      this.rx = null;
    }
    this.rxRunning = false;
    this.rxSources = [];
    this.rxLevels = [];
    this.rxMeters.clear();
    this.rxHistory.clear();
    this.rxCharts.clear();
  }

  // ---- Sender ------------------------------------------------------------

  private startDiscovery(): void {
    this.stopDiscovery();
    try {
      this.discovery = DiscoverySession.start(this.groupName);
      this.discoveryTimer = setInterval(() => {
        if (this.discovery !== null) {
          this.hosts = this.discovery.snapshot();
        }
      }, 500);
    } catch (error) {
      this.hosts = [];
    }
  }

  private stopDiscovery(): void {
    if (this.discoveryTimer >= 0) {
      clearInterval(this.discoveryTimer);
      this.discoveryTimer = -1;
    }
    if (this.discovery !== null) {
      this.discovery.stop();
      this.discovery = null;
    }
    this.hosts = [];
  }

  private startSender(): void {
    const peer = this.selectedAddress.length > 0 ? this.selectedAddress : this.manualHost;
    if (peer.length === 0) {
      promptAction.showToast({ message: this.s.hostManual });
      return;
    }
    try {
      this.tx = SenderSession.start(
        peer,
        this.deviceName.length > 0 ? this.deviceName : 'HarmonyOS',
        this.groupName,
        this.groupPassword,
      );
      this.txRunning = true;
      this.txError = '';
      this.txTimer = setInterval(() => this.pollSender(), 1000);

      if (!libCapture.hbCaptureStart()) {
        this.txError = this.s.errCapture;
      }
      this.captureTimer = setInterval(() => this.pollCapture(), 1000);
      this.startLogTimer();
      DiagnosticsLog.add(
        `sender start peer=${peer} group=${this.groupName.length > 0 ? this.groupName : '(default)'}`,
      );
    } catch (error) {
      this.txError = this.s.errStartFailedFmt.replace('{detail}', error.message);
      promptAction.showToast({ message: this.txError });
      DiagnosticsLog.add(`sender start failed: ${error.message}`);
    }
  }

  private pollSender(): void {
    if (this.tx === null) {
      return;
    }
    const state: SenderState = this.tx.snapshot();
    this.txRunning = state.running;
    this.txConnected = state.connected;
    this.txRtt = state.rttMs;
    this.txSent = state.sentPackets;
    this.txMeter.update(state.levelDbfs);
    if (state.lastError !== null) {
      this.txError = state.lastError;
    }
  }

  private pollCapture(): void {
    try {
      const stats = JSON.parse(libCapture.hbCaptureStats()) as CaptureStats;
      this.captureChunks = stats.chunks;
      this.captureError = stats.error;
    } catch (error) {
      this.captureError = -1;
    }
  }

  /** One diagnostics line per second, mirroring the Flutter sender page. */
  private startLogTimer(): void {
    this.stopLogTimer();
    this.logTimer = setInterval(() => {
      const parts: string[] = [
        `link=${this.linkName()}`,
        `rtt=${this.txRtt.toFixed(1)}`,
        `sent=${this.txSent}`,
        `lvl=${this.txMeter.current.toFixed(2)}`,
        `chunks=${this.captureChunks}`,
      ];
      if (this.captureError !== 0) {
        parts.push(`cap_err=${this.captureError}`);
      }
      if (this.txError.length > 0) {
        parts.push(`err=${this.txError}`);
      }
      DiagnosticsLog.add(parts.join(' '));
      this.logVersion++;
    }, 1000);
  }

  private stopLogTimer(): void {
    if (this.logTimer >= 0) {
      clearInterval(this.logTimer);
      this.logTimer = -1;
    }
  }

  private stopSender(): void {
    this.stopLogTimer();
    if (this.captureTimer >= 0) {
      clearInterval(this.captureTimer);
      this.captureTimer = -1;
    }
    libCapture.hbCaptureStop();
    if (this.txTimer >= 0) {
      clearInterval(this.txTimer);
      this.txTimer = -1;
    }
    if (this.tx !== null) {
      this.tx.stop();
      this.tx = null;
      DiagnosticsLog.add('sender stop');
    }
    this.stopDiscovery();
    this.txRunning = false;
    this.txConnected = false;
    this.txSent = 0;
  }

  private chartFor(streamId: number): MetricsChart {
    let chart = this.rxCharts.get(streamId);
    if (chart === undefined) {
      chart = new MetricsChart();
      this.rxCharts.set(streamId, chart);
    }
    return chart;
  }

  private redrawChart(streamId: number, chart: MetricsChart): void {
    const history = this.rxHistory.get(streamId);
    if (history === undefined) {
      return;
    }
    chart.redraw(history, this.rxTargetMs);
  }

  private linkName(): string {
    if (!this.txRunning) {
      return 'idle';
    }
    if (this.txConnected) {
      return 'connected';
    }
    return this.txSent > 0 ? 'reconnecting' : 'connecting';
  }

  // ---- Diagnostics -------------------------------------------------------

  private refreshDiagnostics(): void {
    this.diagText = diagnostics();
  }

  private copyText(text: string, doneMessage: string): void {
    pasteboard
      .getSystemPasteboard()
      .setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text))
      .then(() => promptAction.showToast({ message: doneMessage }))
      .catch(() => promptAction.showToast({ message: doneMessage }));
  }

  // ---- UI ----------------------------------------------------------------

  build() {
    Column() {
      this.TopBar()
      if (this.role === 'home') {
        this.HomeView()
      } else if (this.role === 'receiver') {
        this.ReceiverView()
      } else if (this.role === 'sender') {
        this.SenderView()
      } else {
        this.SettingsView()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(DarkColors.background)
  }

  @Builder
  TopBar() {
    Row() {
      Text('HarmonicBus')
        .fontSize(Gap.title)
        .fontWeight(FontWeight.Bold)
        .fontColor(DarkColors.onSurface)
        .layoutWeight(1)
      if (this.role !== 'home') {
        Button(this.s.close)
          .backgroundColor(DarkColors.surface)
          .fontColor(DarkColors.onSurfaceVariant)
          .fontSize(Gap.label)
          .onClick(() => {
            this.stopReceiver();
            this.stopSender();
            this.role = 'home';
          })
      }
    }
    .width('100%')
    .padding(Gap.lg)
  }

  @Builder
  HomeView() {
    Column({ space: Gap.lg }) {
      Text(this.s.roleSelectTitle)
        .fontSize(Gap.label)
        .fontColor(DarkColors.onSurfaceVariant)
        .width('100%')
      Button(this.s.roleReceive)
        .width('100%')
        .height(52)
        .backgroundColor(DarkColors.primary)
        .fontColor(DarkColors.onPrimary)
        .onClick(() => {
          this.role = 'receiver';
          this.startReceiver();
        })
      Text(this.s.roleReceiveDesc)
        .fontSize(Gap.caption)
        .fontColor(DarkColors.onSurfaceVariant)
        .width('100%')
      Button(this.s.roleCapture)
        .width('100%')
        .height(52)
        .backgroundColor(DarkColors.surface)
        .fontColor(DarkColors.onSurface)
        .onClick(() => {
          this.role = 'sender';
          this.startDiscovery();
        })
      Text(this.s.roleCaptureDesc)
        .fontSize(Gap.caption)
        .fontColor(DarkColors.onSurfaceVariant)
        .width('100%')
      Button(this.s.settings)
        .width('100%')
        .height(44)
        .backgroundColor(DarkColors.surfaceHigh)
        .fontColor(DarkColors.onSurface)
        .onClick(() => {
          this.refreshDiagnostics();
          this.role = 'settings';
        })
      Blank()
      Text(this.s.versionFooter)
        .fontSize(Gap.micro)
        .fontColor(DarkColors.onSurfaceVariant)
    }
    .width('100%')
    .layoutWeight(1)
    .padding(Gap.xl)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  StatusBadge(label: string, tone: Tone) {
    Text(label)
      .fontSize(Gap.caption)
      .fontColor(toneColor(tone))
      .backgroundColor(DarkColors.surfaceHigh)
      .borderRadius(Gap.radiusSm)
      .padding({ left: Gap.sm, right: Gap.sm, top: 2, bottom: 2 })
  }

  @Builder
  LevelBarView(fraction: number, colour: string) {
    Stack({ alignContent: Alignment.Start }) {
      Row()
        .width('100%')
        .height(10)
        .backgroundColor(DarkColors.surfaceHigh)
        .borderRadius(5)
      Row()
        .width(`${Math.max(2, fraction * 100)}%`)
        .height(10)
        .backgroundColor(colour)
        .borderRadius(5)
    }
    .width('100%')
    .height(10)
  }

  /** Colour for a normalised level, matching the Flutter meter gradient. */
  private meterColour(fraction: number): string {
    if (fraction > 0.8) {
      return '#A05050';
    }
    if (fraction > 0.5) {
      return '#8A6A2A';
    }
    return '#3E7A50';
  }

  @Builder
  ReceiverView() {
    Scroll() {
      Column({ space: Gap.md }) {
        Row({ space: Gap.sm }) {
          this.StatusBadge(
            this.rxRunning ? this.s.statusRunning : this.s.statusStopped,
            this.rxRunning ? Tone.Ok : Tone.Neutral,
          )
          Blank()
          Button(this.rxRunning ? this.s.stopReceiver : this.s.startReceiver)
            .backgroundColor(this.rxRunning ? DarkColors.surfaceHigh : DarkColors.primary)
            .fontColor(this.rxRunning ? DarkColors.onSurface : DarkColors.onPrimary)
            .fontSize(Gap.label)
            .onClick(() => {
              if (this.rxRunning) {
                this.stopReceiver();
              } else {
                this.startReceiver();
              }
            })
        }
        .width('100%')

        Text(fmt(this.s.bufferTargetFmt, 'ms', this.rxTargetMs.toFixed(0)))
          .fontSize(Gap.caption)
          .fontColor(DarkColors.onSurfaceVariant)
        Text(
          `${this.s.group}: ${this.groupName.length > 0 ? this.groupName : this.s.defaultGroup}` +
            `${this.groupPassword.length > 0 ? ` · ${this.s.groupPassword}` : ''}`,
        )
          .fontSize(Gap.caption)
          .fontColor(DarkColors.onSurfaceVariant)
        if (this.rxRunning) {
          Text(`${this.s.gapLabel} max ${this.rxMaxGap.toFixed(0)} / avg ${this.rxAvgGap.toFixed(1)} ms`)
            .fontSize(Gap.caption)
            .fontColor(DarkColors.onSurfaceVariant)
        }
        if (this.rxSources.length === 0) {
          Text(this.rxRunning ? this.s.waitingSources : this.s.idleNoReceiverHint)
            .fontSize(Gap.body)
            .fontColor(DarkColors.onSurfaceVariant)
        }
        ForEach(
          this.rxSources,
          (source: SourceStats, index: number) => {
            Column({ space: Gap.sm }) {
              Row() {
                Text(source.name)
                  .fontSize(Gap.heading)
                  .fontColor(DarkColors.onSurface)
                  .layoutWeight(1)
                Toggle({ type: ToggleType.Switch, isOn: !source.muted })
                  .onChange((on: boolean) => {
                    this.rx?.setMute(source.streamId, !on);
                  })
              }
              .width('100%')

              Row({ space: Gap.md }) {
                Text(`${this.s.rtt} ${source.rttMs.toFixed(0)} ms`)
                  .fontSize(Gap.caption)
                  .fontColor(DarkColors.onSurfaceVariant)
                Text(`${this.s.loss} ${source.lossPct.toFixed(2)}%`)
                  .fontSize(Gap.caption)
                  .fontColor(DarkColors.onSurfaceVariant)
                Text(`${this.s.buffer} ${source.bufferedMs.toFixed(0)} ms`)
                  .fontSize(Gap.caption)
                  .fontColor(DarkColors.onSurfaceVariant)
              }
              .width('100%')

              this.LevelBarView(
                index < this.rxLevels.length ? this.rxLevels[index] : 0,
                this.meterColour(index < this.rxLevels.length ? this.rxLevels[index] : 0),
              )

              // 5-minute history: RTT + buffer watermark (Flutter parity).
              // The drawing area is reported by onAreaChange; the Canvas must
              // not assume a width, or the plot would be drawn off-scale.
              Canvas(this.chartFor(source.streamId).context())
                .width('100%')
                .height(56)
                .borderRadius(Gap.radiusSm)
                .backgroundColor(DarkColors.surfaceHigh)
                .onAreaChange((_old: Area, now: Area) => {
                  const chart = this.chartFor(source.streamId);
                  chart.resize(Number(now.width), Number(now.height));
                  this.redrawChart(source.streamId, chart);
                })
                .onReady(() => {
                  this.redrawChart(source.streamId, this.chartFor(source.streamId));
                })
              Text(`${this.s.chartWindow} · ${this.s.gapLabel} max ${this.rxMaxGap.toFixed(0)} / avg ${this.rxAvgGap.toFixed(1)} ms`)
                .fontSize(Gap.micro)
                .fontColor(DarkColors.onSurfaceVariant)
            }
            .width('100%')
            .padding(Gap.md)
            .backgroundColor(DarkColors.surface)
            .borderRadius(Gap.radiusLg)
            .alignItems(HorizontalAlign.Start)
          },
          (source: SourceStats) => `${source.streamId}`,
        )
      }
      .width('100%')
      .padding(Gap.lg)
      .alignItems(HorizontalAlign.Start)
    }
    .layoutWeight(1)
  }

  @Builder
  SenderView() {
    Scroll() {
      Column({ space: Gap.md }) {
        Row({ space: Gap.sm }) {
          this.StatusBadge(
            this.txConnected
              ? this.s.linkConnected
              : this.txRunning
                ? this.s.linkConnecting
                : this.s.linkIdle,
            this.txConnected ? Tone.Ok : this.txRunning ? Tone.Info : Tone.Neutral,
          )
          Blank()
          Button(this.txRunning ? this.s.stopSending : this.s.startSending)
            .backgroundColor(this.txRunning ? DarkColors.surfaceHigh : DarkColors.primary)
            .fontColor(this.txRunning ? DarkColors.onSurface : DarkColors.onPrimary)
            .fontSize(Gap.label)
            .onClick(() => {
              if (this.txRunning) {
                this.stopSender();
              } else {
                this.startSender();
              }
            })
        }
        .width('100%')

        Text(`${this.s.group}: ${this.groupName.length > 0 ? this.groupName : this.s.defaultGroup}`)
          .fontSize(Gap.caption)
          .fontColor(DarkColors.onSurfaceVariant)

        if (this.txError.length > 0) {
          Text(`${this.s.connectionIssue}: ${this.txError}`)
            .fontSize(Gap.caption)
            .fontColor(DarkColors.error)
        }

        if (this.txRunning) {
          Row({ space: Gap.lg }) {
            Column({ space: 2 }) {
              Text(this.s.rtt).fontSize(Gap.micro).fontColor(DarkColors.onSurfaceVariant)
              Text(`${this.txRtt.toFixed(0)} ms`).fontSize(Gap.heading).fontColor(DarkColors.onSurface)
            }
            Column({ space: 2 }) {
              Text(this.s.packetsSent).fontSize(Gap.micro).fontColor(DarkColors.onSurfaceVariant)
              Text(`${this.txSent}`).fontSize(Gap.heading).fontColor(DarkColors.onSurface)
            }
            Column({ space: 2 }) {
              Text(this.s.captureState).fontSize(Gap.micro).fontColor(DarkColors.onSurfaceVariant)
              Text(`${this.captureChunks}`).fontSize(Gap.heading).fontColor(DarkColors.onSurface)
            }
          }
          .width('100%')
          this.LevelBarView(this.txMeter.current, this.meterColour(this.txMeter.current))
        }

        Text(this.s.discoveredHosts).fontSize(Gap.label).fontColor(DarkColors.onSurface)
        if (this.hosts.length === 0) {
          Text(this.s.discoverySearching).fontSize(Gap.caption).fontColor(DarkColors.onSurfaceVariant)
        }
        ForEach(
          this.hosts,
          (host: DiscoveredReceiver) => {
            Row({ space: Gap.sm }) {
              Text(`${host.name}  ${host.address}`)
                .fontSize(Gap.body)
                .fontColor(DarkColors.onSurface)
                .layoutWeight(1)
              Button(this.selectedAddress === host.address ? '✓' : '→')
                .backgroundColor(
                  this.selectedAddress === host.address ? DarkColors.primary : DarkColors.surfaceHigh,
                )
                .fontSize(Gap.label)
                .onClick(() => {
                  this.selectedAddress = host.address;
                  this.manualHost = '';
                })
            }
            .width('100%')
            .padding(Gap.sm)
            .backgroundColor(DarkColors.surface)
            .borderRadius(Gap.radiusMd)
          },
          (host: DiscoveredReceiver) => host.instance,
        )

        Text(this.s.hostManual).fontSize(Gap.label).fontColor(DarkColors.onSurface)
        TextInput({ text: this.manualHost, placeholder: this.s.hostManualHint }).onChange(
          (value: string) => {
            this.manualHost = value;
            this.selectedAddress = '';
            Prefs.set('manualHost', value);
          },
        )

        Text(this.s.diagnosticsLog).fontSize(Gap.label).fontColor(DarkColors.onSurface)
        this.DiagnosticsLogCard()
      }
      .width('100%')
      .padding(Gap.lg)
      .alignItems(HorizontalAlign.Start)
    }
    .layoutWeight(1)
  }

  @Builder
  DiagnosticsLogCard() {
    Column({ space: Gap.xs }) {
      Row({ space: Gap.sm }) {
        Text(this.s.diagnosticsLogHint)
          .fontSize(Gap.micro)
          .fontColor(DarkColors.onSurfaceVariant)
          .layoutWeight(1)
        Button(this.s.logClear)
          .fontSize(Gap.micro)
          .backgroundColor(DarkColors.surfaceHigh)
          .onClick(() => {
            DiagnosticsLog.clear();
            this.logVersion++;
          })
        Button(this.s.logCopy)
          .fontSize(Gap.micro)
          .backgroundColor(DarkColors.surfaceHigh)
          .onClick(() => this.copyText(DiagnosticsLog.tail(240), this.s.logCopied))
      }
      .width('100%')

      if (DiagnosticsLog.isEmpty) {
        Text(this.s.logEmpty).fontSize(Gap.micro).fontColor(DarkColors.onSurfaceVariant)
      } else {
        Text(DiagnosticsLog.tail(20))
          .fontSize(9)
          .fontColor(DarkColors.onSurfaceVariant)
          .fontFamily('monospace')
          .width('100%')
          .maxLines(12)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }
    .width('100%')
    .padding(Gap.sm)
    .backgroundColor(DarkColors.surface)
    .borderRadius(Gap.radiusMd)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  SettingsView() {
    Scroll() {
      Column({ space: Gap.md }) {
        Text(this.s.deviceName).fontSize(Gap.label).fontColor(DarkColors.onSurfaceVariant)
        TextInput({ text: this.deviceName, placeholder: this.s.deviceNameHint }).onChange(
          (value: string) => {
            this.deviceName = value;
            Prefs.set('deviceName', value);
          },
        )

        Text(this.s.group).fontSize(Gap.label).fontColor(DarkColors.onSurfaceVariant)
        TextInput({ text: this.groupName, placeholder: this.s.defaultGroup }).onChange(
          (value: string) => {
            this.groupName = value.trim();
            Prefs.set('groupName', value.trim());
          },
        )
        Text(this.s.groupPassword).fontSize(Gap.label).fontColor(DarkColors.onSurfaceVariant)
        TextInput({ text: this.groupPassword, placeholder: this.s.groupPasswordHint })
          .type(InputType.Password)
          .onChange((value: string) => {
            this.groupPassword = value;
            Prefs.set('groupPassword', value);
          })
        Text(this.s.groupHint).fontSize(Gap.micro).fontColor(DarkColors.onSurfaceVariant)

        Text(this.s.jitterPreset).fontSize(Gap.label).fontColor(DarkColors.onSurfaceVariant)
        Row({ space: Gap.sm }) {
          ForEach(
            [15, 40, 85],
            (ms: number) => {
              Button(`${ms} ms`)
                .fontSize(Gap.caption)
                .backgroundColor(this.jitterMs === ms ? DarkColors.primary : DarkColors.surface)
                .onClick(() => {
                  this.jitterMs = ms;
                  Prefs.set('jitterMs', `${ms}`);
                })
            },
            (ms: number) => `${ms}`,
          )
        }

        Text(this.s.language).fontSize(Gap.label).fontColor(DarkColors.onSurfaceVariant)
        Row({ space: Gap.sm }) {
          ForEach(
            [AppLocale.Zh, AppLocale.En],
            (loc: AppLocale) => {
              Button(LocaleStore.label(loc))
                .fontSize(Gap.caption)
                .backgroundColor(this.locale === loc ? DarkColors.primary : DarkColors.surface)
                .onClick(() => this.setLocale(loc))
            },
            (loc: AppLocale) => loc,
          )
        }

        Text(this.s.diagnostics).fontSize(Gap.label).fontColor(DarkColors.onSurfaceVariant)
        Row({ space: Gap.sm }) {
          Button(this.s.diagnosticsRefresh)
            .fontSize(Gap.micro)
            .backgroundColor(DarkColors.surfaceHigh)
            .onClick(() => this.refreshDiagnostics())
          Button(this.s.diagnosticsCopy)
            .fontSize(Gap.micro)
            .backgroundColor(DarkColors.surfaceHigh)
            .onClick(() => this.copyText(this.diagText, this.s.diagnosticsCopied))
        }
        Text(this.diagText.length > 0 ? this.diagText : '—')
          .fontSize(9)
          .fontFamily('monospace')
          .fontColor(DarkColors.onSurfaceVariant)
          .width('100%')

        Text(this.s.autoSaveHint)
          .fontSize(Gap.micro)
          .fontColor(DarkColors.onSurfaceVariant)
          .width('100%')
      }
      .width('100%')
      .padding(Gap.lg)
      .alignItems(HorizontalAlign.Start)
    }
    .layoutWeight(1)
  }
}
