/**
 * HarmonicBus for HarmonyOS (ArkTS).
 *
 * One app, three tabs (same shape as the Android build):
 *   - 采集端 (Sender): captures this device's system playback
 *     (AVScreenCapture, native) and streams it to a receiver in the group.
 *   - 接收端 (Receiver): mixes this LAN group's senders and plays them on the
 *     device output (native OHAudio inside libhb_bridge.so).
 *   - 设置 (Settings): software-level settings only.
 *
 * Design contract: all copy comes from the generated string table
 * (ui-contract/strings.*.json, shared with Flutter) and all colours / spacing /
 * control geometry from the generated theme (ui-contract/tokens.json). The page
 * composes the shared components in `common/Widgets.ets`; it does not style
 * anything itself — that is what keeps it identical to the Android build.
 */

import { promptAction } from '@kit.ArkUI';
import { pasteboard } from '@kit.BasicServicesKit';
import {
  DiscoverySession,
  DiscoveredReceiver,
  DiscoveredSender,
  ReceiverSession,
  ReceiverState,
  SenderSession,
  SenderState,
  SourceStats,
  diagnostics,
} from '../common/NativeCore';
import { AppLocale, LocaleStore, fmt, table } from '../common/I18n';
import { DiagnosticsLog } from '../common/DiagnosticsLog';
import {
  Gap,
  HbBadge,
  HbButton,
  HbCard,
  HbField,
  HbNotice,
  HbSegmented,
  LevelMeter,
  MetricHistory,
  MetricSample,
  meterColour,
  Tone,
} from '../common/Widgets';
import { MetricsChart } from '../common/MetricsChart';
import {
  ChartSpec,
  Colors,
  ControlSpec,
  Dimens,
  MeterSpec,
  NavSpec,
  TextSize,
} from '../common/generated/Theme';
import { StringsTable } from '../common/generated/Strings';
import libCapture from 'libhb.so';

type Role = 'receiver' | 'sender' | 'settings';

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

/**
 * 从 Prefs 读回已勾选的设备名（\n 分隔存储）。
 *
 * 按**设备名**持久化：改名即失效——这是设计（设备名就是身份）。
 */
function selectedFromPrefs(): string[] {
  const raw = Prefs.get('rxSelectedSenders', '');
  if (raw.length === 0) {
    return [];
  }
  const out: string[] = [];
  for (const part of raw.split('\n')) {
    if (part.length > 0) {
      out.push(part);
    }
  }
  return out;
}

@Entry
@Component
struct Index {
  @State role: Role = 'receiver';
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

  // 接收端设备列表（2026-11-01）
  @State rxSenders: DiscoveredSender[] = [];
  @State rxAcceptAll: boolean = Prefs.get('rxAcceptAll', '1') === '1';
  @State rxSelected: string[] = selectedFromPrefs();
  /** 当前正在向本机推流的源 IP（回环守卫用）。 */
  @State rxSourceHosts: string[] = [];

  private get s(): StringsTable {
    return table(this.locale);
  }

  aboutToAppear(): void {
    // 与 Android 一致：启动停在接收端，并记住上次用的角色。
    const saved = Prefs.get('role', 'receiver');
    this.role = saved === 'sender' ? 'sender' : saved === 'settings' ? 'settings' : 'receiver';
    if (this.role === 'sender') {
      this.startDiscovery();
    } else if (this.role === 'receiver') {
      // 常开：进接收端页即开始接收，不再需要先点「开始接收」。
      this.startReceiver();
    }
  }

  aboutToDisappear(): void {
    this.stopReceiver();
    this.stopSender();
  }

  private setLocale(next: AppLocale): void {
    this.locale = next;
    LocaleStore.set(next);
  }

