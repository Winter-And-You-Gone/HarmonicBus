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
import { AppLocale, LocaleStore, table } from '../common/I18n';
import { DiagnosticsLog } from '../common/DiagnosticsLog';
import { Prefs } from '../common/Prefs';
import { applySystemBar } from '../common/SystemBar';
import { keepAlive, KeepAliveMode } from '../common/BackgroundTask';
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
  LevelMeter,
  MetricHistory,
  MetricSample,
} from '../common/Widgets';
import { MetricsChart } from '../common/MetricsChart';
import {
  Colors,
  ControlSpec,
  Dimens,
  NavSpec,
  UiScale,
  Weights,
} from '../common/generated/Theme';
import { ZH, StringsTable } from '../common/generated/Strings';
import { ReceiverPanel } from '../components/ReceiverView';
import { SenderPanel } from '../components/SenderView';
import { SettingsPanel } from '../components/SettingsView';
import libCapture from 'libhb.so';

type Role = 'receiver' | 'sender' | 'settings';

/**
 * 采集授权被用户拒绝或被系统中断后的提示（待门禁同步：生成文案表暂无对应键，
 * 先用鸿蒙端局部中英文常量；上生成机制时迁到 ui-contract/strings.*.json）。
 */
const CAPTURE_DENIED_HINT =
  '系统未授权采集本机播放声音：请停止后重新开始发送，并在系统弹窗中允许，否则接收端收不到声音';
const CAPTURE_DENIED_HINT_EN =
  'System audio capture permission denied: stop and start sending again, then allow in the system prompt.';
const CAPTURE_INTERRUPTED_HINT =
  '系统音频采集已中断（可能被系统或通话中止）：请停止后重新开始发送';
