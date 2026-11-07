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
  presenceStart,
  presenceStop,
} from '../common/NativeCore';
import { AppLocale, LocaleStore, fmt, table } from '../common/I18n';
import { DiagnosticsLog } from '../common/DiagnosticsLog';
import { Prefs } from '../common/Prefs';
import { applySystemBar } from '../common/SystemBar';
import {
  AppThemeMode,
  initThemeMode,
  isDark,
  setThemeMode,
  themeMode,
} from '../common/ThemeMode';
import { common } from '@kit.AbilityKit';
import { display } from '@kit.ArkUI';
import {
  Gap,
  HbBadge,
  HbButton,
  HbCard,
  HbField,
  HbNotice,
  HbSegmented,
  HbSettingsGroup,
  HbSettingsRow,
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
  SettingsSpec,
  TextSize,
  UiScale,
  Weights,
} from '../common/generated/Theme';
import { EN, ZH, StringsTable } from '../common/generated/Strings';
import libCapture from 'libhb.so';

type Role = 'receiver' | 'sender' | 'settings';

interface CaptureStats {
  running: boolean;
  chunks: number;
  dropped: number;
  error: number;
  /** 诊断：PCM 环是否已挂上（false = 采集启动了但没数据通道）。 */
  hasFeed: boolean;
  /** 诊断：回调真正提交数（增长 = 数据在进来）。 */
  cbs: number;
  /** 诊断：被提前 return 掉的回调数。 */
  skipped: number;
  /** 诊断：采集初始化停在哪一步（10x=Init 20x=SetCallback 30x=Start 100=成功）。 */
  stage: number;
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
  // 默认 -1 = 自适应档（引擎按实测抖动在 12–60ms 内选目标水位）。
  // 原因见 settings_controller.dart 同名注释：早期的 overruns 爆表是 OHAudio 延迟模式
  // 枚举值错误导致的，已修正；真机验证自适应稳定。
  @State jitterMs: number = Number(Prefs.get('jitterMs', '-1'));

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
  /** 采集是否已启动（防止 pollSender 重复调 hbCaptureStart）。 */
  private captureStarted: boolean = false;
  /** 诊断：pollSender 跑了多少次、其中多少次 running=true。 */
  /** hbCaptureStart 最后一次的返回/异常文本。 */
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
  /**
   * 主题版本号。调色板是模块级普通变量，ArkUI 不会因它变化而重建界面；
   * 改这个 @State 会让根组件重新 build，配合下面 ForEach 的 key 变化，
   * 整棵子树销毁重建，保证每个子组件都重新读颜色。
   */
  @State themeRev: number = 0;
  /** 信标状态（诊断用）。鸿蒙上 native 打不了 hilog，只能拿回到 ArkTS 展示。 */
  @State presenceState: string = 'idle';

  // 接收端设备列表（2026-11-01）
  // 注意：不能在字段声明处调用 Prefs —— ArkTS 的 struct 字段初始化顺序会让
  // `this` 在某些 getter 里尚未完全构造，导致 `this.s` 为 undefined 而崩溃。
  // 改为 aboutToAppear 里赋值。
  @State rxSenders: DiscoveredSender[] = [];
  @State rxAcceptAll: boolean = true;
  @State rxSelected: string[] = [];
  /** 当前正在向本机推流的源 IP（回环守卫用）。 */
  @State rxSourceHosts: string[] = [];

