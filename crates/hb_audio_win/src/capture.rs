//! Default-render-device loopback capture worker.
//!
//! One dedicated thread per stream. Event-driven WASAPI: the thread waits on
//! the client event, drains every pending packet and hands each one to the
//! user callback as HB_FORMAT audio. The only syscalls on the steady-state
//! path are the WASAPI event wait and GetBuffer/ReleaseBuffer (inherent to
//! event-driven WASAPI) plus a monotonic clock read on silence timeouts.
//!
//! Loopback quirk handled here: an event-driven loopback stream is not
//! signaled while the render device is silent. The wait timeout keeps the
//! capture timeline alive by synthesizing silence chunks with extrapolated
//! timestamps, so downstream stats/jitter see a continuous stream instead of
//! underrun gaps. The timeline anchor is established the moment the stream
//! has started (not at the first real packet, which never arrives during
//! silence), so silence synthesis runs from t0.
//!
//! Capture granularity: loopback packets arrive at the shared engine period,
//! which `InitializeSharedAudioStream` cannot set for a LOOPBACK client. Setup
//! opens a silent "dummy" render stream at the endpoint's minimum shared
//! period first ([`open_small_period_render_stream`]), pulling the engine
//! period (and thus the loopback callback cadence) down endpoint-wide;
//! best-effort, falls back to the default period when unsupported.
//!
//! On WASAPI failure (device removed / format changed / driver reset) the
//! worker rebuilds the stream with a backoff instead of dying silently; see
//! [`crate::worker`]. The RT discipline (no allocation/locks/logging) applies
//! to the steady-state path only; failure and rebuild paths may allocate.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};

use wasapi::{
    DeviceEnumerator, Direction, SampleType, StreamMode, TimingMode, WasapiError, WaveFormat,
};

use crate::convert::{InSample, StreamConverter};
use crate::worker::{ComMta, MAX_RESTART_BACKOFF, StreamExit, StreamHealth, sleep_unless_stopped};
use crate::{AudioError, frame_dur_ns};

/// Event wait timeout. Loopback silence handling paces against this; also the
/// upper bound on how long [`crate::CaptureHandle::drop`] can block.
const WAIT_TIMEOUT_MS: u32 = 30;
/// 每次唤醒最多补合成多少 ns 的静音（200 ms，即 20 个 10 ms 引擎周期）。
/// 正常节流下每 30 ms 醒来只欠一个周期；上界只在线程被长时间挂起（如系统
/// 休眠恢复）后生效，防止 RT 线程无界空转追时间线——追不上的部分留给后续
/// 唤醒，真实包侧另有 ts.max(next_ts) 的单调保护兜底。
const MAX_SILENCE_CATCHUP_NS: u64 = 200_000_000;
/// Max packets drained per event; one or two is normal, this is a paranoia
/// bound against a misbehaving engine spinning the thread.
const MAX_DRAIN_PACKETS: usize = 64;

/// User capture callback: HB_FORMAT samples + monotonic ns timestamp.
pub(crate) type PcmCallback = dyn FnMut(&[f32], u64) + Send;

pub(crate) struct CaptureJob {
    pub(crate) device: Option<String>,
    pub(crate) on_pcm: Box<PcmCallback>,
    pub(crate) stop: Arc<AtomicBool>,
    pub(crate) ready: Sender<Result<(), AudioError>>,
    /// 采集健康度：重启次数与最近一次错误，供上层 watchdog/界面读取。
    pub(crate) health: Arc<StreamHealth>,
}

