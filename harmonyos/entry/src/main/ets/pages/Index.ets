/**
 * HarmonicBus for HarmonyOS (ArkTS).
 *
 * One app, two roles (matching the Windows/Android build):
 *   - Receiver: mixes this LAN group's senders and plays them on the device
 *     output (native OHAudio inside libhb_bridge.so).
 *   - Sender: captures this device's system playback (AVScreenCapture, native)
 *     and streams it to a receiver in the same group.
 *
 * Group semantics are the shared protocol ones (docs/protocol.md §0.0):
 * empty group = default group, and a password never crosses the wire.
 */
// ArkUI components (Column/Row/Text/…) are ambient in .ets files; only the
// prompt service needs an explicit import.
import { promptAction } from '@kit.ArkUI';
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
import libCapture from 'libhb.so';

type Role = 'home' | 'receiver' | 'sender' | 'settings';

interface CaptureStats {
  running: boolean;
  chunks: number;
  dropped: number;
  error: number;
}

/** Compact local persistence (theme/group/name), mirroring the Flutter store. */
class Prefs {
  private static readonly FILE = 'harmonicbus_prefs';

  static load(): Record<string, string> {
    try {
      const raw = AppStorage.get<string>('hb.prefs');
      return raw === undefined ? {} : (JSON.parse(raw) as Record<string, string>);
    } catch (error) {
      return {};
    }
  }

  static save(patch: Record<string, string>): void {
    const next = Prefs.load();
    for (const key of Object.keys(patch)) {
      next[key] = patch[key];
    }
    AppStorage.setOrCreate('hb.prefs', JSON.stringify(next));
  }

  // ArkTS forbids untyped object literals, so each caller passes one of
  // these typed patches instead of an ad-hoc `{key: value}`.
  static setDeviceName(value: string): void {
    Prefs.save(Prefs.patch('deviceName', value));
  }

  static setGroupName(value: string): void {
    Prefs.save(Prefs.patch('groupName', value));
  }

  static setGroupPassword(value: string): void {
    Prefs.save(Prefs.patch('groupPassword', value));
  }

  static setJitter(ms: number): void {
    Prefs.save(Prefs.patch('jitterMs', `${ms}`));
  }

  static setManualHost(value: string): void {
    Prefs.save(Prefs.patch('manualHost', value));
  }

  private static patch(key: string, value: string): Record<string, string> {
    const out: Record<string, string> = {};
    out[key] = value;
    return out;
  }

  static get(key: string, fallback: string): string {
    const v = Prefs.load()[key];
    return v === undefined ? fallback : v;
  }
}

@Entry
@Component
struct Index {
  @State role: Role = 'home';
  @State deviceName: string = Prefs.get('deviceName', 'HarmonyOS');
  @State groupName: string = Prefs.get('groupName', '');
  @State groupPassword: string = Prefs.get('groupPassword', '');
  @State jitterMs: number = Number(Prefs.get('jitterMs', '40'));

  // Receiver state
  @State rxRunning: boolean = false;
  @State rxSources: SourceStats[] = [];
  @State rxMaxGap: number = 0;
  @State rxAvgGap: number = 0;
  private rx: ReceiverSession | null = null;

  // Sender state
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
  private discovery: DiscoverySession | null = null;
  private rxTimer: number = -1;
  private txTimer: number = -1;
  private discoveryTimer: number = -1;
  private captureTimer: number = -1;

  aboutToDisappear(): void {
    this.stopReceiver();
    this.stopSender();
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
      this.rxRunning = true;
      this.rxTimer = setInterval(() => this.pollReceiver(), 1000);
      promptAction.showToast({ message: '接收已启动' });
    } catch (error) {
      promptAction.showToast({ message: `启动失败：${error.message}` });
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
      promptAction.showToast({ message: '请选择或输入接收端地址' });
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
      this.txTimer = setInterval(() => this.pollSender(), 1000);
      // System-audio capture: the consent dialog appears here (first time).
      const ok = libCapture.hbCaptureStart();
      if (!ok) {
        this.txError = '无法启动系统声音采集（需在弹窗中允许）';
      }
      this.captureTimer = setInterval(() => this.pollCapture(), 1000);
      promptAction.showToast({ message: '开始发送' });
    } catch (error) {
      this.txError = `启动失败：${error.message}`;
      promptAction.showToast({ message: this.txError });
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
    this.txError = state.lastError === null ? '' : state.lastError;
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

  private stopSender(): void {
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
    }
    this.stopDiscovery();
    this.txRunning = false;
    this.txConnected = false;
    this.txSent = 0;
  }

  // ---- UI ----------------------------------------------------------------