  /**
   * 文案表。
   *
   * 用**方法**而非 getter：ArkTS 的 struct 把 getter 编译成属性访问，
   * 在 `@Builder` / initialRender 阶段 `this.s` 会得到 undefined，
   * 直接导致界面崩溃（2026-11-01 真机实测发现）。
   */
  /**
   * 把系统栏（状态栏 + 底部导航条）调成当前主题的配色。
   *
   * 页面里改不了窗口属性，必须拿 ability 上下文去改。
   * 深色下不调的话，底部会露出一条系统白底。
   */
  private syncSystemBar(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      applySystemBar(ctx, isDark());
    } catch (error) {
      // 拿不到上下文就算了：顶多系统栏保持默认。
    }
  }

  private S(): StringsTable {
    // 防御：@Builder 里的 `this` 在某些时机下可能拿不到完整的
    // struct 实例（locale 为 undefined），直接返回 undefined 会让界面崩溃。
    // 这里兜底到中文表，宁可文案不对也不能白屏。
    return table(this.locale ?? AppLocale.Zh) ?? ZH;
  }

  aboutToAppear(): void {
    // 大屏等比缩放：先按窗口宽度定系数，再建任何界面。系数为 1 时与原来完全一致。
    // 判据用逻辑宽度（vp）：手机上 ≈360vp，这块平板 ≈920vp。600 是常见的
    // 手机/平板分界（Material 的 compact/medium 边界）。
    try {
      const d = display.getDefaultDisplaySync();
      const density = d.densityPixels > 0 ? d.densityPixels : 1;
      const vpWidth = d.width / density;
      UiScale.setFactor(vpWidth >= 600 ? 1.3 : 1);
      DiagnosticsLog.add(`ui scale=${UiScale.current} vpWidth=${vpWidth.toFixed(0)}`);
    } catch (error) {
      UiScale.setFactor(1);
    }
    // 主题要在首帧之前定下来，否则会先闪一下浅色。
    // 回调里改 themeRev：用户手动切换、或系统配色变化时都走这条。
    // 自适应档的起烋目标是 20ms（与 Rust AUTO_START_MS 一致），
    // 不能沿用 @State 声明里的 40 —— 否则未开始接收时就显示“自动 · 40”。
    if (this.jitterMs < 0) {
      this.rxTargetMs = 20;
    } else {
      this.rxTargetMs = this.jitterMs;
    }
    initThemeMode(this.getUIContext(), () => {
      this.themeRev = this.themeRev + 1;
      this.syncSystemBar();
    });
    this.syncSystemBar();
    // 设备列表的持久化状态在这里读（不能放字段声明处，见上方注释）。
    this.rxAcceptAll = Prefs.get('rxAcceptAll', '1') === '1';
    this.rxSelected = selectedFromPrefs();
    // 与 Android 一致：启动停在接收端，并记住上次用的角色。
    const saved = Prefs.get('role', 'receiver');
    this.role = saved === 'sender' ? 'sender' : saved === 'settings' ? 'settings' : 'receiver';
    if (this.role === 'sender') {
      this.startDiscovery();
      presenceStart(
        this.deviceName.length > 0 ? this.deviceName : 'HarmonyOS',
        this.groupName,
      );
    }
    // 接收端**不再自动开始**（2026-11-04 用户反馈）。
    //
    // 之前是常开设计：一打开应用就默默占住 UDP 46001 开始收音频。
    // 问题在于：用户没点过任何东西就被占端口，且与采集端不对称
    // （采集端从不自动推流）。现在两边都需要点一下。
  }

  aboutToDisappear(): void {
    presenceStop();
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
    // 这些都是**同步** NAPI 调用，拿在点击处理里跑会把页面
    // 切换拖到几秒以后（实测 5.0 s）。丢到下一帧再做：
    // 用户先看到页面切过去，背后的连接建立不再阻塞交互。
    setTimeout(() => {
      this.applyRoleSideEffects(next);
    }, 0);
  }

  /** 切页后的副作用（启停发现 / 接收 / 诊断刷新）。
   *
   * 单独抽出来是为了能用 setTimeout 推到下一帧：这些调用都是同步
   * NAPI，直接写在 onClick 里会让页面切换看上去卡了好几秒。
   */
  private applyRoleSideEffects(next: Role): void {
    if (next === 'sender') {
      this.startDiscovery();
      // 让接收端的设备列表能看到本机。
      // Flutter 是页面级广播（不是开始推流才广播），这里对齐。
      try {
        presenceStart(
          this.deviceName.length > 0 ? this.deviceName : 'HarmonyOS',
          this.groupName,
        );
        this.presenceState = `started name=${this.deviceName} group=${this.groupName}`;
      } catch (error) {
        this.presenceState = `start failed: ${error.message}`;
      }
    } else {
      this.stopDiscovery();
      try {
        presenceStop();
        this.presenceState = 'stopped';
      } catch (error) {
        this.presenceState = `stop failed: ${error.message}`;
      }
    }
    // 切回接收端也**不自动启动**：用户要么当前会话还在
    // （本来就在接收，不应被切页弄断），要么上次已经停了
    // ——那就保持停着，等用户点「开始接收」。
    if (next === 'settings') {
      this.refreshDiagnostics();
    }
  }

  // ---- Receiver ----------------------------------------------------------

  private startReceiver(): void {
    // 幂等：已经有句柄就先停掉。
    //
    // 之前没有这层保护，一旦重复调用，第二次会因为
    // 音频端口 46001 已被自己占用而报
    // "bind audio UDP 0.0.0.0:46001: Address in use"——用户看到的就是一个
    // 弹窗，而且旧会话句柄还被丢掉泄漏。
    if (this.rx !== null) {
      this.stopReceiver();
    }
    try {
      this.rx = ReceiverSession.start(
        this.deviceName.length > 0 ? this.deviceName : 'HarmonyOS',
        this.jitterMs,
        this.groupName,
        this.groupPassword,
      );
      // 自适应档传 -1；当前水位由引擎回报的 targetMs 决定。
    this.rxTargetMs = this.jitterMs < 0 ? 20 : this.jitterMs;
      this.rxRunning = true;
      this.rxMeters.clear();
      this.rxHistory.clear();
      this.rxCharts.clear();
      this.rxTimer = setInterval(() => this.pollReceiver(), 1000);
    } catch (error) {
      this.getUIContext().getPromptAction().showToast({
        message: this.S().errStartFailedFmt.replace('{detail}', error.message),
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
    // 自适应档：把引擎实际选中的目标同步到界面/图表基准线。
    if (this.jitterMs < 0 && state.sources.length > 0) {
      let sum = 0;
      let n = 0;
      for (const source of state.sources) {
        if (source.targetMs > 0) {
          sum += source.targetMs;
          n += 1;
        }
      }
      if (n > 0) {
        this.rxTargetMs = sum / n;
      }
    }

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
      this.getUIContext().getPromptAction().showToast({ message: this.S().hostManual });
      return;
    }
    // 回环强制拦截（与 Android/Windows 一致）：本机正在收该 IP 的音频时，
    // 向它推流会形成正反馈哮叫。这是安全限制，不能手动绕过。
    if (this.loopbackBlocked(peer)) {
      this.getUIContext().getPromptAction().showToast({ message: this.S().loopbackBlocked });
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

      // 采集不能在这里启动：`hbCaptureStart()` 内部会先检查
      // `hb_ohos_sender_active()`，而它要求 Rust 侧 `running` 已经为 true。
      // `SenderSession.start()` 刚返回时 TCP 握手可能还没完成，
      // 立即调会抛 "no active sender session"，采集永远不启动、
      // 采集状态永远 0。改成由 pollSender 在看到 running 后补启动。
      this.captureStarted = false;
      this.captureTimer = setInterval(() => this.pollCapture(), 1000);
      this.startLogTimer();
      DiagnosticsLog.add(
        `sender start peer=${peer} group=${this.groupName.length > 0 ? this.groupName : '(default)'}`,
      );
    } catch (error) {
      this.txError = this.S().errStartFailedFmt.replace('{detail}', error.message);
      this.getUIContext().getPromptAction().showToast({ message: this.txError });
      DiagnosticsLog.add(`sender start failed: ${error.message}`);
    }
  }

  private pollSender(): void {
    if (this.tx === null) {
      return;
    }
    const state: SenderState = this.tx.snapshot();
    this.txRunning = state.running;
    // 等 Rust 侧真正 running 后再启动采集（见 startSender 里的说明）。
    // 每秒重试直到采集真正起来（stage 到 100）。
    // 不靠任何“已启动”标志位：那个标志曾经在首次失败后
    // 把后续重试全部挡掉，采集状态永远 0。
    if (state.running && !this.captureStarted) {
      let capOk = false;
      let capDetail = '';
      try {
        capOk = libCapture.hbCaptureStart();
        capDetail = `ret=${capOk}`;
      } catch (e) {
        capDetail = `throw=${e.message}`;
      }
      DiagnosticsLog.add(`capture start ${capDetail}`);
      if (capOk) {
        this.captureStarted = true;
      }
    }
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
    // 必须重置：否则下次开始发送时 pollSender 看到
    // captureStarted 仍为 true，就不会再调 hbCaptureStart。
    this.captureStarted = false;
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
    this.txError = '';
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
    this.diagText = `${diagnostics()}\npresence: ${this.presenceState}`;
  }

  private copyText(text: string, doneMessage: string): void {
    pasteboard
      .getSystemPasteboard()
      .setData(pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text))
      .then(() => this.getUIContext().getPromptAction().showToast({ message: doneMessage }))
      .catch(() => this.getUIContext().getPromptAction().showToast({ message: doneMessage }));
  }

  private roleTitle(): string {
    // 直接用 table() 而不经 `this.s` getter：
    // ArkTS 将 struct 的 getter 编译成属性访问，在 initialRender 阶段
    // `this.s` 可能尚未就绪而得到 undefined，进而崩溃。
    const t = table(this.locale ?? AppLocale.Zh);
    if (this.role === 'receiver') {
      return t.roleReceive;
    }
    if (this.role === 'sender') {
      return t.roleCapture;
    }
    return t.settings;
  }

  // ---- UI ----------------------------------------------------------------

  build() {
    // ForEach 的 key 跟着 themeRev 变：主题一改，旧子树被销毁、新子树重建，
    // 所有子组件都会重新执行 build()，从而读到新的调色板。
    // 只改 @State 而不换 key 的话，@Component 子组件不会重跑 build()。
    Column() {
      ForEach(
        [this.themeRev],
        (rev: number) => {
          this.PageBody(rev);
        },
        (rev: number) => `theme-${rev}`,
      );
    }
    .width('100%')
    .height('100%')
    // 这层是窗口根，必须**自己上背景色并扩到安全区**。
    // 之前它是透明的：背景画在内层 PageBody 上，而内层只铺到
    // 安全区边界，安全区以下露出窗口默认白底。
    // 浅色下两边都是白的所以看不出，深色下就是一条刺眼的白条。
    .backgroundColor(Colors.background)
    // 上下都要延伸：只延底部的话，顶部状态栏会露出窗口白底。
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM]);
  }

  @Builder
  PageBody(rev: number) {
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
    // ArkUI 的 Column 默认把子元素**垂直居中**，不是顶部对齐。
    // 不写这一句，每个页的内容会整块往下沉。
    .justifyContent(FlexAlign.Start)
    .backgroundColor(Colors.background);
  }

  /**
   * 顶部标题栏：与 Flutter `_TitleBar` 同一份构图。
   *
   *   [黑底白波形 18×18]  HarmonicBus │ 页标题
   *
   * 之前是一个文字“♪”加两段黑字，与安卓对不上。
   * 不接参：ArkTS 的 @Builder 参数是传值，父组件的 @State 变化不会重建
   * 子构建器——切页后标题不跟着变就是这个原因。
   */
  @Builder
  TitleBar() {
    Row() {
      // 品牌块：直接用软件图标同源的图（黑底霓虹波浪）。
      //
      // 之前是黑底圆角方块 + 白色波形图标，与 logo.png 不是一回事；
      // 用户反馈“软件图标已经换了，软件内的还没换”。
      // logo 本身就是黑底，不需要再垫底色，只保留圆角裁剪。
      Image($rawfile('brand_mark.png'))
        .width(18)
        .height(18)
        .objectFit(ImageFit.Cover)
        .borderRadius(Dimens.radiusSm)
        .clip(true);

      Text('HarmonicBus')
        .fontSize(12.5)
        .fontWeight(Weights.regular)
        .fontColor(Colors.foregroundSubtle)
        .margin({ left: Gap.sm });

      // 竖分隔线：1×14，把品牌和页标题分开。
      Row()
        .width(1)
        .height(14)
        .backgroundColor(Colors.border)
        .margin({ left: Gap.md, right: Gap.md });

      Text(this.roleTitle())
        .fontSize(14)
        .fontWeight(Weights.strong)
        .fontColor(Colors.foreground)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1);
    }
    .width('100%')
    .height(ControlSpec.titleBarHeight)
    .padding({ left: Dimens.md, right: Dimens.md })
    .backgroundColor(Colors.header)
    .border({ width: { bottom: 1 }, color: Colors.border });
  }

  /**
   * 底部导航（手机形态）：与 Flutter `_BottomNav` 同一份几何。
   *
   * 图标在上、文字在下，选中项是**淡灰圆角块**（`Colors.selected` = #0D0D0D0D）。
   * 之前用的是 `Colors.accent`（#EBF4FF 浅蓝），而且没有图标——
   * 这两点是与安卓观感差异最大的地方。
   */
  @Builder
  BottomNav() {
    Row() {
      this.NavItem(this.S().roleCapture, 'sender', 0, this.txConnected);
      this.NavItem(this.S().roleReceive, 'receiver', 1, this.rxRunning);
      this.NavItem(this.S().settings, 'settings', 2, false);
    }
    .width('100%')
    .height(ControlSpec.bottomNavHeight)
    .backgroundColor(Colors.header)
    .border({ width: { top: 1 }, color: Colors.border });
  }

  /**
   * 导航项。`iconIdx`：0 = 波形（采集端）、1 = 扬声器（接收端）、2 = 齿轮（设置）。
   * `showDot`：运行状态绿点，叠在图标右上角（与 Flutter `_Dot` 一致）。
   */
  @Builder
  NavItem(label: string, target: Role, iconIdx: number, showDot: boolean) {
    Column() {
      Stack({ alignContent: Alignment.TopEnd }) {
        if (iconIdx === 0) {
          Image($rawfile('ic_graphic_eq.svg'))
            .width(NavSpec.iconSizeMobile)
            .height(NavSpec.iconSizeMobile)
            .fillColor(this.role === target ? Colors.foreground : Colors.foregroundSubtle)
            .objectFit(ImageFit.Contain);
        } else if (iconIdx === 1) {
          Image($rawfile('ic_speaker.svg'))
            .width(NavSpec.iconSizeMobile)
            .height(NavSpec.iconSizeMobile)
            .fillColor(this.role === target ? Colors.foreground : Colors.foregroundSubtle)
            .objectFit(ImageFit.Contain);
        } else {
          Image($rawfile('ic_settings.svg'))
            .width(NavSpec.iconSizeMobile)
            .height(NavSpec.iconSizeMobile)
            .fillColor(this.role === target ? Colors.foreground : Colors.foregroundSubtle)
            .objectFit(ImageFit.Contain);
        }
        if (showDot) {
          Circle({ width: 6, height: 6 })
            .fill(Colors.ok)
            .margin({ top: -2, right: -4 });
        }
      }
      .alignContent(Alignment.TopEnd);

      Text(label)
        .fontSize(NavSpec.labelFontMobile)
        .fontWeight(this.role === target ? Weights.strong : Weights.regular)
        .fontColor(this.role === target ? Colors.foreground : Colors.foregroundSubtle)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .margin({ top: 2 });
    }
    .layoutWeight(1)
    .height(ControlSpec.bottomNavHeight - 2 * Dimens.xs)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(this.role === target ? Colors.selected : Color.Transparent)
    .borderRadius(NavSpec.radius)
    .margin({
      left: Dimens.xs,
      right: Dimens.xs,
      top: Dimens.xs,
      bottom: Dimens.xs,
    })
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
        HbCard({ title: this.S().receiverDevicesTitle }) {
          Column({ space: Gap.sm }) {
            Row({ space: Gap.sm }) {
              Text(this.S().receiverAcceptAll)
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtlest);
              Blank();
              Toggle({ type: ToggleType.Switch, isOn: this.rxAcceptAll })
                .onChange((isOn: boolean) => this.setAcceptAll(isOn));
            }
            .width('100%');

            if (this.rxSenders.length === 0) {
              Text(this.S().receiverNoSenders)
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
                      `${sender.host} · ${this.S().deviceMaybeOffline}` : sender.host)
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

        // 状态卡：徽章与按钮同行，下面是只读运行事实。
        // 版式对齐 Flutter 的 _ReceiverHeader：按钮不再占整行宽。
        HbCard() {
          Column({ space: Gap.sm }) {
            Row({ space: Gap.sm }) {
              HbBadge({
                label: this.rxRunning ? this.S().statusRunning : this.S().statusStopped,
                tone: this.rxRunning ? Tone.Ok : Tone.Neutral,
              });
              Blank();
              HbButton({
                isEnabled: true,
                label: this.rxRunning ? this.S().stopReceiver : this.S().startReceiver,
                // Flutter 用的是 FilledButton.icon，运行中也是黑底白字的“停止”，
                // 不是次按钮。之前这里写 primary: !running，跑起来按钮就变白了。
                primary: true,
                running: this.rxRunning,
                compact: true,
                onTap: () => {
                  if (this.rxRunning) {
                    this.stopReceiver();
                  } else {
                    this.startReceiver();
                  }
                },
              });
            }
            .width('100%');

            Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.Start }) {
              Text(fmt(this.S().bufferTargetFmt, 'ms', this.rxTargetMs.toFixed(0)))
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtle)
                .margin({ right: Gap.md });
              Text(
                `${this.S().group}: ${this.groupName.length > 0 ? this.groupName : this.S().defaultGroup}` +
                  (this.groupPassword.length > 0 ? ' · 🔒' : ''),
              )
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtle)
                .margin({ right: Gap.md });
              if (this.rxRunning) {
                Text(`${this.S().gapLabel} max ${this.rxMaxGap.toFixed(0)} / avg ${this.rxAvgGap.toFixed(1)} ms`)
                  .fontSize(TextSize.bodySmall)
                  .fontColor(Colors.foregroundSubtle);
              }
            }
            .width('100%');
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start);
        }

        // 运行设置：分组标题在卡片外，一项一行，右侧控件对齐。
        // 与 Flutter 的 HbSettingsGroup + HbSettingsRow 同一份版式。
        HbSettingsGroup({
          title: this.S().runtimeSettings,
          description: this.rxRunning
            ? fmt(this.S().jitterLockedHintFmt, 'ms', this.rxTargetMs.toFixed(0))
            : this.S().presetHint,
        }) {
          Column() {
            HbSettingsRow({
              title: this.S().jitterTier,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbSegmented({
                options: [
                  // 自适应档把引擎当前选中的毫秒直接标出来；
                  // 否则用户看不出“自动”到底选了多少。
                  this.S().autoTier,
                  this.S().wired,
                  this.S().wifi,
                  this.S().stable,
                ],
                // 上下两行：上行档位名、下行延迟值。四档并排时单行串放不下
                // （窄屏会被压成「有线 ·…」），拆行后每档只要容纳最宽的一个词。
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
                  this.jitterMs = next;
                  Prefs.set('jitterMs', `${next}`);
                },
              });
            }

            HbSettingsRow({
              title: this.S().groupNameLabel,
              controlWidth: SettingsSpec.controlWidthWide,
            }) {
              HbField({
                hint: this.S().groupNameHint,
                text: this.groupName,
                isEnabled: !this.rxRunning,
                onText: (value: string) => {
                  this.groupName = value.trim();
                  Prefs.set('groupName', this.groupName);
                },
              });
            }

            HbSettingsRow({
              title: this.S().groupPassword,
              controlWidth: SettingsSpec.controlWidthWide,
            }) {
              HbField({
                hint: this.S().groupPasswordHint,
                text: this.groupPassword,
                password: true,
                isEnabled: !this.rxRunning,
                onText: (value: string) => {
                  this.groupPassword = value;
                  Prefs.set('groupPassword', value);
                },
              });
            }

            // 播放设备行：只留标题。
            // “由系统屏幕采集决定”那句说明用户不要了，两端都删。
            HbSettingsRow({
              title: this.S().outputDevice,
              controlWidth: SettingsSpec.controlWidthWide,
            }) {
              Text('')
                .fontSize(TextSize.bodySmall);
            }
          }
          .width('100%');
        }

        if (this.rxSources.length === 0) {
          HbCard() {
            Text(this.rxRunning ? this.S().waitingSources : this.S().idleNoReceiverHint)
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
                  Text(`${this.S().rtt} ${source.rttMs.toFixed(0)} ms`)
                    .fontSize(TextSize.bodySmall)
                    .fontColor(Colors.foregroundSubtle);
                  Text(`${this.S().loss} ${source.lossPct.toFixed(2)}%`)
                    .fontSize(TextSize.bodySmall)
                    .fontColor(Colors.foregroundSubtle);
                  Text(`${this.S().buffer} ${source.bufferedMs.toFixed(0)} ms`)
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
                  `${this.S().chartWindow} · ${this.S().gapLabel} max ${this.rxMaxGap.toFixed(0)} / avg ${this.rxAvgGap.toFixed(1)} ms`,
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
      .alignItems(HorizontalAlign.Start)
      // 内层列只有内容高时，Scroll 会把它**整体居中**；
      // 内容越少、顶部空白越大就是这个原因。
      // 给一个 minHeight 100% 让它至少撑满视口，
      // 配合 justifyContent(Start) 才能真正钉在顶部。
      .constraintSize({ minHeight: '100%' })
      .justifyContent(FlexAlign.Start);
    }
    .layoutWeight(1)
    .scrollBar(BarState.Auto);

  }

  @Builder
  SenderView() {
    Scroll() {
      Column({ space: Gap.md }) {
        // 状态行：徽章 + 按钮，**不套卡片**。
        // Flutter 那边就是一个裸 Row（徽章 + Spacer + FilledButton），
        // 外层加卡片只会在上方多出一圈边框与内距。
        Row({ space: Gap.sm }) {
          // 四态与 Flutter 的 linkStateLabel / _linkTone 一一对应：
          // idle→neutral、connecting→info、reconnecting→warn、connected→ok。
          // 之前只映射三态，「重连中」会退化成「连接中」。
          HbBadge({
            label: this.linkName() === 'connected'
              ? this.S().linkConnected
              : this.linkName() === 'reconnecting'
                ? this.S().linkReconnecting
                : this.linkName() === 'connecting'
                  ? this.S().linkConnecting
                  : this.S().linkIdle,
            tone: this.linkName() === 'connected'
              ? Tone.Ok
              : this.linkName() === 'reconnecting'
                ? Tone.Warn
                : this.linkName() === 'connecting' ? Tone.Info : Tone.Neutral,
          });
          Blank();
          HbButton({
            isEnabled: true,
            label: this.txRunning ? this.S().stopSending : this.S().startSending,
            primary: true,
            running: this.txRunning,
            compact: true,
            onTap: () => {
              if (this.txRunning) {
                this.stopSender();
              } else {
                this.startSender();
              }
            },
          });
        }
        .width('100%');

        // 与 Flutter 一致：只在「运行中且未连上」时显示连接问题；
        // 停止后残留的旧错误不再挂横幅。
        if (this.txRunning && !this.txConnected && this.txError.length > 0) {
          HbNotice({
            message: `${this.S().connectionIssue}: ${this.txError}`,
            tone: Tone.Bad,
          });
        }

        // 设备：与 Flutter 的 deviceSection 一致（之前洿蒙端缺了这个分组）。
        HbSettingsGroup({ title: this.S().deviceSection }) {
          Column() {
            HbSettingsRow({
              title: this.S().deviceName,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbField({
                hint: this.S().deviceNameHint,
                text: this.deviceName,
                isEnabled: !this.txRunning,
                onText: (value: string) => {
                  this.deviceName = value.trim();
                  Prefs.set('deviceName', this.deviceName);
                },
              });
            }
            // 采集设备行已移除：HarmonyOS 的系统声音采集由平台决定，没有可选项，
            // 只留一个空标题行对用户没有信息量（2026-11-07 用户要求去掉）。
          }
          .width('100%');
        }

        // 群组：只有同群组的接收端可见/可入会；运行中禁用。
        // 分组说明文案已去掉（用户要求 2026-11-07）：标题下直接是输入行。
        HbSettingsGroup({
          title: this.S().group,
        }) {
          Column() {
            HbSettingsRow({
              title: this.S().groupNameLabel,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbField({
                hint: this.S().groupNameHint,
                text: this.groupName,
                isEnabled: !this.txRunning,
                onText: (value: string) => {
                  this.groupName = value.trim();
                  Prefs.set('groupName', this.groupName);
                  this.startDiscovery();
                },
              });
            }
            HbSettingsRow({
              title: this.S().groupPassword,
              controlWidth: SettingsSpec.controlWidthWide,
            }) {
              HbField({
                hint: this.S().groupPasswordHint,
                text: this.groupPassword,
                password: true,
                isEnabled: !this.txRunning,
                onText: (value: string) => {
                  this.groupPassword = value;
                  Prefs.set('groupPassword', value);
                },
              });
            }
          }
          .width('100%');
        }

        // 目标主机：标题在**卡片外**（与 Flutter 一致，ZCode 分组标题从不在卡内），
        // 右上角是「重新搜索」——对应安卓端标题右侧的刷新按钮。
        Row({ space: Gap.sm }) {
          Text(this.S().targetHost)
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
              // startDiscovery 内部会先 stopDiscovery，无需手动停。
              this.startDiscovery();
            });
        }
        .width('100%')
        .alignItems(VerticalAlign.Center);

        HbCard() {
          Column({ space: Gap.sm }) {
            if (this.hosts.length === 0) {
              // 与 Flutter 一致：14x14 的转圈图标 + 8px 间距 + 文案。
              Row({ space: Gap.sm }) {
                LoadingProgress()
                  .width(14)
                  .height(14)
                  .color(Colors.foregroundSubtle);
                Text(this.S().discoverySearching)
                  .fontSize(TextSize.bodySmall)
                  .fontColor(Colors.foregroundSubtlest)
                  .layoutWeight(1);
              }
              .width('100%');
            }
            ForEach(
              this.hosts,
              (host: DiscoveredReceiver) => {
                Row({ space: Gap.sm }) {
                  // 单选圆点：与「手动输入」那一行同一个画法（两个同心圆，
                  // 因为 ArkUI 的 Circle 对半透明描边会裁成半月）。
                  // Flutter 侧是 Material 的 radio 图标（14px），这里对齐同一观感。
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
                      .fontSize(TextSize.bodyMedium)
                      .fontColor(host.stale ? Colors.foregroundSubtle : Colors.foreground);
                    Text(host.stale
                      ? `${host.address} · ${this.S().deviceMaybeOffline}`
                      : host.address)
                      .fontSize(TextSize.bodySmall)
                      .fontColor(Colors.foregroundSubtlest);
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start);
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
            // 「手动输入」选项 + IP 输入框同行（用户要求）。
            //
            // 原来是一个带 label 的 HbField：label 会把文字嵌进输入框
            // 上沿的描边缺口里，且占一整行。现在不传 label，
            // 左侧另放一个单选样式的文案，两者并排。
            Row({ space: Gap.sm }) {
              Row({ space: Gap.sm }) {
                // 单选圆点：选中时实心，未选时空心描边。
                //
                // 不能用 Circle + border：ArkUI 的 Circle 对半透明 fill
                // 的描边渲染会裁成半个黑圈（实测就是一个切掉一半的黑块）。
                // 用两个同心圆叠加代替：外圈填描边色，内圈填背景色。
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
                Text(this.S().hostManual)
                  .fontSize(TextSize.bodyMedium)
                  .fontColor(Colors.foreground);
              }
              .onClick(() => {
                if (this.txRunning) {
                  return;
                }
                this.selectedAddress = '';
              });

              HbField({
                hint: this.S().hostManualHint,
                text: this.manualHost,
                isEnabled: !this.txRunning,
                onText: (value: string) => {
                  this.manualHost = value;
                  this.selectedAddress = '';
                  Prefs.set('manualHost', value);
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

        // 指标卡常显（与 Flutter 端一致）：未发送时用「—」占位，避免用户
        // 以为鸿蒙端没有 RTT / 已发包 / 电平这几项（之前整块卡被
        // `if (txRunning)` 包住，空闲时完全看不到）。
        //
        // 三列各 layoutWeight(1) 等分整行 —— 对应 Flutter 的 `_StatTile` 用
        // Expanded 三列均分。之前前两列按内容宽度、只有第三列伸展，宽屏上
        // 三列挤在左侧、间距明显偏小。
        HbCard() {
          Column({ space: Gap.sm }) {
            Row() {
              Column({ space: 2 }) {
                Text(this.S().rtt)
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
                Text(this.S().packetsSent)
                  .fontSize(TextSize.labelSmall)
                  .fontColor(Colors.foregroundSubtlest);
                Text(this.txRunning ? `${this.txSent}` : '—')
                  .fontSize(TextSize.displaySmall)
                  .fontWeight(FontWeight.Bold)
                  .fontColor(Colors.foreground);
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start);
              // 第三列是电平：标签 + 进度条（与 Flutter 的 _StatTile +
              // LevelBar 同构）。之前条是单独一行通栏画的，看起来像
              // "三个字段下面只有一根条"，也没有标签。
              Column({ space: 2 }) {
                Text(this.S().level)
                  .fontSize(TextSize.labelSmall)
                  .fontColor(Colors.foregroundSubtlest);
                Row() {
                  this.LevelBarView(this.txRunning ? this.txMeter.current : 0, this.txMeter.colour);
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

        // 指标口径说明（与 Flutter 的 senderFootnote 同一句、同一位置）。
        Text(this.S().senderFootnote)
          .fontSize(TextSize.bodySmall)
          .fontColor(Colors.foregroundSubtle)
          .width('100%');
      }
      .width('100%')
      .padding(Dimens.lg)
      .alignItems(HorizontalAlign.Start)
      // 内层列只有内容高时，Scroll 会把它**整体居中**；
      // 内容越少、顶部空白越大就是这个原因。
      // 给一个 minHeight 100% 让它至少撑满视口，
      // 配合 justifyContent(Start) 才能真正钉在顶部。
      .constraintSize({ minHeight: '100%' })
      .justifyContent(FlexAlign.Start);
    }
    .layoutWeight(1)
    .scrollBar(BarState.Auto);

  }


  @Builder
  SettingsView() {
    Scroll() {
      Column({ space: Gap.md }) {
        // 界面设置：分组标题在卡片外，一项一行。
        // 之前是一个卡片只放一个全宽输入框，
        // 与 Flutter 的 HbSettingsGroup + HbSettingsRow 完全不一样。
        HbSettingsGroup({
          title: this.S().interfaceGroup,
          description: this.S().interfaceGroupDesc,
        }) {
          Column() {
            HbSettingsRow({
              title: this.S().language,
              description: this.S().languageDesc,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbSegmented({
                options: [LocaleStore.label(AppLocale.Zh), LocaleStore.label(AppLocale.En)],
                selected: this.locale === AppLocale.Zh ? 0 : 1,
                onSelect: (index: number) => {
                  this.setLocale(index === 0 ? AppLocale.Zh : AppLocale.En);
                },
              });
            }
            // 外观：跟随系统 / 浅色 / 深色。与 Flutter 的 AppThemeMode 三档一致。
            HbSettingsRow({
              title: this.S().theme,
              description: this.S().themeDesc,
              controlWidth: SettingsSpec.controlWidthWide,
            }) {
              HbSegmented({
                options: [
                  this.S().themeSystem,
                  this.S().themeLight,
                  this.S().themeDark,
                ],
                selected: themeMode() === AppThemeMode.System
                  ? 0
                  : themeMode() === AppThemeMode.Light
                    ? 1
                    : 2,
                onSelect: (index: number) => {
                  const next = index === 0
                    ? AppThemeMode.System
                    : index === 1
                      ? AppThemeMode.Light
                      : AppThemeMode.Dark;
                  setThemeMode(next, () => {
                    this.themeRev = this.themeRev + 1;
                  });
                },
              });
            }
          }
          .width('100%');
        }

        // 通用：设备名 + 开机自启。
        HbSettingsGroup({
          title: this.S().generalGroup,
          description: this.S().generalGroupDesc,
        }) {
          Column() {
            HbSettingsRow({
              title: this.S().deviceName,
              description: this.S().deviceNameDesc,
              controlWidth: SettingsSpec.controlWidthWide,
              isFirst: true,
            }) {
              HbField({
                hint: this.S().deviceNameHint,
                text: this.deviceName,
                onText: (value: string) => {
                  this.deviceName = value;
                  Prefs.set('deviceName', value);
                },
              });
            }
            HbSettingsRow({
              title: this.S().autoStart,
              description: this.S().autoStartHint,
              controlWidth: SettingsSpec.controlWidthWide,
            }) {
              // 尚未实现：与 Flutter 一致显示为禁用开关。
              Toggle({ type: ToggleType.Switch, isOn: false })
                .enabled(false);
            }
          }
          .width('100%');
        }

        HbCard({ title: this.S().diagnostics }) {
          Column({ space: Gap.sm }) {
            Row({ space: Gap.sm }) {
              Text(this.S().diagnosticsRefresh)
                .fontSize(TextSize.labelSmall)
                .fontColor(Colors.foreground)
                .padding({ left: Dimens.sm, right: Dimens.sm, top: 2, bottom: 2 })
                .backgroundColor(Colors.surface)
                .borderRadius(Dimens.radiusSm)
                .onClick(() => this.refreshDiagnostics());
              Text(this.S().diagnosticsCopy)
                .fontSize(TextSize.labelSmall)
                .fontColor(Colors.foreground)
                .padding({ left: Dimens.sm, right: Dimens.sm, top: 2, bottom: 2 })
                .backgroundColor(Colors.surface)
                .borderRadius(Dimens.radiusSm)
                .onClick(() => this.copyText(this.diagText, this.S().diagnosticsCopied));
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

        Text(this.S().autoSaveHint)
          .fontSize(TextSize.labelSmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%');
        Text(this.S().versionFooter)
          .fontSize(TextSize.labelSmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%');
      }
      .width('100%')
      .padding(Dimens.lg)
      .alignItems(HorizontalAlign.Start)
      // 内层列只有内容高时，Scroll 会把它**整体居中**；
      // 内容越少、顶部空白越大就是这个原因。
      // 给一个 minHeight 100% 让它至少撑满视口，
      // 配合 justifyContent(Start) 才能真正钉在顶部。
      .constraintSize({ minHeight: '100%' })
      .justifyContent(FlexAlign.Start);
    }
    .layoutWeight(1)
    .scrollBar(BarState.Auto);

  }
}