  private setRole(next: Role): void {
    if (this.role === next) {
      return;
    }
    this.role = next;
    Prefs.set('role', next);
    if (next === 'sender') {
      this.startDiscovery();
    } else {
      this.stopDiscovery();
    }
    // 常开：切回接收端时，若未在跑就自动启动。
    if (next === 'receiver' && !this.rxRunning) {
      this.startReceiver();
    }
    if (next === 'settings') {
      this.refreshDiagnostics();
    }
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

  /** 刷新设备列表并把勾选推给 Rust（每次刷新都重推：邀请目标是快照）。 */
  private pollSenders(): void {
    if (this.rx === null) {
      return;
    }
    this.rxSenders = this.rx.senders();
    // 回环守卫的数据来源：每次都向 Rust 要当前值。
    this.rxSourceHosts = this.rx.sourceHosts();
    this.applyAdmission();
  }

  /** 把勾选状态推给 Rust：准入策略 + 邀请目标。 */
  private applyAdmission(): void {
    if (this.rx === null) {
      return;
    }
    // 只有当前真在播报的设备才能被邀请（离线设备先勾着，等它回来）。
    const live: string[] = [];
    for (const sender of this.rxSenders) {
      if (!sender.stale && this.rxSelected.indexOf(sender.name) >= 0) {
        live.push(sender.name);
      }
    }
    this.rx.setAdmission(this.rxAcceptAll, this.rxSelected, live);
  }

  /** 切换「全部接收」。 */
  private setAcceptAll(next: boolean): void {
    this.rxAcceptAll = next;
    Prefs.set('rxAcceptAll', next ? '1' : '0');
    this.applyAdmission();
  }

  /** 勾选/取消勾选一台设备（按设备名：改名即失效）。 */
  private toggleSender(name: string): void {
    const next: string[] = [];
    let removed = false;
    for (const item of this.rxSelected) {
      if (item === name) {
        removed = true;
      } else {
        next.push(item);
      }
    }
    if (!removed) {
      next.push(name);
    }
    this.rxSelected = next;
    Prefs.set('rxSelectedSenders', next.join('\n'));
    this.applyAdmission();
  }

  /**
   * 回环强制拦截：本机正在收某 IP 的音频时，不允许向该 IP 推流。
   *
   * A↔B 互推会形成正反馈哮叫（系统采集采的是扬声器回环、无回声消除），
   * 所以这是硬拦截而不是提示，手动选择也不放行。
   */
  private loopbackBlocked(address: string): boolean {
    const host = address.split(':')[0];
    if (host.length === 0) {
      return false;
    }
    for (const blocked of this.rxSourceHosts) {
      if (blocked === host) {
        return true;
      }
    }
    return false;
  }

  private pollReceiver(): void {
    if (this.rx === null) {
      return;
    }
    const state: ReceiverState = this.rx.snapshot();
    // 设备列表与源 IP 跟着 1 Hz 快照走，不另开定时器。
    this.pollSenders();
    this.rxRunning = state.running;
    this.rxSources = state.sources;
    this.rxMaxGap = state.maxArrivalGapMs;
    this.rxAvgGap = state.avgArrivalGapMs;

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
    // 回环强制拦截（与 Android/Windows 一致）：本机正在收该 IP 的音频时，
    // 向它推流会形成正反馈哮叫。这是安全限制，不能手动绕过。
    if (this.loopbackBlocked(peer)) {
      promptAction.showToast({ message: this.s.loopbackBlocked });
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

  private roleTitle(): string {
    if (this.role === 'receiver') {
      return this.s.roleReceive;
    }
    if (this.role === 'sender') {
      return this.s.roleCapture;
    }
    return this.s.settings;
  }

  // ---- UI ----------------------------------------------------------------

  build() {
    Column() {
      this.TitleBar();
      if (this.role === 'receiver') {
        this.ReceiverView();
      } else if (this.role === 'sender') {
        this.SenderView();
      } else {
        this.SettingsView();
      }
      this.BottomNav();
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Colors.background);
  }

  /** 顶部标题栏：品牌 + 当前页标题（与 Flutter 的内容区标题行同构）。 */
  @Builder
  TitleBar() {
    Row({ space: Gap.sm }) {
      Text('♪')
        .fontSize(TextSize.titleMedium)
        .fontColor(Colors.foreground);
      Text('HarmonicBus')
        .fontSize(TextSize.titleMedium)
        .fontWeight(FontWeight.Bold)
        .fontColor(Colors.foreground);
      Text(this.roleTitle())
        .fontSize(TextSize.bodySmall)
        .fontColor(Colors.foregroundSubtlest);
    }
    .width('100%')
    .height(ControlSpec.titleBarHeight)
    .padding({ left: Dimens.lg, right: Dimens.lg })
    .backgroundColor(Colors.header)
    .border({ width: { bottom: 1 }, color: Colors.border });
  }

  /** 底部导航（手机形态）：三项等分，选中浅蓝底 + 深字。 */
  @Builder
  BottomNav() {
    Row() {
      this.NavItem(this.s.roleCapture, 'sender');
      this.NavItem(this.s.roleReceive, 'receiver');
      this.NavItem(this.s.settings, 'settings');
    }
    .width('100%')
    .height(NavSpec.itemHeightMobile)
    .backgroundColor(Colors.panel)
    .border({ width: { top: 1 }, color: Colors.border });
  }

  @Builder
  NavItem(label: string, target: Role) {
    Column() {
      Text(label)
        .fontSize(NavSpec.labelFontMobile)
        .fontColor(this.role === target ? Colors.foreground : Colors.foregroundSubtle)
        .fontWeight(this.role === target ? FontWeight.Bold : FontWeight.Normal);
    }
    .layoutWeight(1)
    .height(NavSpec.itemHeightMobile - 2)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.role === target ? Colors.accent : Color.Transparent)
    .onClick(() => this.setRole(target));
  }

  @Builder
  LevelBarView(fraction: number, colour: string) {
    Stack({ alignContent: Alignment.Start }) {
      Row()
        .width('100%')
        .height(MeterSpec.height)
        .backgroundColor(Colors.surface)
        .borderRadius(MeterSpec.height / 2);
      Row()
        .width(`${Math.max(2, fraction * 100)}%`)
        .height(MeterSpec.height)
        .backgroundColor(colour)
        .borderRadius(MeterSpec.height / 2);
    }
    .width('100%')
    .height(MeterSpec.height);
  }

  @Builder
  ReceiverView() {
    Scroll() {
      Column({ space: Gap.md }) {
        // 设备列表（2026-11-01）：接收端常开，先把「谁可以发给我」摆出来。
        HbCard({ title: this.s.receiverDevicesTitle }) {
          Column({ space: Gap.sm }) {
            Row({ space: Gap.sm }) {
              Text(this.s.receiverAcceptAll)
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtlest);
              Blank();
              Toggle({ type: ToggleType.Switch, isOn: this.rxAcceptAll })
                .onChange((isOn: boolean) => this.setAcceptAll(isOn));
            }
            .width('100%');

            if (this.rxSenders.length === 0) {
              Text(this.s.receiverNoSenders)
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtle);
            } else {
              ForEach(this.rxSenders, (sender: DiscoveredSender) => {
                Row({ space: Gap.sm }) {
                  Checkbox()
                    .select(this.rxAcceptAll || this.rxSelected.indexOf(sender.name) >= 0)
                    .enabled(!this.rxAcceptAll)
                    .onChange(() => this.toggleSender(sender.name));
                  Column({ space: 2 }) {
                    Text(sender.name)
                      .fontSize(TextSize.titleSmall)
                      .fontColor(sender.stale ? Colors.foregroundSubtle : Colors.foreground);
                    Text(sender.stale ?
                      `${sender.host} · ${this.s.deviceMaybeOffline}` : sender.host)
                      .fontSize(TextSize.caption)
                      .fontColor(Colors.foregroundSubtle);
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1);
                }
                .width('100%');
              }, (sender: DiscoveredSender) => sender.name);
            }
          }
          .width('100%');
        }

        Row({ space: Gap.sm }) {
          HbBadge({
            label: this.rxRunning ? this.s.statusRunning : this.s.statusStopped,
            tone: this.rxRunning ? Tone.Ok : Tone.Neutral,
          });
          Blank();
        }
        .width('100%');

        HbButton({
          label: this.rxRunning ? this.s.stopReceiver : this.s.startReceiver,
          primary: !this.rxRunning,
          onTap: () => {
            if (this.rxRunning) {
              this.stopReceiver();
            } else {
              this.startReceiver();
            }
          },
        });

        HbCard({ title: this.s.runtimeSettings }) {
          Column({ space: Gap.sm }) {
            Text(fmt(this.s.bufferTargetFmt, 'ms', this.rxTargetMs.toFixed(0)))
              .fontSize(TextSize.bodySmall)
              .fontColor(Colors.foregroundSubtlest);
            Text(
              `${this.s.group}: ${this.groupName.length > 0 ? this.groupName : this.s.defaultGroup}`,
            )
              .fontSize(TextSize.bodySmall)
              .fontColor(Colors.foregroundSubtlest);
            if (this.rxRunning) {
              Text(`${this.s.gapLabel} max ${this.rxMaxGap.toFixed(0)} / avg ${this.rxAvgGap.toFixed(1)} ms`)
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtlest);
            }
            HbSegmented({
              options: [`${this.s.wired} · 15`, `${this.s.wifi} · 40`, `${this.s.stable} · 85`],
              selected: this.jitterMs === 15 ? 0 : this.jitterMs === 40 ? 1 : 2,
              onSelect: (index: number) => {
                if (this.rxRunning) {
                  return;
                }
                const next = index === 0 ? 15 : index === 1 ? 40 : 85;
                this.jitterMs = next;
                Prefs.set('jitterMs', `${next}`);
              },
            });
            HbField({
              label: this.s.groupNameLabel,
              hint: this.s.groupNameHint,
              text: this.groupName,
              isEnabled: !this.rxRunning,
              onText: (value: string) => {
                this.groupName = value.trim();
                Prefs.set('groupName', this.groupName);
              },
            });
            HbField({
              label: this.s.groupPassword,
              hint: this.s.groupPasswordHint,
              text: this.groupPassword,
              password: true,
              isEnabled: !this.rxRunning,
              onText: (value: string) => {
                this.groupPassword = value;
                Prefs.set('groupPassword', value);
              },
            });
            if (this.rxRunning) {
              Text(
                fmt(this.s.jitterLockedHintFmt, 'ms', this.rxTargetMs.toFixed(0)),
              )
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtlest);
            }
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start);
        }

        if (this.rxSources.length === 0) {
          HbCard() {
            Text(this.rxRunning ? this.s.waitingSources : this.s.idleNoReceiverHint)
              .fontSize(TextSize.bodyMedium)
              .fontColor(Colors.foregroundSubtle);
          }
        }

        ForEach(
          this.rxSources,
          (source: SourceStats, index: number) => {
            HbCard() {
              Column({ space: Gap.sm }) {
                Row() {
                  Text(source.name)
                    .fontSize(TextSize.titleSmall)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Colors.foreground)
                    .layoutWeight(1);
                  Toggle({ type: ToggleType.Switch, isOn: !source.muted })
                    .onChange((on: boolean) => {
                      this.rx?.setMute(source.streamId, !on);
                    });
                }
                .width('100%');

                Row({ space: Gap.md }) {
                  Text(`${this.s.rtt} ${source.rttMs.toFixed(0)} ms`)
                    .fontSize(TextSize.bodySmall)
                    .fontColor(Colors.foregroundSubtle);
                  Text(`${this.s.loss} ${source.lossPct.toFixed(2)}%`)
                    .fontSize(TextSize.bodySmall)
                    .fontColor(Colors.foregroundSubtle);
                  Text(`${this.s.buffer} ${source.bufferedMs.toFixed(0)} ms`)
                    .fontSize(TextSize.bodySmall)
                    .fontColor(Colors.foregroundSubtle);
                }
                .width('100%');

                this.LevelBarView(
                  index < this.rxLevels.length ? this.rxLevels[index] : 0,
                  meterColour(index < this.rxLevels.length ? this.rxLevels[index] : 0),
                );

                // 5-minute history: RTT + buffer watermark (Flutter parity).
                Canvas(this.chartFor(source.streamId).context())
                  .width('100%')
                  .height(ChartSpec.height)
                  .borderRadius(Dimens.radiusSm)
                  .backgroundColor(Colors.surface)
                  .onAreaChange((_old: Area, now: Area) => {
                    const chart = this.chartFor(source.streamId);
                    chart.resize(Number(now.width), Number(now.height));
                    this.redrawChart(source.streamId, chart);
                  })
                  .onReady(() => {
                    this.redrawChart(source.streamId, this.chartFor(source.streamId));
                  });
                Text(
                  `${this.s.chartWindow} · ${this.s.gapLabel} max ${this.rxMaxGap.toFixed(0)} / avg ${this.rxAvgGap.toFixed(1)} ms`,
                )
                  .fontSize(TextSize.labelSmall)
                  .fontColor(Colors.foregroundSubtlest);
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
      .alignItems(HorizontalAlign.Start);
    }
    .layoutWeight(1)
    .scrollBar(BarState.Auto);
  }

  @Builder
  SenderView() {
    Scroll() {
      Column({ space: Gap.md }) {
        Row({ space: Gap.sm }) {
          HbBadge({
            label: this.txConnected
              ? this.s.linkConnected
              : this.txRunning
                ? this.s.linkConnecting
                : this.s.linkIdle,
            tone: this.txConnected ? Tone.Ok : this.txRunning ? Tone.Info : Tone.Neutral,
          });
          Blank();
        }
        .width('100%');

        HbButton({
          label: this.txRunning ? this.s.stopSending : this.s.startSending,
          primary: !this.txRunning,
          onTap: () => {
            if (this.txRunning) {
              this.stopSender();
            } else {
              this.startSender();
            }
          },
        });

        if (this.txError.length > 0) {
          HbNotice({
            message: `${this.s.connectionIssue}: ${this.txError}`,
            tone: Tone.Bad,
          });
        }

        HbCard({ title: this.s.group }) {
          Column({ space: Gap.sm }) {
            Text(this.s.groupHint)
              .fontSize(TextSize.bodySmall)
              .fontColor(Colors.foregroundSubtlest);
            HbField({
              label: this.s.groupNameLabel,
              hint: this.s.groupNameHint,
              text: this.groupName,
              isEnabled: !this.txRunning,
              onText: (value: string) => {
                this.groupName = value.trim();
                Prefs.set('groupName', this.groupName);
                this.startDiscovery();
              },
            });
            HbField({
              label: this.s.groupPassword,
              hint: this.s.groupPasswordHint,
              text: this.groupPassword,
              password: true,
              isEnabled: !this.txRunning,
              onText: (value: string) => {
                this.groupPassword = value;
                Prefs.set('groupPassword', value);
              },
            });
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start);
        }

        HbCard({ title: this.s.targetHost }) {
          Column({ space: Gap.sm }) {
            Text(this.s.discoveredHosts)
              .fontSize(TextSize.bodySmall)
              .fontColor(Colors.foregroundSubtlest);
            if (this.hosts.length === 0) {
              Text(this.s.discoverySearching)
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtlest);
            }
            ForEach(
              this.hosts,
              (host: DiscoveredReceiver) => {
                Row({ space: Gap.sm }) {
                  Column({ space: 2 }) {
                    Text(host.name)
                      .fontSize(TextSize.bodyMedium)
                      .fontColor(Colors.foreground);
                    Text(host.address)
                      .fontSize(TextSize.bodySmall)
                      .fontColor(Colors.foregroundSubtlest);
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start);
                  Text(this.selectedAddress === host.address ? '✓' : '→')
                    .fontSize(TextSize.bodyMedium)
                    .fontColor(
                      this.selectedAddress === host.address ? Colors.info : Colors.foregroundSubtlest,
                    );
                }
                .width('100%')
                .padding({ left: Dimens.sm, right: Dimens.sm, top: 6, bottom: 6 })
                .backgroundColor(
                  this.selectedAddress === host.address ? Colors.accent : Color.Transparent,
                )
                .borderRadius(Dimens.radiusMd)
                .onClick(() => {
                  this.selectedAddress = host.address;
                  this.manualHost = '';
                });
              },
              (host: DiscoveredReceiver) => host.instance,
            );
            HbField({
              label: this.s.hostManual,
              hint: this.s.hostManualHint,
              text: this.manualHost,
              isEnabled: !this.txRunning,
              onText: (value: string) => {
                this.manualHost = value;
                this.selectedAddress = '';
                Prefs.set('manualHost', value);
              },
            });
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start);
        }

        if (this.txRunning) {
          HbCard() {
            Column({ space: Gap.sm }) {
              Row({ space: Gap.lg }) {
                Column({ space: 2 }) {
                  Text(this.s.rtt)
                    .fontSize(TextSize.labelSmall)
                    .fontColor(Colors.foregroundSubtlest);
                  Text(`${this.txRtt.toFixed(0)} ms`)
                    .fontSize(TextSize.titleSmall)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Colors.foreground);
                }
                Column({ space: 2 }) {
                  Text(this.s.packetsSent)
                    .fontSize(TextSize.labelSmall)
                    .fontColor(Colors.foregroundSubtlest);
                  Text(`${this.txSent}`)
                    .fontSize(TextSize.titleSmall)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Colors.foreground);
                }
                Column({ space: 2 }) {
                  Text(this.s.captureState)
                    .fontSize(TextSize.labelSmall)
                    .fontColor(Colors.foregroundSubtlest);
                  Text(`${this.captureChunks}`)
                    .fontSize(TextSize.titleSmall)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Colors.foreground);
                }
              }
              .width('100%');
              this.LevelBarView(this.txMeter.current, this.txMeter.colour);
            }
            .width('100%')
            .alignItems(HorizontalAlign.Start);
          }
        }

        this.DiagnosticsLogCard();
      }
      .width('100%')
      .padding(Dimens.lg)
      .alignItems(HorizontalAlign.Start);
    }
    .layoutWeight(1)
    .scrollBar(BarState.Auto);
  }

  @Builder
  DiagnosticsLogCard() {
    HbCard({ title: this.s.diagnosticsLog }) {
      Column({ space: Gap.xs }) {
        Row({ space: Gap.sm }) {
          Text(this.s.diagnosticsLogHint)
            .fontSize(TextSize.labelSmall)
            .fontColor(Colors.foregroundSubtlest)
            .layoutWeight(1);
          Text(this.s.logClear)
            .fontSize(TextSize.labelSmall)
            .fontColor(Colors.foreground)
            .padding({ left: Dimens.sm, right: Dimens.sm, top: 2, bottom: 2 })
            .backgroundColor(Colors.surface)
            .borderRadius(Dimens.radiusSm)
            .onClick(() => {
              DiagnosticsLog.clear();
              this.logVersion++;
            });
          Text(this.s.logCopy)
            .fontSize(TextSize.labelSmall)
            .fontColor(Colors.foreground)
            .padding({ left: Dimens.sm, right: Dimens.sm, top: 2, bottom: 2 })
            .backgroundColor(Colors.surface)
            .borderRadius(Dimens.radiusSm)
            .onClick(() => this.copyText(DiagnosticsLog.tail(240), this.s.logCopied));
        }
        .width('100%');

        if (DiagnosticsLog.isEmpty) {
          Text(this.s.logEmpty)
            .fontSize(TextSize.labelSmall)
            .fontColor(Colors.foregroundSubtlest);
        } else {
          Text(DiagnosticsLog.tail(20))
            .fontSize(9)
            .fontColor(Colors.foregroundSubtle)
            .fontFamily('monospace')
            .width('100%')
            .maxLines(12)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
        }
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start);
    }
  }

  @Builder
  SettingsView() {
    Scroll() {
      Column({ space: Gap.md }) {
        HbCard({ title: this.s.deviceName }) {
          HbField({
            hint: this.s.deviceNameHint,
            text: this.deviceName,
            onText: (value: string) => {
              this.deviceName = value;
              Prefs.set('deviceName', value);
            },
          })
        }

        HbCard({ title: this.s.language }) {
          HbSegmented({
            options: [LocaleStore.label(AppLocale.Zh), LocaleStore.label(AppLocale.En)],
            selected: this.locale === AppLocale.Zh ? 0 : 1,
            onSelect: (index: number) => {
              this.setLocale(index === 0 ? AppLocale.Zh : AppLocale.En);
            },
          })
        }

        HbCard({ title: this.s.diagnostics }) {
          Column({ space: Gap.sm }) {
            Row({ space: Gap.sm }) {
              Text(this.s.diagnosticsRefresh)
                .fontSize(TextSize.labelSmall)
                .fontColor(Colors.foreground)
                .padding({ left: Dimens.sm, right: Dimens.sm, top: 2, bottom: 2 })
                .backgroundColor(Colors.surface)
                .borderRadius(Dimens.radiusSm)
                .onClick(() => this.refreshDiagnostics());
              Text(this.s.diagnosticsCopy)
                .fontSize(TextSize.labelSmall)
                .fontColor(Colors.foreground)
                .padding({ left: Dimens.sm, right: Dimens.sm, top: 2, bottom: 2 })
                .backgroundColor(Colors.surface)
                .borderRadius(Dimens.radiusSm)
                .onClick(() => this.copyText(this.diagText, this.s.diagnosticsCopied));
            }
            .width('100%');

            Text(this.diagText.length > 0 ? this.diagText : '—')
              .fontSize(9)
              .fontFamily('monospace')
              .fontColor(Colors.foregroundSubtle)
              .width('100%');
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start);
        }

        Text(this.s.autoSaveHint)
          .fontSize(TextSize.labelSmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%');
        Text(this.s.versionFooter)
          .fontSize(TextSize.labelSmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%');
      }
      .width('100%')
      .padding(Dimens.lg)
      .alignItems(HorizontalAlign.Start);
    }
    .layoutWeight(1)
    .scrollBar(BarState.Auto);
  }
}

