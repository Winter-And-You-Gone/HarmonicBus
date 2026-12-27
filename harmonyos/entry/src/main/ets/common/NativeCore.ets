/**
 * Typed wrapper over the native core (libhb.so → hb_bridge C ABI).
 *
 * The native side speaks JSON for structured results: this module is the only
 * place that knows that, so pages deal in typed objects. Every native handle
 * is a `bigint`; leaking one leaks a Rust session, so each wrapper owns
 * exactly one handle and exposes `stop()`.
 *
 * Audio never crosses this layer: PCM goes straight from the capture host into
 * the native ring (`hbAttachFeed`/`hbPushPcm`), and playback happens inside
 * the native OHAudio renderer.
 */
import libhb from 'libhb.so';

/** One mixed source, mirroring hb_core::types::SourceStats. */
export interface SourceStats {
  streamId: number;
  name: string;
  gainDb: number;
  muted: boolean;
  levelDbfs: number;
  bufferedMs: number;
  jitterMs: number;
  /** 当前生效的目标水位（ms）。自适应时它会变。 */
  targetMs: number;
  rttMs: number;
  lossPct: number;
  underruns: number;
  overruns: number;
  driftPpm: number;
}

export interface ReceiverState {
  running: boolean;
  listenerReady?: boolean;
  listenerError?: string | null;
  sources: SourceStats[];
  maxArrivalGapMs: number;
  avgArrivalGapMs: number;
  /** 宿主导入延迟（ms）：区分「网络断档」与「接收线程被卡住」。 */
  maxIngressMs: number;
}

export interface SenderState {
  running: boolean;
  /** 诊断：Rust 侧 NAPI 注册表里 sender 是否可见（hb_ohos_sender_active）。 */
  ohosActive?: number;
  sessionId: number;
  connected: boolean;
  rttMs: number;
  sentPackets: number;
  levelDbfs: number;
  lastError: string | null;
}

/** 可向本机发送音频的设备（接收端设备列表的一行）。 */
export interface DiscoveredSender {
  /** 设备名（也是白名单的键；改名即失效）。 */
  name: string;
  /** 播报来源 IP。 */
  host: string;
  /** 很久没播报：可能已离线，界面灰显但不移除。 */
  stale: boolean;
}

export interface DiscoveredReceiver {
  instance: string;
  name: string;
  host: string;
  port: number;
  address: string;
  /** 很久没播报：可能已离线，界面灰显但不移除（Rust 侧 JSON 已带 stale）。 */
  stale: boolean;
}

const EMPTY_RECEIVER: ReceiverState = {
  running: false,
  listenerReady: false,
  listenerError: null,
  sources: [],
  maxArrivalGapMs: 0,
  avgArrivalGapMs: 0,
  maxIngressMs: 0,
};

const EMPTY_SENDER: SenderState = {
  running: false,
  sessionId: 0,
  connected: false,
  rttMs: 0,
  sentPackets: 0,
  levelDbfs: -60,
  lastError: null,
};

function parseJson<T>(text: string, fallback: T): T {
  try {
    return JSON.parse(text) as T;
  } catch (error) {
    console.error(`HarmonicBus: bad native JSON: ${error}`);
    return fallback;
  }
}

/** Native start helpers return 0 on failure; surface the reason. */
function failText(): string {
  const text = libhb.hbLastError();
  return text.length > 0 ? text : 'native start failed';
}

export class ReceiverSession {
  private handle: bigint = 0n;

  private constructor(handle: bigint) {
    this.handle = handle;
  }

  /**
   * `jitterMs` < 0 = 连续自适应（起烋 20ms，由引擎按实测抖动在 12–60ms 内调）；
   * 0 = Wi-Fi 40ms 固定；正数 = 该固定水位。Empty group = default.
   */
  static start(name: string, jitterMs: number, group: string, password: string): ReceiverSession {
    const handle = libhb.hbReceiverStart(name, jitterMs, group, password);
    if (handle === 0n) {
      throw new Error(failText());
    }
    return new ReceiverSession(handle);
  }

  snapshot(): ReceiverState {
    if (this.handle === 0n) {
      return EMPTY_RECEIVER;
    }
    return parseJson<ReceiverState>(libhb.hbReceiverSnapshot(this.handle), EMPTY_RECEIVER);
  }

  setGain(streamId: number, gainDb: number): void {
    if (this.handle !== 0n) {
      libhb.hbReceiverSetGain(this.handle, streamId, gainDb);
    }
  }

  setMute(streamId: number, muted: boolean): void {
    if (this.handle !== 0n) {
      libhb.hbReceiverSetMute(this.handle, streamId, muted);
    }
  }

  /** 设备列表（已排除本机自己的播报）。 */
  senders(): DiscoveredSender[] {
    if (this.handle === 0n) {
      return [];
    }
    return parseJson<DiscoveredSender[]>(libhb.hbReceiverSenders(this.handle), []);
  }