pub(crate) fn run(job: CaptureJob) {
    let CaptureJob {
        device,
        mut on_pcm,
        stop,
        ready,
        health,
    } = job;

    // COM 恰好初始化一次（线程级）：下面的自愈循环反复 setup() 都只借用这次
    // 初始化；guard 在线程退出（含早退）时配对 CoUninitialize。
    let _com = match ComMta::new() {
        Ok(com) => com,
        Err(e) => {
            let _ = ready.send(Err(e));
            return;
        }
    };

    // 首次启动：失败要如实回报（界面据此提示"采集设备不可用"）。
    let mut first = true;
    // 设备失效后的重连退避：1s → 2s → 4s → 5s 封顶，避免空转。
    let mut backoff = Duration::from_secs(1);
    loop {
        if stop.load(Ordering::Relaxed) {
            return;
        }
        match setup(device.as_deref()) {
            Err(e) => {
                if first {
                    let _ = ready.send(Err(e));
                    return;
                }
                // 重启阶段失败：记下来，退避后重试。**不要退出线程**——
                // 退出就意味着"连接正常但永远没有声音"（2026-11-08 现场）。
                health.note_error(format!("采集重建失败：{e}"));
                if sleep_unless_stopped(&stop, backoff) {
                    return;
                }
                backoff = (backoff * 2).min(MAX_RESTART_BACKOFF);
                continue;
            }
            Ok(mut s) => {
                if s.audio.start_stream().is_err() {
                    let msg =
                        AudioError::Backend("loopback capture start_stream failed".to_owned());
                    if first {
                        let _ = ready.send(Err(msg));
                        return;
                    }
                    health.note_error(format!("采集重建失败：{msg}"));
                    if sleep_unless_stopped(&stop, backoff) {
                        return;
                    }
                    backoff = (backoff * 2).min(MAX_RESTART_BACKOFF);
                    continue;
                }
                if first {
                    let _ = ready.send(Ok(()));
                    first = false;
                } else {
                    health.note_restart();
                }
                backoff = Duration::from_secs(1);

                // 锚点在流成功 start 的当下立即建立，不等首个真实包：系统
                // 静音期 loopback 根本不产生包，等首包会让静音合成迟迟不
                // 启动，下游看门狗把"没声音可采"误判成流死亡。Instant 在
                // Windows 上与 WASAPI QPC 同基（同一计数器），anchor 的
                // (now_ns, Instant) 对即设备时间线在本进程时钟基上的映射。
                // 重建后时间线取当下真实时钟，必然 ≥ 旧时间线，不会倒退。
                let mut tl = CaptureTimeline::anchored();

                let exit = stream_loop(&mut s, &mut on_pcm, &stop, &mut tl);
                let _ = s.audio.stop_stream();
                match exit {
                    StreamExit::Stopped => return,
                    StreamExit::Failed(why) => {
                        health.note_error(format!("采集中断：{why}"));
                        if sleep_unless_stopped(&stop, backoff) {
                            return;
                        }
                    }
                }
            }
        }
    }
}

/// 采集时间线：下一个应发出的时间戳 + 锚点（建锚时的 `now_ns` 与 Instant）。
///
/// 锚点把 Instant 时钟读数换算回时间线基：`now_line = anchor_ns + at.elapsed()`。
/// 首包建锚的旧做法在系统静音期永远等不到包，静音合成不启动，下游看门狗
/// 误报断流；现在锚点在建流成功时即刻建立。
struct CaptureTimeline {
    anchor: Option<(u64, Instant)>,
    next_ts: u64,
}

impl CaptureTimeline {
    /// 流已成功 start 时建锚：时间线取当前进程单调时钟（hb_core 的全进程
    /// 时基，下游统计/抖动缓冲用的就是它）。
    fn anchored() -> Self {
        let t = hb_core::engine::now_ns();
        Self {
            anchor: Some((t, Instant::now())),
            next_ts: t,
        }
    }

    /// 时间线上"现在"的读数；无锚点时退化为 next_ts（即不再推进，防御性）。
    fn now_line(&self) -> u64 {
        match self.anchor {
            Some((anchor_ns, at)) => {
                anchor_ns.saturating_add(u64::try_from(at.elapsed().as_nanos()).unwrap_or(u64::MAX))
            }
            None => self.next_ts,
        }
    }
}

/// Everything preallocated at setup; the stream loop must not allocate again.
struct CaptureSetup {
    audio: wasapi::AudioClient,
    capture: wasapi::AudioCaptureClient,
    event: wasapi::Handle,
    /// 哑 render 流客户端（见 [`open_small_period_render_stream`]）：必须
    /// 持有到采集会话结束——drop 即停流，引擎 period 回到默认值。仅持有、
    /// 从不读取，这是刻意的（存活即目的）。
    #[allow(dead_code)]
    engine_period_stream: Option<wasapi::AudioClient>,
    /// Device block align (bytes per frame in the mix format).
    blockalign: usize,
    converter: StreamConverter,
    /// Raw packet bytes from the capture client (device mix format).
    byte_scratch: Vec<u8>,
    /// Converted HB_FORMAT audio handed to `on_pcm`.
    out_scratch: Vec<f32>,
    /// One engine period of stereo zeros at 48 kHz, filled once here.
    silence: Vec<f32>,
}

