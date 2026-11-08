//! Default-output shared-mode playback worker.
//!
//! One dedicated thread per stream. Prefers IAudioClient3 small shared
//! periods (lowest event-period the engine supports); falls back to a plain
//! event-driven shared stream at the engine's default period, with automatic
//! format conversion so non-48 kHz mix devices still accept our fixed
//! HB_FORMAT. Every period the thread pulls a full output buffer from the
//! user callback and writes it to the device.
//!
//! Steady-state syscalls are limited to the WASAPI event wait and
//! GetBuffer/ReleaseBuffer (inherent to event-driven WASAPI). All buffers are
//! preallocated at setup. The RT discipline (no allocation/locks/logging)
//! applies to the steady-state path only; failure and rebuild paths may
//! allocate.
//!
//! Self-heal (mirrors the capture worker): on WASAPI failure (device removed
//! / driver reset / endpoint invalidated) the worker re-resolves the device
//! name and re-opens the stream with a 1s→2s→4s→5s backoff, instead of dying
//! silently while the session still shows "connected". Only the WASAPI
//! stream objects are rebuilt; the user `pull` closure — which borrows the
//! mixer state owned by hb_bridge — is never dropped or recreated here.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::time::Duration;

use wasapi::{
    DeviceEnumerator, Direction, SampleType, StreamMode, TimingMode, WasapiError, WaveFormat,
};

use crate::AudioError;
use crate::convert::encode_f32_le;
use crate::worker::{ComMta, MAX_RESTART_BACKOFF, StreamExit, StreamHealth, sleep_unless_stopped};

/// Event wait timeout; also bounds how long [`crate::OutputHandle::drop`]
/// blocks in the worst case.
const WAIT_TIMEOUT_MS: u32 = 50;

/// User playback callback: fills an HB_FORMAT slice each engine period.
/// `FnMut` so hosts can drive `ReceiverEngine::mix_into(&mut self, …)` without
/// locking on the RT thread (docs/ffi.md thread-partition contract).
pub(crate) type PullCallback = dyn FnMut(&mut [f32]) + Send;

pub(crate) struct PlaybackJob {
    pub(crate) pull: Box<PullCallback>,
    pub(crate) stop: Arc<AtomicBool>,
    pub(crate) ready: Sender<Result<(), AudioError>>,
    /// Render endpoint friendly name; `None` = system default device.
    pub(crate) device: Option<String>,
    /// 播放健康度：重启次数与最近一次错误，供上层 watchdog/界面读取。
    pub(crate) health: Arc<StreamHealth>,
}

pub(crate) fn run(job: PlaybackJob) {
    let PlaybackJob {
        pull,
        stop,
        ready,
        device,
        health,
    } = job;
    // pull 归 hb_bridge 所有（从 park 槽借出，闭包内持着 ReceiverRt）：
    // 存活于整个自愈循环，重建只换 WASAPI 流对象，绝不在这里释放或重建。
    let mut pull = pull;

    // COM 恰好初始化一次（线程级）：自愈循环反复 setup() 都只借用这次
    // 初始化；guard 在线程退出（含早退）时配对 CoUninitialize。
    let _com = match ComMta::new() {
        Ok(com) => com,
        Err(e) => {
            let _ = ready.send(Err(e));
            return;
        }
    };

    // 首次启动：失败要如实回报（界面据此提示"播放设备不可用"）。之后设备
    // 失效走自愈：重建失败退避重试，**不要退出线程**——退出就意味着会话
    // 还在却永远无声（与采集侧 2026-11-08 现场同一根因）。
    let mut first = true;
    // 重连退避：1s → 2s → 4s → 5s 封顶，避免空转。
    let mut backoff = Duration::from_secs(1);
    loop {
        if stop.load(Ordering::Relaxed) {
            return;
        }
        match setup(&mut pull, device.as_deref()) {
            Err(e) => {
                if first {
                    let _ = ready.send(Err(e));
                    return;
                }
                health.note_error(format!("播放重建失败：{e}"));
                if sleep_unless_stopped(&stop, backoff) {
                    return;
                }
                backoff = (backoff * 2).min(MAX_RESTART_BACKOFF);
                continue;
            }
            Ok(mut s) => {
                if first {
                    let _ = ready.send(Ok(()));
                    first = false;
                } else {
                    health.note_restart();
                }
                backoff = Duration::from_secs(1);

                let exit = stream_loop(&mut s, &mut pull, &stop);
                let _ = s.audio.stop_stream();
                match exit {
                    StreamExit::Stopped => return,
                    StreamExit::Failed(why) => {
                        health.note_error(format!("播放中断：{why}"));
                        if sleep_unless_stopped(&stop, backoff) {
                            return;
                        }
                    }
                }
            }
        }
    }
}

/// Locate a render endpoint by friendly name. Active devices are preferred;
/// an unplugged/renamed device yields `NoDevice` so the caller surfaces a
/// clear error instead of silently playing on the default device.
fn find_render_device(
    enumerator: &DeviceEnumerator,
    name: &str,
) -> Result<wasapi::Device, AudioError> {
    let collection = enumerator
        .get_device_collection(&Direction::Render)
        .map_err(|e| AudioError::Backend(format!("render device collection: {e}")))?;
    let count = collection
        .get_nbr_devices()
        .map_err(|e| AudioError::Backend(format!("device count: {e}")))?;
    let mut first_match = None;
    for i in 0..count {
        let dev = collection
            .get_device_at_index(i)
            .map_err(|e| AudioError::Backend(format!("device {i}: {e}")))?;
        let friendly = dev.get_friendlyname().unwrap_or_default();
        if friendly == name {
            // Active/connected endpoints are the usable ones; keep looking in
            // case a disconnected duplicate shares the name.
            match dev.get_state() {
                Ok(wasapi::DeviceState::Active) => return Ok(dev),
                _ => first_match.get_or_insert(dev),
            };
        }
    }
    first_match.ok_or_else(|| AudioError::NoDevice(format!("no render device named {name:?}")))
}