  /**
   * 设置设备准入并向勾选设备发邀请。
   *
   * `acceptAll` = 全部接收（忽略 names）；否则只放行 `names`。
   * `invite` 里的设备会被主动叫过来（同机/同网段即时生效）。
   */
  setAdmission(acceptAll: boolean, names: string[], invite: string[]): void {
    if (this.handle !== 0n) {
      libhb.hbReceiverSetAdmission(
        this.handle, acceptAll, JSON.stringify(names), JSON.stringify(invite));
    }
  }

  /** 当前正在向本机推流的源 IP（回环守卫用）。 */
  sourceHosts(): string[] {
    if (this.handle === 0n) {
      return [];
    }
    return parseJson<string[]>(libhb.hbReceiverSourceHosts(this.handle), []);
  }

  /** Idempotent: the native stop path flushes `bye` and joins its threads. */
  stop(): void {
    if (this.handle !== 0n) {
      libhb.hbReceiverStop(this.handle);
      this.handle = 0n;
    }
  }
}

export class SenderSession {
  private handle: bigint = 0n;

  private constructor(handle: bigint) {
    this.handle = handle;
  }

  /** `peer` is "ip" or "ip:port"; empty group = default group. */
  static start(peer: string, name: string, group: string, password: string): SenderSession {
    const handle = libhb.hbSenderStart(peer, name, group, password);
    if (handle === 0n) {
      throw new Error(failText());
    }
    return new SenderSession(handle);
  }

  snapshot(): SenderState {
    if (this.handle === 0n) {
      return EMPTY_SENDER;
    }
    return parseJson<SenderState>(libhb.hbSenderSnapshot(this.handle), EMPTY_SENDER);
  }

  /** Take the PCM ring producer: the capture host owns it until `detachFeed`. */
  attachFeed(): bigint {
    return this.handle === 0n ? 0n : libhb.hbAttachFeed();
  }

  stop(): void {
    if (this.handle !== 0n) {
      libhb.hbSenderStop(this.handle);
      this.handle = 0n;
    }
  }
}

export class DiscoverySession {
  private handle: bigint = 0n;

  private constructor(handle: bigint) {
    this.handle = handle;
  }

  /** Browse only `group`'s receivers (empty = default group). */
  static start(group: string): DiscoverySession {
    const handle = libhb.hbDiscoveryStart(group);
    if (handle === 0n) {
      throw new Error(failText());
    }
    return new DiscoverySession(handle);
  }

  snapshot(): DiscoveredReceiver[] {
    if (this.handle === 0n) {
      return [];
    }
    return parseJson<DiscoveredReceiver[]>(libhb.hbDiscoverySnapshot(this.handle), []);
  }

  stop(): void {
    if (this.handle !== 0n) {
      libhb.hbDiscoveryStop(this.handle);
      this.handle = 0n;
    }
  }
}

/**
 * 开始广播「本机可以作为采集端」。
 *
 * 接收端的设备列表就是靠这个信标填的。不发就只能手填 IP。
 * 与 Flutter 一致：**采集端页面打开时**就广播，不是开始推流才广播。
 */
export function presenceStart(name: string, group: string): void {
  libhb.hbPresenceStart(name, group);
}

/** 停止广播（切离采集端页面时）。 */
export function presenceStop(): void {
  libhb.hbPresenceStop();
}

/** 一台邀请过本机的接收端（协议 §0.1 kind=5）。 */
export interface WantedReceiver {
  /** 接收端 IP。 */
  ip: string;
  /** 接收端控制 TCP 端口（`ip:port` 可直接喂 SenderSession.start）。 */
  port: number;
}

/**
 * 近期邀请过本机的接收端（newest last，6 s TTL；空数组 = 暂时没人邀请）。
 *
 * 采集端页面的 1 Hz 节奏上轮询：空闲时拿到邀请就自动开始发送
 * （守卫语义见 Index.ets 的 pollWanted）。
 */
export function presenceWanted(): WantedReceiver[] {
  return parseJson<WantedReceiver[]>(libhb.hbPresenceWanted(), []);
}

/** Multi-line diagnostics for the settings page. */
export function diagnostics(): string {
  return libhb.hbDiagnostics();
}

/**
 * 链路质量分（0–100，越高越好）。与 Flutter FFI 走同一份 Rust 实现
 * （hb_bridge::api::quality::link_score），公式不允许在 ArkTS 复写。
 */
export function linkScore(rttMs: number, jitterMs: number, lossPct: number): number {
  return libhb.hbLinkScore(rttMs, jitterMs, lossPct);
}

/** Push one interleaved-stereo f32 chunk into the sender's ring. */
export function pushPcm(feed: bigint, samples: Float32Array, frames: number, tsNs: number): boolean {
  if (feed === 0n) {
    return false;
  }
  // 直接传 Float32Array：native 侧按 typedarray 校验（napi_float32_array），
  // 传 .buffer（ArrayBuffer）反而会被拒。
  return libhb.hbPushPcm(feed, samples, frames, tsNs);
}

export function detachFeed(feed: bigint): void {
  if (feed !== 0n) {
    libhb.hbDetachFeed(feed);
  }
}

/** Whether a sender session is live (capture coordinator polls this). */
export function senderActive(): boolean {
  return libhb.hbSenderActive();
}

/** Ask the native side to run the full stop path (bye flushed). */
export function requestStopSession(): void {
  libhb.hbRequestStopSession();
}