fn setup(device: Option<&str>) -> Result<CaptureSetup, AudioError> {
    // COM 初始化在 worker 线程入口的 ComMta guard 里完成（自愈循环多次
    // setup 不得重复初始化），这里只做 WASAPI 打开。
    let enumerator = DeviceEnumerator::new()
        .map_err(|e| AudioError::Backend(format!("device enumerator: {e}")))?;
    let dev = match device {
        None => enumerator
            .get_default_device(&Direction::Render)
            .map_err(|e| AudioError::NoDevice(format!("default render device: {e}")))?,
        Some(name) => enumerator
            .get_device_collection(&Direction::Render)
            .and_then(|c| c.get_device_with_name(name))
            .map_err(|e| AudioError::NoDevice(format!("render device {name:?}: {e}")))?,
    };
    let mut audio = dev
        .get_iaudioclient()
        .map_err(|e| AudioError::Backend(format!("activate audio client: {e}")))?;
    let mix: WaveFormat = audio
        .get_mixformat()
        .map_err(|e| AudioError::Backend(format!("get mix format: {e}")))?;
    let channels = usize::from(mix.get_nchannels());
    let rate = mix.get_samplespersec();
    let bits = mix.get_bitspersample();
    let in_sample = match (mix.get_subformat(), bits) {
        (Ok(SampleType::Float), 32) => InSample::F32,
        (Ok(SampleType::Int), 16) => InSample::S16,
        _ => {
            return Err(AudioError::UnsupportedFormat {
                channels: channels as u16,
                sample_rate: rate,
                bits,
            });
        }
    };
    // 哑 render 流必须在 loopback 客户端初始化**之前**打开：引擎 period 按
    // endpoint+mode 全局生效，先拉低再建 loopback，采集粒度从一开始就是小周期。
    let engine_period_stream = open_small_period_render_stream(&dev, &mix);
    let (default_period, _min_period) = audio
        .get_device_period()
        .map_err(|e| AudioError::Backend(format!("get device period: {e}")))?;
    // Loopback must run in the engine's mix format verbatim (no autoconvert on
    // loopback streams); conversion to HB_FORMAT happens in the converter.
    // Buffer = 2 engine periods of headroom against scheduling stalls.
    let mode = StreamMode::EventsShared {
        autoconvert: false,
        buffer_duration_hns: 2 * default_period,
    };
    if let Err(first) = audio.initialize_client(&mix, &Direction::Capture, &mode) {
        let fallback = StreamMode::EventsShared {
            autoconvert: false,
            buffer_duration_hns: 0,
        };
        audio
            .initialize_client(&mix, &Direction::Capture, &fallback)
            .map_err(|second| {
                AudioError::Backend(format!(
                    "loopback init: {first} / default-buffer retry: {second}"
                ))
            })?;
    }
    let event = audio
        .set_get_eventhandle()
        .map_err(|e| AudioError::Backend(format!("set event handle: {e}")))?;
    let buffer_frames = audio
        .get_buffer_size()
        .map_err(|e| AudioError::Backend(format!("get buffer size: {e}")))?
        as usize;
    let capture = audio
        .get_audiocaptureclient()
        .map_err(|e| AudioError::Backend(format!("get capture client: {e}")))?;
    let converter = StreamConverter::new(channels, rate, in_sample, buffer_frames)?;
    let blockalign = channels * in_sample.bytes_per_sample();
    let byte_scratch = vec![0u8; buffer_frames * blockalign];
    let out_scratch = vec![0f32; converter.out_frames_bound(buffer_frames) * 2];
    // Engine period expressed in 48 kHz frames: hns * 48_000 / 10_000_000.
    let period_frames = (default_period * 48 / 10_000).max(1) as usize;
    let silence = vec![0f32; period_frames * 2];
    Ok(CaptureSetup {
        audio,
        capture,
        event,
        engine_period_stream,
        blockalign,
        converter,
        byte_scratch,
        out_scratch,
        silence,
    })
}

