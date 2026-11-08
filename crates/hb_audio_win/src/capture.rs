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
//! underrun gaps.

use std::sync::Arc;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::mpsc::Sender;
use std::time::{Duration, Instant};

use wasapi::{DeviceEnumerator, Direction, SampleType, StreamMode, WasapiError, WaveFormat};

use crate::convert::{InSample, StreamConverter};
use crate::{AudioError, frame_dur_ns};

/// Event wait timeout. Loopback silence handling paces against this; also the
/// upper bound on how long [`crate::CaptureHandle::drop`] can block.
const WAIT_TIMEOUT_MS: u32 = 30;
/// Max synthesized silence chunks (each one engine period) per timeout wakeup.
const MAX_SILENCE_CHUNKS_PER_WAKE: usize = 5;
/// Max packets drained per event; one or two is normal, this is a paranoia
/// bound against a misbehaving engine spinning the thread.
const MAX_DRAIN_PACKETS: usize = 64;

/// 采集线程重启退避上限。
const MAX_RESTART_BACKOFF: Duration = Duration::from_secs(5);

/// 采集健康度：由采集线程写、上层（watchdog / 界面）读。
///
/// 存在的原因：采集线程此前遇到 WASAPI 错误（设备失效、默认设备切换、采样率
/// 被别的程序改、驱动重置）会**静默退出**，会话却仍显示"已连接"、发包为 0，
/// 用户看到的是"连上了但没声音"，日志里也查不到任何痕迹
/// （2026-11-08 现场：sent 冻结在 25560，lvl 冻结在 -63，rtt 仍在跳）。
#[derive(Debug, Default)]
pub struct CaptureHealth {
    restarts: AtomicU32,
    last_error: Mutex<Option<String>>,
}

impl CaptureHealth {
    fn note_restart(&self) {
        self.restarts.fetch_add(1, Ordering::Relaxed);
    }

    fn note_error(&self, msg: String) {
        if let Ok(mut slot) = self.last_error.lock() {
            *slot = Some(msg);
        }
    }

    /// 采集线程因底层流失效而重建的次数。
    pub fn restarts(&self) -> u32 {
        self.restarts.load(Ordering::Relaxed)
    }

    /// 最近一次采集错误（成功重建后仍保留，便于事后取证）。
    pub fn last_error(&self) -> Option<String> {
        self.last_error.lock().ok().and_then(|g| g.clone())
    }
}

/// User capture callback: HB_FORMAT samples + monotonic ns timestamp.
pub(crate) type PcmCallback = dyn FnMut(&[f32], u64) + Send;

pub(crate) struct CaptureJob {
    pub(crate) device: Option<String>,
    pub(crate) on_pcm: Box<PcmCallback>,
    pub(crate) stop: Arc<AtomicBool>,
    pub(crate) ready: Sender<Result<(), AudioError>>,
    /// 采集健康度：重启次数与最近一次错误，供上层 watchdog/界面读取。
    pub(crate) health: Arc<CaptureHealth>,
}

pub(crate) fn run(job: CaptureJob) {
    let CaptureJob {
        device,
        mut on_pcm,
        stop,
        ready,
        health,
    } = job;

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

                let exit = stream_loop(&mut s, &mut on_pcm, &stop);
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

/// 可被 `stop` 打断的睡眠；返回 true 表示收到停止信号。
fn sleep_unless_stopped(stop: &AtomicBool, d: Duration) -> bool {
    let step = Duration::from_millis(50);
    let mut left = d;
    while !left.is_zero() {
        if stop.load(Ordering::Relaxed) {
            return true;
        }
        let s = left.min(step);
        std::thread::sleep(s);
        left = left.saturating_sub(s);
    }
    stop.load(Ordering::Relaxed)
}

/// 采集循环退出原因：主动停止（无需重启）还是底层流失效（需要重建）。
pub(crate) enum StreamExit {
    Stopped,
    Failed(String),
}

/// Everything preallocated at setup; the stream loop must not allocate again.
struct CaptureSetup {
    audio: wasapi::AudioClient,
    capture: wasapi::AudioCaptureClient,
    event: wasapi::Handle,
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
    let hr = wasapi::initialize_mta();
    if hr.is_err() {
        return Err(AudioError::Backend(format!(
            "CoInitializeEx(MTA) failed: {hr}"
        )));
    }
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
        blockalign,
        converter,
        byte_scratch,
        out_scratch,
        silence,
    })
}

fn stream_loop<F: FnMut(&[f32], u64)>(
    s: &mut CaptureSetup,
    on_pcm: &mut F,
    stop: &AtomicBool,
) -> StreamExit {
    // Monotonic capture timeline in ns: anchored to the WASAPI QPC timestamp
    // of the first real packet, then advanced per emitted frame.
    let mut next_ts: u64 = 0;
    let mut anchor: Option<(u64, Instant)> = None;
    loop {
        if stop.load(Ordering::Relaxed) {
            return StreamExit::Stopped;
        }
        match s.event.wait_for_event(WAIT_TIMEOUT_MS) {
            Ok(()) => {
                if let Some(why) = drain(s, on_pcm, stop, &mut next_ts, &mut anchor) {
                    return StreamExit::Failed(why);
                }
            }
            // Loopback is not signaled while the render device is silent:
            // keep the timeline alive with synthesized silence.
            Err(WasapiError::EventTimeout) => {
                emit_silence(s, on_pcm, &mut next_ts, &mut anchor);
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
    next_ts: &mut u64,
    anchor: &mut Option<(u64, Instant)>,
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
        // means unavailable; fall back to the extrapolated timeline.
        let ts = if info.timestamp != 0 {
            info.timestamp.saturating_mul(100)
        } else {
            *next_ts
        };
        if anchor.is_none() {
            *anchor = Some((ts, Instant::now()));
        }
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
            // extrapolation ran slightly ahead of the real QPC stamp.
            let ts_emit = ts.max(*next_ts);
            on_pcm(&s.out_scratch[..n_out * 2], ts_emit);
            *next_ts = ts_emit.saturating_add(frame_dur_ns(n_out));
        }
    }
    None
}

/// Synthesize silence until the emitted timeline catches up with "now"
/// (anchored to the first real packet's QPC stamp), bounded per wakeup.
fn emit_silence<F: FnMut(&[f32], u64)>(
    s: &mut CaptureSetup,
    on_pcm: &mut F,
    next_ts: &mut u64,
    anchor: &mut Option<(u64, Instant)>,
) {
    let Some((qpc_ns, at)) = *anchor else { return };
    let now = qpc_ns.saturating_add(u64::try_from(at.elapsed().as_nanos()).unwrap_or(u64::MAX));
    let chunk_ns = frame_dur_ns(s.silence.len() / 2);
    for _ in 0..MAX_SILENCE_CHUNKS_PER_WAKE {
        if next_ts.saturating_add(chunk_ns) > now {
            break;
        }
        on_pcm(&s.silence, *next_ts);
        *next_ts = next_ts.saturating_add(chunk_ns);
    }
}