const CAPTURE_INTERRUPTED_HINT_EN =
  'System audio capture was interrupted: stop and start sending again.';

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
  /** 诊断：采集初始化停在哪一步（10x=Init 20x=SetCallback 30x=Start 40=拒权 41=中断 90/95=待就绪 100=成功）。 */
  stage: number;
  /** 诊断：最后一次 OH_AVScreenCaptureStateCode（-1 = 未收到）。 */
  stateCode?: number;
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
  @State rxListenerReady: boolean = true;
  @State rxListenerError: string = '';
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
  /** 系统内录在运行中被系统/用户/通话中断（stage 41）。 */
  @State captureInterrupted: boolean = false;
  /** 采集是否已启动（防止 pollSender 重复调 hbCaptureStart）。 */
  private captureStarted: boolean = false;
  /** 本页是否为该会话申请了长时任务（停止时按配对释放，防止重复计数）。 */
  private txKeepAlive: boolean = false;
  private rxKeepAlive: boolean = false;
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
  /** 改设备名后防抖重启 presence 信标的定时器句柄。 */
  private presenceTimer: number = -1;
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
      presenceStart(this.effectiveDeviceName(), this.groupName);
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
    if (this.presenceTimer >= 0) {
      clearTimeout(this.presenceTimer);
      this.presenceTimer = -1;
    }
    presenceStop();
    this.stopDiscovery();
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
        presenceStart(this.effectiveDeviceName(), this.groupName);
        this.presenceState = `started name=${this.effectiveDeviceName()} group=${this.groupName}`;
      } catch (error) {
        this.presenceState = `start failed: ${error.message}`;
      }
    } else {
      if (this.presenceTimer >= 0) {
        clearTimeout(this.presenceTimer);
        this.presenceTimer = -1;
      }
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
        this.effectiveDeviceName(),
        this.jitterMs,
        this.groupName,
        this.groupPassword,
      );
      // 自适应档传 -1；当前水位由引擎回报的 targetMs 决定。
    this.rxTargetMs = this.jitterMs < 0 ? 20 : this.jitterMs;
      this.rxRunning = true;
      // 接收端长时任务（AUDIO_PLAYBACK：后台播放）。
      if (!this.rxKeepAlive) {
        this.keepAliveStart('audioPlayback');
        this.rxKeepAlive = true;
      }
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
    const listenerReady = state.listenerReady !== undefined ? state.listenerReady : state.running;
    const listenerError = state.listenerError ?? '';
    if (listenerReady !== this.rxListenerReady || listenerError !== this.rxListenerError) {
      DiagnosticsLog.add(
        `rx listener ready=${listenerReady} running=${state.running} err=${listenerError.length > 0 ? listenerError : 'none'}`,
      );
    }
    this.rxListenerReady = listenerReady;
    this.rxListenerError = listenerError;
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
    if (this.rxKeepAlive) {
      this.keepAliveStop();
      this.rxKeepAlive = false;
    }
    this.rxRunning = false;
    this.rxListenerReady = false;
    this.rxListenerError = '';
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

  /** 申请长时任务，让会话在切后台后继续跑（失败仅记日志，不影响会话）。 */
  private keepAliveStart(mode: KeepAliveMode): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      keepAlive.start(ctx, mode);
    } catch (error) {
      DiagnosticsLog.add(`keep-alive context unavailable: ${error}`);
    }
  }

  private keepAliveStop(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      keepAlive.stop(ctx);
    } catch (error) {
      DiagnosticsLog.add(`keep-alive stop context unavailable: ${error}`);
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
    if (this.tx !== null) {
      this.stopSender();
    }
    try {
      // 清掉上一次采集可能残留的 native stage/stateCode，确保新会话不被旧状态阻断。
      libCapture.hbCaptureStop();
      this.tx = SenderSession.start(
        peer,
        this.effectiveDeviceName(),
        this.groupName,
        this.groupPassword,
      );
      this.txRunning = true;
      this.txConnected = false;
      this.txRtt = 0;
      this.txSent = 0;
      this.txError = '';
      this.txSilentTicks = 0;
      this.txMeter.reset();
      // 采集端长时任务（AUDIO_RECORDING 覆盖后台录屏/系统声采集）。
      if (!this.txKeepAlive) {
        this.keepAliveStart('audioRecording');
        this.txKeepAlive = true;
      }
      // 节奏定时器由进页的 ensureTxTimer 维护，这里只补挂不重建：
      // 之前在这里直接 setInterval 覆盖句柄，离开页面的清理路径对不上。
      this.ensureTxTimer();

      // 采集不能在这里启动：`hbCaptureStart()` 内部会先检查
      // `hb_ohos_sender_active()`，而它要求 Rust 侧 `running` 已经为 true。
      // `SenderSession.start()` 刚返回时 TCP 握手可能还没完成，
      // 立即调会抛 "no active sender session"，采集永远不启动、
      // 采集状态永远 0。改成由 pollSender 在看到 running 后补启动。
      this.captureChunks = 0;
      this.captureError = 0;
      this.captureStarted = false;
      this.captureDenied = false;
      this.captureInterrupted = false;
      if (this.captureTimer >= 0) {
        clearInterval(this.captureTimer);
      }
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
    // 可重试失败（握手未完成、feed 未就绪等）每秒重试；一旦本会话调用过
    // hbCaptureStart 返回 true 即置 captureStarted=true，后续授权结果
    // （stage 40 拒权 / stage 41 中断）由 pollCapture 持续监测并在 UI 提示。
    if (state.running && !this.captureStarted) {
      let capOk = false;
      let capDetail = '';
      try {
        capOk = libCapture.hbCaptureStart();
        capDetail = `ret=${capOk}`;
      } catch (e) {
        capDetail = `throw=${e.message}`;
      }
      if (!capOk) {
        const stats = this.readCaptureStats();
        if (stats !== null) {
          capDetail = `${capDetail} stage=${stats.stage} stateCode=${stats.stateCode ?? -1}`;
        }
      }
      DiagnosticsLog.add(`capture start ${capDetail}`);
      if (capOk) {
        this.captureStarted = true;
      }
    }
    this.txConnected = state.connected;
    this.txRtt = state.rttMs;
    this.txSent = state.sentPackets;
    const hasActiveLevel = state.running && state.connected && state.sentPackets > 0;
    this.txMeter.update(hasActiveLevel ? state.levelDbfs : -120);
    // 连续静音计数（与 Flutter 同口径）：≤-90 dBFS 连续 5 秒才提示，
    // 用户只是暂停播放不该弹警告；未连接/未发包期间不计静音。
    if (hasActiveLevel && state.levelDbfs <= -90) {
      this.txSilentTicks = this.txSilentTicks + 1;
    } else {
      this.txSilentTicks = 0;
    }
    if (state.lastError !== null && state.lastError.length > 0) {
      // 协议 §1：not-selected 是线上一等 token，发送端要精确匹配后显示
      // 可操作文案，不能把调试 token 原样挂在错误横幅里。
      const err = state.lastError;
      if (err.toLowerCase().includes('not-selected')) {
        this.txError = this.S().receiverNotSelected;
      } else {
        this.txError = err;
      }
    } else {
      // 重连恢复后 Rust 侧 lastError 已清为 null，UI 必须同步清空旧错误。
      this.txError = '';
    }
  }

  /** 读取当前采集统计（失败返回 null）。 */
  private readCaptureStats(): CaptureStats | null {
    try {
      return JSON.parse(libCapture.hbCaptureStats()) as CaptureStats;
    } catch (error) {
      return null;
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
    const stats = this.readCaptureStats();
    if (stats === null) {
      this.captureError = -1;
      return;
    }
    this.captureChunks = stats.chunks;
    this.captureError = stats.error;
    if (stats.stage === 40) {
      if (!this.captureDenied) {
        this.captureDenied = true;
        DiagnosticsLog.add(
          `capture denied by user (stage 40, stateCode=${stats.stateCode ?? -1})`,
        );
      }
    } else if (stats.stage === 41) {
      if (!this.captureInterrupted) {
        this.captureInterrupted = true;
        DiagnosticsLog.add(
          `capture interrupted (stage 41, stateCode=${stats.stateCode ?? -1})`,
        );
      }
    } else if (stats.stage === 100 || stats.chunks > 0) {
      this.captureDenied = false;
      this.captureInterrupted = false;
    }
  }

  /** 采集端授权拒绝/中断/错误提示（空串表示正常）。 */
  private captureNotice(): string {
    const en = this.locale === AppLocale.En;
    if (this.captureDenied) {
      return en ? CAPTURE_DENIED_HINT_EN : CAPTURE_DENIED_HINT;
    }
    if (this.captureInterrupted) {
      return en ? CAPTURE_INTERRUPTED_HINT_EN : CAPTURE_INTERRUPTED_HINT;
    }
    if (this.captureError !== 0) {
      return en
        ? `System audio capture error (code ${this.captureError}): stop and start sending again.`
        : `系统音频采集出错（错误码 ${this.captureError}）：请停止后重新开始发送`;
    }
    return '';
  }

  private effectiveDeviceName(): string {
    const trimmed = this.deviceName.trim();
    return trimmed.length > 0 ? trimmed : 'HarmonyOS';
  }

  /** 改设备名后防抖刷新 presence 信标，让接收端设备列表同步看到新名字。 */
  private schedulePresenceRefresh(): void {
    if (this.role !== 'sender' || this.destroyed) {
      return;
    }
    if (this.presenceTimer >= 0) {
      clearTimeout(this.presenceTimer);
    }
    this.presenceTimer = setTimeout(() => {
      this.presenceTimer = -1;
      if (this.destroyed || this.role !== 'sender') {
        return;
      }
      try {
        presenceStart(this.effectiveDeviceName(), this.groupName);
        this.presenceState = `started name=${this.effectiveDeviceName()} group=${this.groupName}`;
      } catch (error) {
        this.presenceState = `start failed: ${error.message}`;
      }
    }, 400);
  }

  /** One diagnostics line per second, mirroring the Flutter sender page. */
  private startLogTimer(): void {
    this.stopLogTimer();
    this.logTimer = setInterval(() => {
      const parts: string[] = [
        `link=${this.linkName()}`,
        `rtt=${this.txRtt.toFixed(1)}`,
        `sent=${this.txSent}`,
        // 归一化电平 0..1（LevelMeter.normalise 将 -60..0 dBFS 线性映射），非 dBFS。
        `lvl=${this.txMeter.current.toFixed(2)}`,
        `chunks=${this.captureChunks}`,
      ];
      if (this.captureDenied) {
        parts.push('cap=denied(40)');
      } else if (this.captureInterrupted) {
        parts.push('cap=interrupted(41)');
      }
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
    if (this.txKeepAlive) {
      this.keepAliveStop();
      this.txKeepAlive = false;
    }
    // 发现是采集页级生命期（进页启、切页/离页停），停止发送不得杀掉发现会话，
    // 否则停止后列表立即清空并永久卡在「正在搜索接收端… 未发现接收端」。
    this.txRunning = false;
    this.txConnected = false;
    this.txRtt = 0;
    this.txSent = 0;
    this.txError = '';
    this.txSilentTicks = 0;
    this.txMeter.reset();
    this.captureChunks = 0;
    this.captureError = 0;
    this.captureDenied = false;
    this.captureInterrupted = false;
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
        ReceiverPanel({
          strings: this.S(),
          rxRunning: this.rxRunning,
          rxListenerReady: this.rxListenerReady,
          rxListenerError: this.rxListenerError,
          rxSources: this.rxSources,
          rxMaxGap: this.rxMaxGap,
          rxAvgGap: this.rxAvgGap,
          rxTargetMs: this.rxTargetMs,
          rxLevels: this.rxLevels,
          rxLinkScore: this.rxLinkScore,
          rxBluetoothWarn: this.rxBluetoothWarn,
          rxSenders: this.rxSenders,
          rxAcceptAll: this.rxAcceptAll,
          rxSelected: this.rxSelected,
          jitterMs: this.jitterMs,
          groupName: this.groupName,
          groupPassword: this.groupPassword,
          onSetAcceptAll: (value: boolean) => this.setAcceptAll(value),
          onToggleSender: (name: string) => this.toggleSender(name),
          onStart: () => this.startReceiver(),
          onStop: () => this.stopReceiver(),
          onSelectJitter: (next: number) => {
            this.jitterMs = next;
            Prefs.set('jitterMs', `${next}`);
          },
          onGroupNameChange: (value: string) => {
            this.groupName = value.trim();
            Prefs.set('groupName', this.groupName);
            if (this.role === 'sender') {
              this.startDiscovery();
              try {
                presenceStop();
              } catch (_) {
                // 未启动过：忽略
              }
              presenceStart(this.effectiveDeviceName(), this.groupName);
            }
          },
          onGroupPasswordChange: (value: string) => {
            this.groupPassword = value;
            Prefs.set('groupPassword', value);
          },
          onSetMute: (streamId: number, muted: boolean) => this.rx?.setMute(streamId, muted),
          onSetGain: (streamId: number, db: number) => this.rx?.setGain(streamId, db),
          getChart: (streamId: number) => this.chartFor(streamId),
          redrawChart: (streamId: number, chart: MetricsChart) => this.redrawChart(streamId, chart),
          historySize: (streamId: number) => this.historySize(streamId),
          lastSampleValue: (streamId: number, pick: (s: MetricSample) => number) =>
            this.lastSampleValue(streamId, pick),
          chartMaxY: (streamId: number) => this.chartMaxY(streamId),
          peakOf: (streamId: number) => this.peakOf(streamId),
        });
      } else if (this.role === 'sender') {
        SenderPanel({
          strings: this.S(),
          deviceName: this.deviceName,
          groupName: this.groupName,
          groupPassword: this.groupPassword,
          txRunning: this.txRunning,
          txConnected: this.txConnected,
          txRtt: this.txRtt,
          txSent: this.txSent,
          txError: this.txError,
          captureNotice: this.captureNotice(),
          txSilentTicks: this.txSilentTicks,
          txMeterCurrent: this.txMeter.current,
          txMeterColour: this.txMeter.colour,
          txMeterPeak: this.txMeter.peakMark,
          hosts: this.hosts,
          selectedAddress: this.selectedAddress,
          manualHost: this.manualHost,
          discoveryError: this.discoveryError,
          linkName: this.linkName(),
          onStart: () => this.startSender(),
          onStop: () => this.stopSender(),
          onDeviceNameChange: (value: string) => {
            this.deviceName = value;
            Prefs.set('deviceName', value);
            this.schedulePresenceRefresh();
          },
          onGroupNameChange: (value: string) => {
            this.groupName = value.trim();
            Prefs.set('groupName', this.groupName);
            this.startDiscovery();
          },
          onGroupPasswordChange: (value: string) => {
            this.groupPassword = value;
            Prefs.set('groupPassword', value);
          },
          onStartDiscovery: () => this.startDiscovery(),
          onSelectHost: (address: string) => {
            this.selectedAddress = address;
            this.manualHost = '';
          },
          onSelectManual: () => {
            this.selectedAddress = '';
          },
          onManualHostChange: (value: string) => {
            this.manualHost = value;
            this.selectedAddress = '';
            Prefs.set('manualHost', value);
          },
        });
      } else {
        SettingsPanel({
          strings: this.S(),
          locale: this.locale,
          deviceName: this.deviceName,
          onLocaleChange: (next: AppLocale) => this.setLocale(next),
          onThemeChange: (next: AppThemeMode) => {
            setThemeMode(next, () => {
              this.themeRev = this.themeRev + 1;
            });
          },
          onDeviceNameChange: (value: string) => {
            this.deviceName = value;
            Prefs.set('deviceName', value);
          },
        });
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
}