/// 哑 render 流：把共享引擎 period 拉到 endpoint 支持的最小值（best-effort）。
///
/// 为什么需要（2026-11-09，调研裁定）：`IAudioClient3::InitializeSharedAudioStream`
/// 不接受 LOOPBACK 标志（`AUDCLNT_E_INVALID_STREAM_FLAG`），loopback 采集的
/// 回调粒度跟着 render 引擎 period 走（共享引擎按 endpoint 全局定 period）。
/// 在**同一 endpoint** 上先开一个最小 period 的普通 render 流，引擎 period
/// 即被拉低，loopback 粒度从默认 ~10ms 降到驱动支持的最小值（常见 2.67ms，
/// 采集侧端到端省 20-40ms）；静音期引擎也不再"静音"，loopback 事件持续触发，
/// 超时合成静音只剩兜底职责。副作用（接受）：同 endpoint 其他应用的流一并
/// 切到小 period——游戏低延迟库的标准做法。
///
/// 失败一律返回 None（驱动/OS 不支持小周期），采集退回默认 period 的旧行为。
/// 输出是纯静音，underrun 即预期，无需供数线程。
fn open_small_period_render_stream(
    dev: &wasapi::Device,
    mix: &WaveFormat,
) -> Option<wasapi::AudioClient> {
    let mut dummy = dev.get_iaudioclient().ok()?;
    let periods = dummy.get_shared_mode_engine_period(mix).ok()?;
    dummy
        .initialize_shared_audio_stream(mix, TimingMode::Events, periods.min)
        .ok()?;
    // 事件驱动 render 必须先挂事件句柄才能 Start；本流无人等它，句柄常置位无副作用。
    let _event = dummy.set_get_eventhandle().ok()?;
    // render 契约：Start 前缓冲里要有数据。预填一帧静音即可；之后无人供数
    // 只会 underrun 成静音，正是哑流的预期输出。
    let buffer_frames = dummy.get_buffer_size().ok()? as usize;
    if buffer_frames > 0 {
        let render = dummy.get_audiorenderclient().ok()?;
        let blockalign =
            usize::from(mix.get_nchannels()).saturating_mul(mix.get_bitspersample() as usize / 8);
        let zeros = vec![0u8; blockalign.max(1)];
        let _ = render.write_to_device(1, &zeros, None);
    }
    dummy.start_stream().ok()?;
    Some(dummy)
}

fn stream_loop<F: FnMut(&[f32], u64)>(
    s: &mut CaptureSetup,
    on_pcm: &mut F,
    stop: &AtomicBool,
    tl: &mut CaptureTimeline,
) -> StreamExit {
    loop {
        if stop.load(Ordering::Relaxed) {
            return StreamExit::Stopped;
        }
        match s.event.wait_for_event(WAIT_TIMEOUT_MS) {
            Ok(()) => {
                if let Some(why) = drain(s, on_pcm, stop, tl) {
                    return StreamExit::Failed(why);
                }
            }
            // Loopback is not signaled while the render device is silent:
            // keep the timeline alive with synthesized silence.
            Err(WasapiError::EventTimeout) => {
                emit_silence(s, on_pcm, tl);
            }
            // 事件句柄失效（设备失效/驱动重置）：必须重建，不能静默退出。
            Err(e) => return StreamExit::Failed(format!("event: {e}")),
        }
    }
}

