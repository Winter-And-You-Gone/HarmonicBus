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
  WantedReceiver,
  linkScore,
  presenceStart,
  presenceStop,
  presenceWanted,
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
import { audio } from '@kit.AudioKit';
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
  HbSelect,
  HbSettingsGroup,
  HbSettingsRow,
  HbSwitch,
  LevelMeter,
  MetricHistory,
  MetricSample,
  meterColour,
  Tone,
  withAlpha,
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

/**
 * 采集授权被用户拒绝后的提示（待门禁同步：生成文案表暂无对应键，
 * 先用中文常量；上生成机制时迁到 ui-contract/strings.*.json）。
 */
const CAPTURE_DENIED_HINT =
  '系统未授权采集本机播放声音：请重新开始发送，并在系统弹窗中允许，否则接收端收不到声音';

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
  /**
   * 链路质量分（0–100，多源取最低分）。-1 = 尚无数据（显示「链路 —」）。
   * 与 Flutter 的 receiver 页顶部徽章同一口径：hb_bridge::api::quality。
   */
  @State rxLinkScore: number = -1;
  /** 默认输出是蓝牙（延迟横幅）。检测失败恒为 false（与 Flutter 一致）。 */
  @State rxBluetoothWarn: boolean = false;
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
  /** 发现启动失败：列表卡顶部显示「自动发现不可用」+ 重试（与 Flutter 同）。 */
  @State discoveryError: boolean = false;
  /** 采集端连续静音秒数（快照 1 Hz）：≥5 才提示，避免暂停播放就弹警告。 */
  @State txSilentTicks: number = 0;
  /** 系统内录授权被用户拒绝（stage 40）：不可重试，提示后不再每秒弹授权框。 */
  @State captureDenied: boolean = false;
  /** 采集是否已启动（防止 pollSender 重复调 hbCaptureStart）。 */
  private captureStarted: boolean = false;
  /** 诊断：pollSender 跑了多少次、其中多少次 running=true。 */
  /** hbCaptureStart 最后一次的返回/异常文本。 */
  @State captureError: number = 0;
  private tx: SenderSession | null = null;
  private txMeter: LevelMeter = new LevelMeter();
  private discovery: DiscoverySession | null = null;
  /** 用户明确选了「手动输入」（含在输入框打字）：邀请不再自动连接（尊重手填）。 */
  private manualSelected: boolean = false;
  /** 邀请自动连接已用过的目标（对齐 Flutter 的 _autoConnectedTo：同目标不重复）。 */
  private autoConnectedTo: string = '';

  // Timers
  private rxTimer: number = -1;
  private txTimer: number = -1;
  private discoveryTimer: number = -1;
  private captureTimer: number = -1;
  private logTimer: number = -1;
  /** setRole 推到下一帧的 setTimeout 句柄：离开页面必须清掉（竞态防护）。 */
  private roleTimer: number = -1;
  /** 页面已销毁：迟到的 roleTimer 不允许再启任何会话/定时器。 */
  private destroyed: boolean = false;

  // Diagnostics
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
    // 设置页不是角色：Flutter 侧不把 settings 写进 lastRole，这里也不恢复它
    // （setRole 虽然持久化，但启动时映射回接收端）。
    const saved = Prefs.get('role', 'receiver');
    this.role = saved === 'sender' ? 'sender' : 'receiver';
    this.refreshBluetoothWarn();
    if (this.role === 'sender') {
      this.startDiscovery();
      presenceStart(
        this.deviceName.length > 0 ? this.deviceName : 'HarmonyOS',
        this.groupName,
      );
      // 采集页的 1 Hz 节奏：发送会话在 → 拉快照；不在 → 轮询邀请。
      this.ensureTxTimer();
    }
    // 接收端**不再自动开始**（2026-11-04 用户反馈）。
    //
    // 之前是常开设计：一打开应用就默默占住 UDP 46001 开始收音频。
    // 问题在于：用户没点过任何东西就被占端口，且与采集端不对称
    // （采集端从不自动推流）。现在两边都需要点一下。
  }

  aboutToDisappear(): void {
    // 先置销毁标记并清掉 setRole 推下一帧的定时器：迟到的副作用
    // 不允许再启任何会话（否则离开页面后还会静默开发现/信标）。
    this.destroyed = true;
    if (this.roleTimer >= 0) {
      clearTimeout(this.roleTimer);
      this.roleTimer = -1;
    }
    presenceStop();
    this.stopReceiver();
    this.stopTxTimer();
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
    // 设置页不是角色：与 Flutter 一致，不写 lastRole（重启后仍回到上次角色）。
    if (next !== 'settings') {
      Prefs.set('role', next);
    }
    // 这些都是**同步** NAPI 调用，拿在点击处理里跑会把页面
    // 切换拖到几秒以后（实测 5.0 s）。丢到下一帧再做：
    // 用户先看到页面切过去，背后的连接建立不再阻塞交互。
    // 句柄必须存下来：连点导航只保留最后一次，离开页面时也要清掉，
    // 否则迟到的回调会在销毁后的页面上启会话。
    if (this.roleTimer >= 0) {
      clearTimeout(this.roleTimer);
    }
    this.roleTimer = setTimeout(() => {
      this.roleTimer = -1;
      this.applyRoleSideEffects(next);
    }, 0);
  }

  /** 切页后的副作用（启停发现 / 接收 / 诊断刷新）。
   *
   * 单独抽出来是为了能用 setTimeout 推到下一帧：这些调用都是同步
   * NAPI，直接写在 onClick 里会让页面切换看上去卡了好几秒。
   */
  private applyRoleSideEffects(next: Role): void {
    // aboutToDisappear 之后才触发的定时器：页面已销毁，什么都不能再启。
    if (this.destroyed) {
      return;
    }
    if (next === 'sender') {
      this.startDiscovery();
      this.ensureTxTimer();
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
      this.stopTxTimer();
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
      this.rxLinkScore = -1;
      // 每次启停都复查一次默认输出（设备可能在两次会话之间切换）。
      this.refreshBluetoothWarn();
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
    // 接收端每秒指标落盘（与 Flutter 同口径）：RTT / 抖动 / 水位 / 目标 /
    // 欠载 / 漂移 / 电平。诊断卡片已移除，这里是唯一的现场数据来源；
    // AppLogs 等价的按天文件只保留 24 小时。
    for (const source of state.sources) {
      DiagnosticsLog.add(
        `rx src=${source.streamId} "${source.name}" ` +
          `rtt=${source.rttMs.toFixed(1)} jitter=${source.jitterMs.toFixed(1)} ` +
          `buf=${source.bufferedMs.toFixed(1)} target=${source.targetMs.toFixed(0)} ` +
          `loss=${source.lossPct.toFixed(2)} muted=${source.muted} ` +
          `under=${source.underruns} over=${source.overruns} ` +
          `drift=${source.driftPpm.toFixed(0)} lvl=${source.levelDbfs.toFixed(1)} ` +
          `gapMax=${state.maxArrivalGapMs.toFixed(0)} gapAvg=${state.avgArrivalGapMs.toFixed(1)} ` +
          `ingress=${state.maxIngressMs.toFixed(1)}`,
      );
    }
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

    // 链路质量分：多源取**最低分**（最弱的一路决定体验），空源回退 -1。
    // 与 Flutter 的 _worstLinkScore 同一口径。
    let worst = -1;
    for (const source of state.sources) {
      const score = linkScore(source.rttMs, source.jitterMs, source.lossPct);
      if (worst < 0 || score < worst) {
        worst = score;
      }
    }
    this.rxLinkScore = worst;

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
    this.rxLinkScore = -1;
    // 回环守卫的数据源必须一起清：旧会话的源 IP 残留会错误拦截
    // 下一次向同一台设备的手动发送。
    this.rxSourceHosts = [];
    this.refreshBluetoothWarn();
    this.rxMeters.clear();
    this.rxHistory.clear();
    this.rxCharts.clear();
  }

  // ---- Sender ------------------------------------------------------------

  private startDiscovery(): void {
    this.stopDiscovery();
    try {
      this.discovery = DiscoverySession.start(this.groupName);
      this.discoveryError = false;
      this.discoveryTimer = setInterval(() => {
        if (this.discovery !== null) {
          this.hosts = this.discovery.snapshot();
        }
      }, 500);
    } catch (error) {
      this.hosts = [];
      // 与 Flutter 一致：发现失败不是静默空列表，而是给出可操作的原因。
      this.discoveryError = true;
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

  /** 采集页 1 Hz 节奏（进页启动、离页停止）：会话在 → 拉快照，空闲 → 轮询邀请。 */
  private ensureTxTimer(): void {
    if (this.txTimer < 0) {
      this.txTimer = setInterval(() => this.pollSender(), 1000);
    }
  }

  private stopTxTimer(): void {
    if (this.txTimer >= 0) {
      clearInterval(this.txTimer);
      this.txTimer = -1;
    }
  }

  private startSender(): void {
    const peer = this.selectedAddress.length > 0 ? this.selectedAddress : this.manualHost;
    this.startSenderTo(peer);
  }

  /** 向指定地址开始发送（手动选择与邀请自动连接共用同一条路，守卫一致）。 */
  private startSenderTo(peer: string): void {
    // 空目标的情形按钮已是禁用态（isEnabled 与 Flutter 的 canPress 同判据），
    // 这里兜底直接返回，不再弹 toast——hostManual 是选项文案，不是错误。
    if (peer.length === 0) {
      return;
    }
    // 回环强制拦截（与 Android/Windows 一致）：本机正在收该 IP 的音频时，
    // 向它推流会形成正反馈哮叫。这是安全限制，不能手动绕过。
    // 自动路径也走这里（对齐 Flutter：拦截统一做在 _startSendingTo）。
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
      // 节奏定时器由进页的 ensureTxTimer 维护，这里只补挂不重建：
      // 之前在这里直接 setInterval 覆盖句柄，离开页面的清理路径对不上。
      this.ensureTxTimer();

      // 采集不能在这里启动：`hbCaptureStart()` 内部会先检查
      // `hb_ohos_sender_active()`，而它要求 Rust 侧 `running` 已经为 true。
      // `SenderSession.start()` 刚返回时 TCP 握手可能还没完成，
      // 立即调会抛 "no active sender session"，采集永远不启动、
      // 采集状态永远 0。改成由 pollSender 在看到 running 后补启动。
      this.captureStarted = false;
      this.captureDenied = false;
      this.captureTimer = setInterval(() => this.pollCapture(), 1000);
      this.startLogTimer();
      DiagnosticsLog.add(
        `sender start peer=${peer} group=${this.groupName.length > 0 ? this.groupName : '(default)'}`,
      );
    } catch (error) {
      this.txError = this.S().errStartFailedFmt.replace('{detail}', error.message);
      this.getUIContext().getPromptAction().showToast({ message: this.txError });
      // 对齐 Flutter _startSendingTo 的失败路径：清掉自动连接记录，
      // 让接收端下一次邀请还能重试（手动失败也不锁死自动路径）。
      this.autoConnectedTo = '';
      DiagnosticsLog.add(`sender start failed: ${error.message}`);
    }
  }

  private pollSender(): void {
    if (this.tx === null) {
      // 空闲：看有没有接收端邀请本机（不另开定时器，挂在页面 1 Hz 节奏上）。
      this.pollWanted();
      return;
    }
    const state: SenderState = this.tx.snapshot();
    this.txRunning = state.running;
    // 等 Rust 侧真正 running 后再启动采集（见 startSenderTo 里的说明）。
    // 可重试失败（握手未完成、feed 未就绪等）每秒重试直到 stage 到 100；
    // 用户拒绝授权（stage 40）是不可重试失败——继续重试等于每秒弹一次
    // 授权框，标记已启动并提示用户重开发送。
    if (state.running && !this.captureStarted) {
      if (this.captureStage() === 40) {
        this.captureStarted = true;
        this.captureDenied = true;
        DiagnosticsLog.add('capture start denied by user (stage 40): stop retrying');
      } else {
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
    }
    this.txConnected = state.connected;
    this.txRtt = state.rttMs;
    this.txSent = state.sentPackets;
    this.txMeter.update(state.levelDbfs);
    // 连续静音计数（与 Flutter 同口径）：≤-90 dBFS 连续 5 秒才提示，
    // 用户只是暂停播放不该弹警告。
    if (state.running && state.levelDbfs <= -90) {
      this.txSilentTicks = this.txSilentTicks + 1;
    } else {
      this.txSilentTicks = 0;
    }
    if (state.lastError !== null) {
      // 协议 §1：not-selected 是线上一等 token，发送端要精确匹配后显示
      // 可操作文案，不能把调试 token 原样挂在错误横幅里。
      const err = state.lastError;
      if (err.toLowerCase().includes('not-selected')) {
        this.txError = this.S().receiverNotSelected;
      } else {
        this.txError = err;
      }
    }
  }

  /** 采集初始化 stage（读不到 stats 按 0 处理：走可重试路径）。 */
  private captureStage(): number {
    try {
      const stats = JSON.parse(libCapture.hbCaptureStats()) as CaptureStats;
      return stats.stage;
    } catch (error) {
      return 0;
    }
  }

  /**
   * 邀请轮询（对齐 Flutter sender_page._pollWanted 的守卫语义）：
   * 接收端勾选本机后每 2 s 单播一次邀请；本机空闲时自动连过去。
   *
   * 守卫：正在发送不打架；用户明确选了「手动输入」尊重手填
   * （Flutter 的 _manualSelected）；同一目标只自动连一次——否则用户
   * 手动停止后，接收端仍在周期邀请会把会话立刻拉起来。
   */
  private pollWanted(): void {
    if (this.manualSelected || this.txRunning) {
      return;
    }
    let wanted: WantedReceiver[] = [];
    try {
      wanted = presenceWanted();
    } catch (error) {
      return;
    }
    if (wanted.length === 0) {
      return;
    }
    const last = wanted[wanted.length - 1];
    const target = `${last.ip}:${last.port}`;
    if (this.autoConnectedTo === target) {
      return;
    }
    this.autoConnectedTo = target;
    this.startSenderTo(target);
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
    // txTimer 不在这里清：它是**采集页**的节奏（空闲时还要轮询邀请），
    // 归 ensureTxTimer/stopTxTimer 管理（进页/离页与切页时）。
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
    this.txSilentTicks = 0;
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



  private roleTitle(): string {
    // 直接用 table() 而不经 `this.s` getter：
    // ArkTS 将 struct 的 getter 编译成属性访问，在 initialRender 阶段
    // `this.s` 可能尚未就绪而得到 undefined，进而崩溃。
    // 键与 Flutter 的 _titleFor 同源：senderTitle / mixerTitle（不是 role*）。
    const t = table(this.locale ?? AppLocale.Zh);
    if (this.role === 'receiver') {
      return t.mixerTitle;
    }
    if (this.role === 'sender') {
      return t.senderTitle;
    }
    return t.settings;
  }

  /**
   * 默认输出是否为蓝牙（延迟横幅）。与 Flutter 的 `defaultOutputIsBluetooth`
   * 同一语义：取当前渲染首选输出设备，蓝牙 A2DP 才提示。任何失败静默隐藏，
   * 绝不阻塞混音台。
   */
  private refreshBluetoothWarn(): void {
    try {
      const info: audio.AudioRendererInfo = {
        usage: audio.StreamUsage.STREAM_USAGE_MUSIC,
        rendererFlags: 0,
      };
      const devices =
        audio.getAudioManager().getRoutingManager()
          .getPreferredOutputDeviceForRendererInfoSync(info);
      const bluetooth = devices.some((device: audio.AudioDeviceDescriptor) =>
        device.deviceType === audio.DeviceType.BLUETOOTH_A2DP);
      if (this.rxBluetoothWarn !== bluetooth) {
        this.rxBluetoothWarn = bluetooth;
      }
    } catch (error) {
      // 拿不到路由信息就算了：顶多不提示，与 Flutter 的失败路径一致。
      if (this.rxBluetoothWarn) {
        this.rxBluetoothWarn = false;
      }
    }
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

  /**
   * 电平条：与 Flutter 的 LevelBar 同一几何——轨道色 track（不是 surface）、
   * 圆角 radiusXs(2)（不是全圆）、1px 峰值保持线（前景色 45%）。
   * 填充无 2% 下限：Flutter 是 fraction > 0.001 才画。
   */
  @Builder
  LevelBarView(fraction: number, colour: string, peak: number) {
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

  // ---- 文案格式（与 Flutter 的 util/format.dart 同一口径）------------------

  /** fmtMs：四舍五入到整数 + ` ms`。 */
  private fmtMsVal(ms: number): string {
    return `${Math.round(ms)} ms`;
  }

  /** fmtPct：一位小数 + 空格 + `%`（与 Flutter fmtPct 一致，不是 `0.53%`）。 */
  private fmtPctVal(pct: number): string {
    return `${pct.toFixed(1)} %`;
  }

  /** fmtDb：-60 显示为下限值，正数带 + 号。 */
  private dbLabel(db: number): string {
    const v = Math.max(-60, Math.min(12, db));
    if (v <= -60) {
      return '-60 dB';
    }
    const rounded = Math.round(v);
    return `${rounded > 0 ? '+' : ''}${rounded} dB`;
  }

  /** 历史里最近一个样本的值（图例「当前值」）。 */
  private lastSampleValue(streamId: number, pick: (s: MetricSample) => number): number {
    const history = this.rxHistory.get(streamId);
    return history === undefined ? 0 : history.lastValue(pick);
  }

  /** 图表纵轴上限：与 Flutter 同式 max(60, peak*1.15)，peak 取全量样本。 */
  private chartMaxY(streamId: number): number {
    const history = this.rxHistory.get(streamId);
    if (history === undefined) {
      return 60;
    }
    const peak = Math.max(history.maxOf((s: MetricSample) => s.rttMs),
      history.maxOf((s: MetricSample) => s.bufferedMs));
    return Math.max(60, peak * 1.15);
  }

  /** 图例圆点：6×6 r1 + 4 间距 + 标签（与 Flutter 的 _LegendDot 同构图）。 */
  @Builder
  LegendDot(colour: string, label: string) {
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

  /**
   * 折线图块：图例行（RTT/水位/间隔 + 当前值）+ `最近 5 分钟 · 0–X ms` +
   * 56 高画布；样本不足 2 个时整块退化为 40 高的占位文本（与 Flutter 的
   * MetricsChart 同一行为，含无背景圆角——Flutter 画在页面底色上）。
   */
  /** 历史样本数（无历史 = 0）。 */
  private historySize(streamId: number): number {
    const history = this.rxHistory.get(streamId);
    return history === undefined ? 0 : history.size;
  }

  /** 电平条峰值位置（0..1，无表 = 0）。 */
  private peakOf(streamId: number): number {
    const meter = this.rxMeters.get(streamId);
    return meter === undefined ? 0 : meter.peakMark;
  }

  @Builder
  ChartBlock(streamId: number, maxGapMs: number, avgGapMs: number) {
    if (this.historySize(streamId) >= 2) {
      Column({ space: 4 }) {
        Row({ space: Gap.md }) {
          this.LegendDot(Colors.chartRtt, this.S().rtt);
          Text(`${this.lastSampleValue(streamId, (s: MetricSample) => s.rttMs).toFixed(0)} ms`)
            .fontSize(TextSize.bodySmall);
          this.LegendDot(Colors.chartSecond, this.S().buffer);
          Text(`${this.lastSampleValue(streamId, (s: MetricSample) => s.bufferedMs).toFixed(0)} ms`)
            .fontSize(TextSize.bodySmall);
          this.LegendDot(Colors.foregroundSubtlest, this.S().gapLabel);
          Text(`${maxGapMs.toFixed(0)}/${avgGapMs.toFixed(1)} ms`)
            .fontSize(TextSize.bodySmall);
        }
        .width('100%')
        .alignItems(VerticalAlign.Center);

        Text(`${this.S().chartWindow} · 0–${this.chartMaxY(streamId).toFixed(0)} ms`)
          .fontSize(TextSize.bodySmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%');

        Canvas(this.chartFor(streamId).context())
          .width('100%')
          .height(ChartSpec.height)
          .onAreaChange((_old: Area, now: Area) => {
            const chart = this.chartFor(streamId);
            chart.resize(Number(now.width), Number(now.height));
            this.redrawChart(streamId, chart);
          })
          .onReady(() => {
            this.redrawChart(streamId, this.chartFor(streamId));
          });
      }
      .width('100%')
      .alignItems(HorizontalAlign.Start);
    } else {
      Row() {
        Text(this.S().chartWindow)
          .fontSize(TextSize.bodySmall)
          .fontColor(Colors.foregroundSubtlest);
      }
      .width('100%')
      .height(40)
      .justifyContent(FlexAlign.Center);
    }
  }

  @Builder
  ReceiverView() {
    Column() {
      // 蓝牙延迟横幅：全幅、钉在页面顶（Flutter 里它随内容滚走，这里固定；
      // ArkUI 自定义组件不能挂 .margin，塞进带 padding 的滚动列无法全幅出血）。
      // 检测失败静默隐藏，与 Flutter 一致。
      if (this.rxBluetoothWarn) {
        Row({ space: Gap.sm }) {
          Image($rawfile('ic_bluetooth.svg'))
            .width(16)
            .height(16)
            .fillColor(Colors.warn)
            .objectFit(ImageFit.Contain);
          Text(this.S().bluetoothWarning)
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
        // 设备列表（2026-11-01）：接收端常开，先把「谁可以发给我」摆出来。
        // 标题与「全部接收」开关同一行（与 Flutter 的 _DeviceListCard 一致）。
        HbCard() {
          Column({ space: Gap.sm }) {
            Row({ space: Gap.sm }) {
              Text(this.S().receiverDevicesTitle)
                .fontSize(TextSize.titleSmall)
                .fontWeight(FontWeight.Bold)
                .fontColor(Colors.foreground)
                .layoutWeight(1);
              Text(this.S().receiverAcceptAll)
                .fontSize(TextSize.bodySmall);
              HbSwitch({
                isOn: this.rxAcceptAll,
                isEnabled: true,
                onSwitch: (value: boolean) => this.setAcceptAll(value),
              });
            }
            .width('100%')
            .alignItems(VerticalAlign.Center);

            if (this.rxSenders.length === 0) {
              Text(this.S().receiverNoSenders)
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
                    .onChange(() => this.toggleSender(sender.name));
                  Column({ space: 2 }) {
                    Text(sender.name)
                      .fontSize(TextSize.titleSmall)
                      .fontColor(sender.stale ? Colors.foregroundSubtlest : Colors.foreground);
                    Text(sender.stale ?
                      `${sender.host} · ${this.S().deviceMaybeOffline}` : sender.host)
                      // 与 Flutter 同字号：labelSmall - 1 = 11。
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

        // 状态卡：徽章与按钮同行，下面是只读运行事实。
        // 版式对齐 Flutter 的 _ReceiverHeader：运行中追加链路质量分徽章
        // （≥80 好 / ≥60 中 / 其余差，多源取最低分），事实行带图标。
        HbCard() {
          Column({ space: Gap.sm }) {
            Row({ space: Gap.sm }) {
              HbBadge({
                label: this.rxRunning ? this.S().statusRunning : this.S().statusStopped,
                tone: this.rxRunning ? Tone.Ok : Tone.Neutral,
              });
              if (this.rxRunning) {
                HbBadge({
                  label: this.rxLinkScore < 0
                    ? this.S().linkScoreWaiting
                    : fmt(this.S().linkScoreFmt, 'v', `${this.rxLinkScore}`),
                  // 无数据（<0）与 Flutter 的 score==null 同为 neutral 灰。
                  tone: this.rxLinkScore < 0 ? Tone.Neutral
                    : this.rxLinkScore >= 80 ? Tone.Ok
                    : this.rxLinkScore >= 60 ? Tone.Warn : Tone.Bad,
                });
              }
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
              Row({ space: 5 }) {
                Image($rawfile('ic_graphic_eq.svg'))
                  .width(14)
                  .height(14)
                  .fillColor(Colors.foregroundSubtlest)
                  .objectFit(ImageFit.Contain);
                Text(fmt(this.S().bufferTargetFmt, 'ms', this.rxTargetMs.toFixed(0)))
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
                  `${this.S().group}: ${this.groupName.length > 0 ? this.groupName : this.S().defaultGroup}` +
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
              // 三档+自动并排的分段控件需要更宽的下限：压窄会变成
              // 「有…」「Wi-…」（与 Flutter 的 minControlWidth: 240 同因）。
              minControlWidth: 240,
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
                  // 群组变了：存在播报（kind=4）编码的是 presenceStart 时刻的
                  // gid，不重启的话新群组的接收端看不到本机（两端共享 quirk，
                  // Flutter 侧 _onSettingsChanged 同步修）。
                  if (this.role === 'sender') {
                    this.startDiscovery();
                    try {
                      presenceStop();
                    } catch (_) {
                      // 未启动过：忽略
                    }
                    presenceStart(
                      this.deviceName.length > 0 ? this.deviceName : 'HarmonyOS',
                      this.groupName,
                    );
                  }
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

        // 空态：图标块 + 标题 + 长提示，源为空就显示（与 Flutter 的
        // _EmptyState 同一构图，不区分运行状态——停着的时候同样在等待）。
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
              Text(this.S().waitingSources)
                .fontSize(TextSize.titleSmall)
                .fontColor(Colors.foreground);
              Text(this.S().waitingSourcesHint)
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
                // 头部：名字 + 欠载/溢出徽章（与 Flutter 的 _SourceCard 一致；
                // 静音不是开关，移到下面的增益行）。
                Row({ space: Gap.sm }) {
                  Text(source.name)
                    .fontSize(TextSize.titleSmall)
                    .fontWeight(FontWeight.Bold)
                    .fontColor(Colors.foreground)
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .layoutWeight(1);
                  HbBadge({
                    label: fmt(this.S().underrunsFmt, 'n', `${source.underruns}`),
                    tone: source.underruns > 0 ? Tone.Warn : Tone.Neutral,
                  });
                  if (source.overruns > 0) {
                    HbBadge({
                      label: fmt(this.S().overrunsFmt, 'n', `${source.overruns}`),
                      tone: Tone.Warn,
                    });
                  }
                }
                .width('100%');

                // 三枚彩色徽章（延迟/丢包/水位），阈值与 Flutter 的
                // _latencyBadge/_lossBadge/_bufferBadge 同一口径。
                Row({ space: Gap.sm }) {
                  HbBadge({
                    label: `${this.S().latency} ${this.fmtMsVal(source.rttMs)}`,
                    tone: source.rttMs <= 30 ? Tone.Ok
                      : source.rttMs <= 80 ? Tone.Warn : Tone.Bad,
                  });
                  HbBadge({
                    label: `${this.S().loss} ${this.fmtPctVal(source.lossPct)}`,
                    tone: source.lossPct <= 0.5 ? Tone.Ok
                      : source.lossPct <= 2 ? Tone.Warn : Tone.Bad,
                  });
                  HbBadge({
                    label: `${this.S().buffer} ${this.fmtMsVal(source.bufferedMs)}`,
                    tone: Math.abs(source.bufferedMs - this.rxTargetMs) <= this.rxTargetMs * 0.5
                      ? Tone.Ok
                      : Math.abs(source.bufferedMs - this.rxTargetMs) <= this.rxTargetMs
                        ? Tone.Warn : Tone.Bad,
                  });
                }
                .width('100%');

                this.ChartBlock(source.streamId, this.rxMaxGap, this.rxAvgGap);

                this.LevelBarView(
                  index < this.rxLevels.length ? this.rxLevels[index] : 0,
                  meterColour(index < this.rxLevels.length ? this.rxLevels[index] : 0),
                  this.peakOf(source.streamId),
                );

                // 静音钮 + 增益滑条 + dB 值（与 Flutter 的 _SourceCard 底行同构）。
                Row({ space: Gap.sm }) {
                  HbMuteButton({
                    muted: source.muted,
                    onTap: () => this.rx?.setMute(source.streamId, !source.muted),
                  });
                  // @Builder 返回 void，不能链属性：包一层 Row 撑满余宽。
                  Row() {
                    HbGainSlider({
                      value: source.gainDb,
                      onChanged: (db: number) => this.rx?.setGain(source.streamId, db),
                    });
                  }
                  .layoutWeight(1);
                  Text(this.dbLabel(source.gainDb))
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
    .layoutWeight(1);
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
            // 与 Flutter 的 canPress 同判据：运行中恒可按（走停止分支）；
            // 未运行时须已选定目标（发现项或手填非空），否则禁用。
            isEnabled: this.txRunning || this.selectedAddress.length > 0 ||
              this.manualHost.trim().length > 0,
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

        // 与 Flutter 一致：运行中只要有错误就显示（停止后残留的旧错误不挂横幅）。
        // 注意不能加 `!this.txConnected`——采集中断时控制通道仍连着，
        // 那样"已连接但没声音"就永远不提示（2026-11-08 现场）。
        // 形态是裸图标行（不是 HbNotice 底色条）：全角冒号也同 Flutter。
        if (this.txRunning && this.txError.length > 0) {
          Row({ space: 6 }) {
            Image($rawfile('ic_warning.svg'))
              .width(16)
              .height(16)
              .fillColor(Colors.bad)
              .objectFit(ImageFit.Contain);
            Text(`${this.S().connectionIssue}：${this.txError}`)
              .fontSize(TextSize.bodySmall)
              .fontColor(Colors.bad)
              .layoutWeight(1);
          }
          .width('100%')
          .alignItems(VerticalAlign.Top);
        }

        // 采集到静音的提示条：连续 5 秒 ≤-90 dBFS 才显示（与 Flutter 同阈值，
        // 避免用户只是暂停播放就弹警告）。
        if (this.txRunning && this.txSilentTicks >= 5) {
          HbNotice({
            message: this.S().silentCaptureHint,
            tone: Tone.Warn,
            icon: $rawfile('ic_volume_off.svg'),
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
            if (this.discoveryError) {
              // 发现失败：原因 + 行内重试（与 Flutter 的 discoveryUnavailable 行）。
              Row({ space: Gap.sm }) {
                Text(this.S().discoveryUnavailable)
                  .fontSize(TextSize.bodySmall)
                  .fontColor(Colors.bad)
                  .layoutWeight(1);
                Text(this.S().discoveryRetry)
                  .fontSize(14)
                  .fontColor(Colors.foreground)
                  .onClick(() => {
                    if (!this.txRunning) {
                      this.startDiscovery();
                    }
                  });
              }
              .width('100%')
              .alignItems(VerticalAlign.Center);
            } else if (this.hosts.length === 0) {
              // 搜索中 + 空结果提示，两行（与 Flutter 同）。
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
              Text(this.S().discoveryEmpty)
                .fontSize(TextSize.bodySmall)
                .fontColor(Colors.foregroundSubtlest)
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
                      // 字号与 Flutter 的 _HostTile 同源：13 / 11。
                      .fontSize(TextSize.bodyMedium - 1)
                      .fontColor(this.txRunning || host.stale
                        ? Colors.foregroundSubtlest : Colors.foreground);
                    Text(host.address)
                      .fontSize(TextSize.labelSmall - 1)
                      .fontColor(Colors.foregroundSubtlest);
                    // 离线提示独立成行（Flutter 是地址行下面第三行，不是并一行）。
                    if (host.stale) {
                      Text(this.S().deviceMaybeOffline)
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
                  // 选中底色与 Flutter 同源：灰 selected，不是 accent 浅蓝。
                  this.selectedAddress === host.address ? Colors.selected : Color.Transparent,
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
                  .fontSize(TextSize.bodyMedium - 1)
                  .fontColor(this.txRunning ? Colors.foregroundSubtlest : Colors.foreground);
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
                  this.LevelBarView(this.txRunning ? this.txMeter.current : 0,
                    this.txMeter.colour, this.txMeter.peakMark);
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
              // 与 Flutter 同控件类型：下拉框（不是分段）——设置页的选项
              // 控件两端必须同形，否则「语言」一行一眼就能看出是两个产品。
              HbSelect({
                options: [LocaleStore.label(AppLocale.Zh), LocaleStore.label(AppLocale.En)],
                selected: this.locale === AppLocale.Zh ? 0 : 1,
                panelWidth: SettingsSpec.controlWidthWide,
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
              HbSelect({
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
                panelWidth: SettingsSpec.controlWidthWide,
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
              // 尚未实现：与 Flutter 一致显示为禁用开关（令牌几何的 HbSwitch）。
              HbSwitch({ isOn: false, isEnabled: false });
            }
          }
          .width('100%');
        }

        // 两行居中（与 Flutter 的设置页底部一致）。
        Text(this.S().autoSaveHint)
          .fontSize(TextSize.labelSmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%')
          .textAlign(TextAlign.Center);
        Text(this.S().versionFooter)
          .fontSize(TextSize.labelSmall)
          .fontColor(Colors.foregroundSubtlest)
          .width('100%')
          .textAlign(TextAlign.Center);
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