  build() {
    Column() {
      Row() {
        Text('HarmonicBus').fontSize(22).fontWeight(FontWeight.Bold).layoutWeight(1)
        if (this.role !== 'home') {
          Button('返回').onClick(() => {
            this.stopReceiver();
            this.stopSender();
            this.role = 'home';
          })
        }
      }
      .width('100%')
      .padding(16)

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
    .backgroundColor('#0F1419')
  }

  @Builder
  HomeView() {
    Column({ space: 16 }) {
      Button('接收端（本机播放）')
        .width('80%')
        .onClick(() => {
          this.role = 'receiver';
          this.startReceiver();
        })
      Button('采集端（发送本机声音）')
        .width('80%')
        .onClick(() => {
          this.role = 'sender';
          this.startDiscovery();
        })
      Button('设置')
        .width('80%')
        .onClick(() => {
          this.role = 'settings';
        })
    }
    .width('100%')
    .padding(24)
  }

  @Builder
  ReceiverView() {
    Scroll() {
      Column({ space: 12 }) {
        Row() {
          Text(this.rxRunning ? '运行中' : '已停止').fontSize(16).layoutWeight(1)
          Button(this.rxRunning ? '停止接收' : '启动接收').onClick(() => {
            if (this.rxRunning) {
              this.stopReceiver();
            } else {
              this.startReceiver();
            }
          })
        }
        Text(`群组：${this.groupName.length > 0 ? this.groupName : '默认群组'}${this.groupPassword.length > 0 ? ' 🔒' : ''}`)
          .fontSize(13)
          .fontColor('#8B97A8')
        if (this.rxRunning) {
          Text(`到达间隔 max ${this.rxMaxGap.toFixed(0)} / avg ${this.rxAvgGap.toFixed(1)} ms`)
            .fontSize(12)
            .fontColor('#8B97A8')
        }
        if (this.rxSources.length === 0) {
          Text(this.rxRunning ? '等待采集端加入…' : '未运行').fontSize(14).fontColor('#8B97A8')
        }
        ForEach(this.rxSources, (source: SourceStats) => {
          Column({ space: 6 }) {
            Text(source.name).fontSize(16).fontWeight(FontWeight.Medium)
            Text(`RTT ${source.rttMs.toFixed(0)} ms · 水位 ${source.bufferedMs.toFixed(0)} ms · 丢包 ${source.lossPct.toFixed(2)}%`)
              .fontSize(12)
              .fontColor('#8B97A8')
            Row({ space: 12 }) {
              Toggle({ type: ToggleType.Switch, isOn: !source.muted })
                .onChange((on: boolean) => {
                  this.rx?.setMute(source.streamId, !on);
                })
              Text('静音').fontSize(12)
              Blank()
              Text(`欠载 ${source.underruns}`).fontSize(12).fontColor('#8B97A8')
            }
          }
          .width('100%')
          .padding(12)
          .backgroundColor('#1A2028')
          .borderRadius(10)
        }, (source: SourceStats) => `${source.streamId}`)
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .layoutWeight(1)
  }

  @Builder
  SenderView() {
    Scroll() {
      Column({ space: 12 }) {
        Row() {
          Text(this.txConnected ? '已连接' : (this.txRunning ? '连接中…' : '未连接')).fontSize(16).layoutWeight(1)
          Button(this.txRunning ? '停止发送' : '开始发送').onClick(() => {
            if (this.txRunning) {
              this.stopSender();
            } else {
              this.startSender();
            }
          })
        }
        Text(`群组：${this.groupName.length > 0 ? this.groupName : '默认群组'}`)
          .fontSize(13)
          .fontColor('#8B97A8')
        if (this.txRunning) {
          Text(`RTT ${this.txRtt.toFixed(0)} ms · 已发 ${this.txSent} 包 · 采集块 ${this.captureChunks}`)
            .fontSize(12)
            .fontColor('#8B97A8')
        }
        if (this.txError.length > 0) {
          Text(this.txError).fontSize(12).fontColor('#FF6B6B')
        }
        Text('自动发现').fontSize(14).fontWeight(FontWeight.Medium)
        if (this.hosts.length === 0) {
          Text('正在搜索接收端…').fontSize(12).fontColor('#8B97A8')
        }
        ForEach(this.hosts, (host: DiscoveredReceiver) => {
          Row({ space: 8 }) {
            Text(`${host.name}  ${host.address}`).fontSize(14).layoutWeight(1)
            Button(this.selectedAddress === host.address ? '已选' : '选择')
              .onClick(() => {
                this.selectedAddress = host.address;
              })
          }
          .width('100%')
          .padding(10)
          .backgroundColor('#1A2028')
          .borderRadius(8)
        }, (host: DiscoveredReceiver) => host.instance)
        Text('手动输入').fontSize(14).fontWeight(FontWeight.Medium)
        TextInput({ text: this.manualHost, placeholder: '接收端 IP，如 192.168.1.20' })
          .onChange((value: string) => {
            this.manualHost = value;
            Prefs.setManualHost(value);
          })
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .layoutWeight(1)
  }

  @Builder
  SettingsView() {
    Scroll() {
      Column({ space: 14 }) {
        Text('设备名').fontSize(13).fontColor('#8B97A8')
        TextInput({ text: this.deviceName, placeholder: '显示在接收端混音台' })
          .onChange((value: string) => {
            this.deviceName = value;
            Prefs.setDeviceName(value);
          })
        Text('群组').fontSize(13).fontColor('#8B97A8')
        TextInput({ text: this.groupName, placeholder: '留空 = 默认群组' })
          .onChange((value: string) => {
            this.groupName = value.trim();
            Prefs.setGroupName(value.trim());
          })
        Text('群组口令').fontSize(13).fontColor('#8B97A8')
        TextInput({ text: this.groupPassword, placeholder: '群组未设口令时留空' })
          .type(InputType.Password)
          .onChange((value: string) => {
            this.groupPassword = value;
            Prefs.setGroupPassword(value);
          })
        Text('只有同群组的设备能互相发现和连接；口令不会在网络上传输。')
          .fontSize(11)
          .fontColor('#8B97A8')
        Text('抖动缓冲档位').fontSize(13).fontColor('#8B97A8')
        Row({ space: 8 }) {
          ForEach([15, 40, 85], (ms: number) => {
            Button(`${ms} ms`)
              .backgroundColor(this.jitterMs === ms ? '#3B82F6' : '#1A2028')
              .onClick(() => {
                this.jitterMs = ms;
                Prefs.setJitter(ms);
              })
          }, (ms: number) => `${ms}`)
        }
        Text('诊断信息').fontSize(13).fontColor('#8B97A8')
        Text(diagnostics()).fontSize(10).fontColor('#8B97A8')
      }
      .width('100%')
      .padding(16)
      .alignItems(HorizontalAlign.Start)
    }
    .layoutWeight(1)
  }
}