/// Drain all pending packets. Returns `None` on success, or the failure reason
/// when the stream is gone (device removed / format changed / driver reset) —
/// the caller rebuilds the capture rather than dying silently.
fn drain<F: FnMut(&[f32], u64)>(
    s: &mut CaptureSetup,
    on_pcm: &mut F,
    stop: &AtomicBool,
    tl: &mut CaptureTimeline,
) -> Option<String> {
    for _ in 0..MAX_DRAIN_PACKETS {
        if stop.load(Ordering::Relaxed) {
            return None;
        }
        let size = match s.capture.get_next_packet_size() {
            Ok(Some(n)) => n,
            Ok(None) => return None, // exclusive mode packets: not our stream type
            Err(e) => return Some(format!("get_next_packet_size: {e}")),
        };
        if size == 0 {
            return None;
        }
        let (frames, info) = match s.capture.read_from_device(&mut s.byte_scratch) {
            Ok(x) => x,
            Err(e) => return Some(format!("read_from_device: {e}")),
        };
        if frames == 0 {
            continue;
        }
        let input_bytes = frames as usize * s.blockalign;
        debug_assert!(input_bytes <= s.byte_scratch.len());
        // WASAPI QPC timestamp of the first frame, 100 ns units -> ns. Zero
        // or AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR means "unavailable": fall
        // back to the extrapolated timeline (which shares the QPC base, so
        // the emitted stream stays monotonic).
        let ts = packet_ts(info.timestamp, info.flags.timestamp_error, tl.next_ts);
        // AUDCLNT_BUFFERFLAGS_SILENT: buffer content is undefined, treat as
        // zeros. Feed the converter zeros so its resampler state stays in sync.
        let data: &[u8] = if info.flags.silent {
            s.byte_scratch[..input_bytes].fill(0);
            &s.byte_scratch[..input_bytes]
        } else {
            &s.byte_scratch[..input_bytes]
        };
        let n_out = s.converter.convert(data, &mut s.out_scratch);
        if n_out > 0 {
            // Keep the emitted timeline monotonic even when silence
            // extrapolation ran slightly ahead of the real QPC stamp (and
            // when the stamp was unavailable and we fell back to next_ts).
            let ts_emit = ts.max(tl.next_ts);
            on_pcm(&s.out_scratch[..n_out * 2], ts_emit);
            tl.next_ts = ts_emit.saturating_add(frame_dur_ns(n_out));
        }
    }
    None
}

/// WASAPI 包时间戳（首帧，100 ns 单位）→ ns。原始值为 0 或带
/// AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR 位时视为不可用，回退到外推时间线
/// next_ts；外推值与 QPC 同基，回退不会让时间线倒退。
fn packet_ts(raw_hns: u64, timestamp_error: bool, next_ts: u64) -> u64 {
    if raw_hns != 0 && !timestamp_error {
        raw_hns.saturating_mul(100)
    } else {
        next_ts
    }
}

/// Synthesize silence until the emitted timeline catches up with "now"
/// (anchored at stream start), bounded per wake. 系统静音期 loopback 不产生
/// 数据，靠这里从 t0 起持续合成静音，PCM 不断流（下游看门狗不会误报）。
fn emit_silence<F: FnMut(&[f32], u64)>(
    s: &mut CaptureSetup,
    on_pcm: &mut F,
    tl: &mut CaptureTimeline,
) {
    let now = tl.now_line();
    let chunk_ns = frame_dur_ns(s.silence.len() / 2);
    let max_chunks = (MAX_SILENCE_CATCHUP_NS / chunk_ns).max(1) as usize;
    emit_catchup(&s.silence, on_pcm, tl, now, chunk_ns, max_chunks);
}

/// 纯逻辑：按 now − next_ts 的差量合成静音块（每块一个引擎周期），每次唤醒
/// 至多 max_chunks 块。时间由调用方注入，测试确定（不 sleep、不依赖真实
/// 时钟推进）。
fn emit_catchup<F: FnMut(&[f32], u64)>(
    silence: &[f32],
    on_pcm: &mut F,
    tl: &mut CaptureTimeline,
    now: u64,
    chunk_ns: u64,
    max_chunks: usize,
) {
    for _ in 0..silence_chunks_to_emit(tl.next_ts, now, chunk_ns, max_chunks) {
        on_pcm(silence, tl.next_ts);
        tl.next_ts = tl.next_ts.saturating_add(chunk_ns);
    }
}