struct PlaybackSetup {
    audio: wasapi::AudioClient,
    render: wasapi::AudioRenderClient,
    event: wasapi::Handle,
    buffer_frames: usize,
    /// HB_FORMAT frames the user `pull` fills each period.
    pull_scratch: Vec<f32>,
    /// The same audio as little-endian bytes for `write_to_device`.
    byte_scratch: Vec<u8>,
}

fn setup(
    pull: &mut dyn FnMut(&mut [f32]),
    device: Option<&str>,
) -> Result<PlaybackSetup, AudioError> {
    // COM 初始化在 worker 线程入口的 ComMta guard 里完成（自愈循环多次
    // setup 不得重复初始化），这里只做 WASAPI 打开。
    let enumerator = DeviceEnumerator::new()
        .map_err(|e| AudioError::Backend(format!("device enumerator: {e}")))?;
    let dev = match device {
        Some(name) => find_render_device(&enumerator, name)?,
        None => enumerator
            .get_default_device(&Direction::Render)
            .map_err(|e| AudioError::NoDevice(format!("default render device: {e}")))?,
    };
    let mut audio = dev
        .get_iaudioclient()
        .map_err(|e| AudioError::Backend(format!("activate audio client: {e}")))?;
    let desired: WaveFormat = WaveFormat::new(32, 32, &SampleType::Float, 48_000, 2, None);
    // Preferred path: IAudioClient3 shared stream at the engine's minimum
    // period (no autoconvert possible here; requires the mix rate to match).
    let mut small_period = false;
    if let Ok(periods) = audio.get_shared_mode_engine_period(&desired)
        && audio
            .initialize_shared_audio_stream(&desired, TimingMode::Events, periods.min)
            .is_ok()
    {
        small_period = true;
    }
    if !small_period {
        // Fallback: engine default period, autoconvert on for non-48 kHz mix
        // devices (Win10+ SRC; slight extra latency, always available).
        let (default_period, _min) = audio
            .get_device_period()
            .map_err(|e| AudioError::Backend(format!("get device period: {e}")))?;
        let mode = StreamMode::EventsShared {
            autoconvert: true,
            buffer_duration_hns: 2 * default_period,
        };
        audio
            .initialize_client(&desired, &Direction::Render, &mode)
            .map_err(|e| AudioError::Backend(format!("playback init: {e}")))?;
    }
    let event = audio
        .set_get_eventhandle()
        .map_err(|e| AudioError::Backend(format!("set event handle: {e}")))?;
    let buffer_frames = audio
        .get_buffer_size()
        .map_err(|e| AudioError::Backend(format!("get buffer size: {e}")))?
        as usize;
    let render = audio
        .get_audiorenderclient()
        .map_err(|e| AudioError::Backend(format!("get render client: {e}")))?;
    let mut pull_scratch = vec![0f32; buffer_frames * 2];
    let mut byte_scratch = vec![0u8; buffer_frames * 8];
    // WASAPI render contract: the buffer must hold data before Start. The
    // first pull may legitimately produce silence (no source connected yet).
    pull(&mut pull_scratch);
    encode_f32_le(&pull_scratch, &mut byte_scratch);
    render
        .write_to_device(buffer_frames, &byte_scratch, None)
        .map_err(|e| AudioError::Backend(format!("prefill render buffer: {e}")))?;
    audio
        .start_stream()
        .map_err(|e| AudioError::Backend(format!("playback start_stream: {e}")))?;
    Ok(PlaybackSetup {
        audio,
        render,
        event,
        buffer_frames,
        pull_scratch,
        byte_scratch,
    })
}

fn stream_loop<F: FnMut(&mut [f32])>(
    s: &mut PlaybackSetup,
    pull: &mut F,
    stop: &AtomicBool,
) -> StreamExit {
    loop {
        if stop.load(Ordering::Relaxed) {
            return StreamExit::Stopped;
        }
        match s.event.wait_for_event(WAIT_TIMEOUT_MS) {
            Ok(()) => {}
            Err(WasapiError::EventTimeout) => continue,
            // 事件句柄失效（设备失效/驱动重置）：带错误退出内层循环，
            // 由自愈循环重建，不能静默死亡。
            Err(e) => return StreamExit::Failed(format!("event: {e}")),
        }
        let frames = match s.audio.get_available_space_in_frames() {
            Ok(f) => f as usize,
            // 流已失效（设备被拔/格式切换/驱动重置）：带错误退出，重建。
            Err(e) => return StreamExit::Failed(format!("available space: {e}")),
        };
        if frames == 0 {
            continue;
        }
        let n = frames.min(s.buffer_frames);
        // 契约（docs/ffi.md mix_into）：调用方预清零，欠载即静音，绝无垃圾内存。
        let out = &mut s.pull_scratch[..n * 2];
        out.fill(0.0);
        pull(out);
        encode_f32_le(out, &mut s.byte_scratch[..n * 8]);
        if let Err(e) = s.render.write_to_device(n, &s.byte_scratch[..n * 8], None) {
            return StreamExit::Failed(format!("write_to_device: {e}"));
        }
    }
}