/// 距 `now` 还欠多少整块静音（欠量 / 块长，向下取整），至多 `max_chunks`。
fn silence_chunks_to_emit(next_ts: u64, now: u64, chunk_ns: u64, max_chunks: usize) -> usize {
    if chunk_ns == 0 {
        return 0;
    }
    let due = now.saturating_sub(next_ts);
    // Result is capped by max_chunks (usize), so the final cast is lossless.
    (due / chunk_ns).min(max_chunks as u64) as usize
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn silence_chunks_to_emit_is_exact_full_chunks_only() {
        // 10 ms chunks: exactly the due amount, no partial chunk.
        assert_eq!(silence_chunks_to_emit(0, 50_000_000, 10_000_000, 20), 5);
        assert_eq!(silence_chunks_to_emit(0, 59_999_999, 10_000_000, 20), 5);
        assert_eq!(
            silence_chunks_to_emit(10_000_000, 60_000_000, 10_000_000, 20),
            5
        );
        // Already caught up: nothing to emit.
        assert_eq!(
            silence_chunks_to_emit(60_000_000, 50_000_000, 10_000_000, 20),
            0
        );
        assert_eq!(
            silence_chunks_to_emit(50_000_000, 50_000_000, 10_000_000, 20),
            0
        );
    }

    #[test]
    fn silence_chunks_to_emit_is_bounded_per_wake() {
        // A long stall (thread suspended for 10 s) is capped, not unbounded:
        // the remainder is left to later wakes.
        assert_eq!(
            silence_chunks_to_emit(0, 10_000_000_000, 10_000_000, 20),
            20
        );
        assert_eq!(silence_chunks_to_emit(0, 10_000_000_000, 10_000_000, 5), 5);
    }

    #[test]
    fn silence_chunks_to_emit_zero_chunk_ns_is_safe() {
        assert_eq!(silence_chunks_to_emit(0, 100_000_000, 0, 20), 0);
    }

    /// 系统静音期（没有任何真实包）：emit_catchup 按锚点外推的"现在"推进
    /// 时间线并合成静音。锚点里的 Instant 回拨 250 ms 注入，充当虚拟时钟
    /// （emit_catchup 本身不读钟，完全由 now 参数驱动）。线程被调度延迟
    /// 只会拉大欠量，块数仍被 200 ms 上界钉死在 20 块，断言保持确定。
    #[test]
    fn emit_catchup_advances_timeline_without_real_packets() {
        let t0 = 7_000_000_000u64; // arbitrary process-relative base
        let backdated = Instant::now() - Duration::from_millis(250);
        let mut tl = CaptureTimeline {
            anchor: Some((t0, backdated)),
            next_ts: t0,
        };
        let chunk_ns = 10_000_000u64; // one 10 ms engine period
        let silence = vec![0f32; 480 * 2]; // one engine period, stereo
        let max_chunks = (MAX_SILENCE_CATCHUP_NS / chunk_ns) as usize; // 20
        let now = tl.now_line();
        let mut emitted: Vec<(u64, usize)> = Vec::new();
        emit_catchup(
            &silence,
            &mut |s, ts| emitted.push((ts, s.len())),
            &mut tl,
            now,
            chunk_ns,
            max_chunks,
        );
        assert_eq!(emitted.len(), 20, "250 ms due, capped at 200 ms / wake");
        assert_eq!(
            emitted[0],
            (t0, 960),
            "first block starts exactly at the anchor"
        );
        for (i, (ts, len)) in emitted.iter().enumerate() {
            assert_eq!(
                *ts,
                t0 + i as u64 * chunk_ns,
                "ts advances one chunk per block"
            );
            assert_eq!(*len, 960);
        }
        assert_eq!(
            tl.next_ts,
            t0 + 20 * chunk_ns,
            "timeline caught up to the cap"
        );
    }

    /// 无锚点属防御性回退：now_line 退化为 next_ts，emit 不补块、不 panic。
    #[test]
    fn now_line_without_anchor_degenerates_to_next_ts() {
        let tl = CaptureTimeline {
            anchor: None,
            next_ts: 42,
        };
        assert_eq!(tl.now_line(), 42);
        let mut tl = tl;
        let mut emitted: Vec<(u64, usize)> = Vec::new();
        emit_catchup(
            &[0f32; 960],
            &mut |s, ts| emitted.push((ts, s.len())),
            &mut tl,
            42,
            10_000_000,
            20,
        );
        assert!(emitted.is_empty());
    }

    #[test]
    fn packet_ts_falls_back_on_zero_and_timestamp_error() {
        // Valid stamp: 100 ns units -> ns.
        assert_eq!(packet_ts(1234, false, 5), 123_400);
        // Zero stamp: fallback to the extrapolated timeline.
        assert_eq!(packet_ts(0, false, 5), 5);
        // AUDCLNT_BUFFERFLAGS_TIMESTAMP_ERROR: same fallback, even with a
        // nonzero stamp (a stamp flagged invalid must not be trusted).
        assert_eq!(packet_ts(1234, true, 5), 5);
    }
}
