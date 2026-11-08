//! OHAudio renderer backend (HarmonyOS NDK, `<ohaudio/*.h>`).
//!
//! Declared by hand: the OHOS audio NDK is a stable C ABI in the SDK sysroot,
//! and these ten functions are all this crate uses. Keeping them local avoids
//! bringinging bindgen/clang-sys into the OHOS build.
//!
//! The pull model matches the other backends: the renderer's write callback
//! receives a `audioDataSize`-byte buffer, we zero it and hand the
//! interleaved-f32 view to `pull`. The callback runs on the audio service's
//! real-time thread, so it never allocates or locks.
//!
//! Self-heal: on a renderer error the supervisor rebuilds only the builder +
//! renderer objects with a 1 s → 2 s → 4 s → 5 s backoff (stop-interruptible,
//! reset on a successful reopen — the same schedule as `hb_audio_win`). The
//! user `pull` closure lives in the shared [`StreamState`] and outlives every
//! renderer; it is never dropped or recreated here (it owns the mixer state
//! handed over by hb_bridge).

use std::ffi::c_void;
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Duration;

use hb_core::types::HB_FORMAT;

use super::{PlaybackJob, StreamHealth, sleep_unless_stopped};

/// Opaque renderer handle.
#[repr(C)]
pub(crate) struct OH_AudioRenderer {
    _private: [u8; 0],
}

/// Opaque stream builder handle.
#[repr(C)]
pub(crate) struct OH_AudioStreamBuilder {
    _private: [u8; 0],
}

/// `OH_AudioStream_Type`: `AUDIOSTREAM_TYPE_RENDERER = 1`.
const AUDIOSTREAM_TYPE_RENDERER: i32 = 1;
/// `OH_AudioStream_SampleFormat`: `AUDIOSTREAM_SAMPLE_F32LE = 4`.
const AUDIOSTREAM_SAMPLE_F32LE: i32 = 4;
/// `OH_AudioStream_LatencyMode`（`native_audiostream_base.h`）：
///
///     AUDIOSTREAM_LATENCY_MODE_NORMAL = 0
///     AUDIOSTREAM_LATENCY_MODE_FAST   = 1
///
/// 注意：这里没有 `_LOW` 这个枚举名（早期代码注释写错了）。
/// 传 0 = NORMAL，实测平板回调一次要 **4458 帧（92.9ms）**，
/// 而缓冲只有 40–60ms——每次回调都必然抽空，
/// 表现为 underruns 与 overruns 同时持续增长。改用 FAST 收窄回调粒度。
const AUDIOSTREAM_LATENCY_MODE_FAST: i32 = 1;
/// `OH_AudioStream_Result`: `AUDIOSTREAM_SUCCESS = 0`.
const AUDIOSTREAM_SUCCESS: i32 = 0;
/// `OH_AudioData_Callback_Result`: `AUDIO_DATA_CALLBACK_RESULT_VALID = 0`.
const AUDIO_DATA_CALLBACK_RESULT_VALID: i32 = 0;
/// `OH_AudioStream_Usage`: `AUDIOSTREAM_USAGE_MUSIC = 1` (media playback).
const AUDIOSTREAM_USAGE_MUSIC: i32 = 1;

/// Restart backoff schedule for the self-heal loop (mirrors `hb_audio_win`'s
/// `worker.rs`): 1 s → 2 s → 4 s → 5 s cap, reset on a successful reopen.
const RESTART_BACKOFF_START: Duration = Duration::from_secs(1);
const RESTART_BACKOFF_MAX: Duration = Duration::from_secs(5);

/// Renderer write callback (`OH_AudioRenderer_OnWriteDataCallback`, API 12+).
///
/// Returns `AUDIO_DATA_CALLBACK_RESULT_VALID` after filling the whole buffer.
type WriteDataCallback = unsafe extern "C" fn(
    renderer: *mut OH_AudioRenderer,
    user_data: *mut c_void,
    audio_data: *mut c_void,
    audio_data_size: i32,
) -> i32;

/// Error callback (`OH_AudioRenderer_OnErrorCallback`, API 20+).
type ErrorCallback =
    unsafe extern "C" fn(renderer: *mut OH_AudioRenderer, user_data: *mut c_void, error: i32);

#[link(name = "ohaudio")]
unsafe extern "C" {
    fn OH_AudioStreamBuilder_Create(
        builder: *mut *mut OH_AudioStreamBuilder,
        stream_type: i32,
    ) -> i32;
    fn OH_AudioStreamBuilder_Destroy(builder: *mut OH_AudioStreamBuilder) -> i32;
    fn OH_AudioStreamBuilder_SetSamplingRate(builder: *mut OH_AudioStreamBuilder, rate: i32)
    -> i32;
    fn OH_AudioStreamBuilder_SetChannelCount(
        builder: *mut OH_AudioStreamBuilder,
        channel_count: i32,
    ) -> i32;
    fn OH_AudioStreamBuilder_SetSampleFormat(
        builder: *mut OH_AudioStreamBuilder,
        format: i32,
    ) -> i32;
    fn OH_AudioStreamBuilder_SetLatencyMode(builder: *mut OH_AudioStreamBuilder, mode: i32) -> i32;
    fn OH_AudioStreamBuilder_SetRendererInfo(
        builder: *mut OH_AudioStreamBuilder,
        usage: i32,
    ) -> i32;
    fn OH_AudioStreamBuilder_SetRendererWriteDataCallback(
        builder: *mut OH_AudioStreamBuilder,
        callback: Option<WriteDataCallback>,
        user_data: *mut c_void,
    ) -> i32;
    fn OH_AudioStreamBuilder_SetRendererErrorCallback(
        builder: *mut OH_AudioStreamBuilder,
        callback: Option<ErrorCallback>,
        user_data: *mut c_void,
    ) -> i32;
    fn OH_AudioStreamBuilder_GenerateRenderer(
        builder: *mut OH_AudioStreamBuilder,
        renderer: *mut *mut OH_AudioRenderer,
    ) -> i32;
    fn OH_AudioRenderer_Start(renderer: *mut OH_AudioRenderer) -> i32;
    fn OH_AudioRenderer_Stop(renderer: *mut OH_AudioRenderer) -> i32;
    fn OH_AudioRenderer_Release(renderer: *mut OH_AudioRenderer) -> i32;
}

/// Per-stream state reachable from the RT callback.
struct StreamState {
    pull: Box<super::PullCallback>,
    /// Set by the error callback; the supervisor polls it and rebuilds.
    failed: std::sync::atomic::AtomicBool,
    /// Stream health shared with [`crate::OutputHandle`]; written from the
    /// error callback and the supervisor, read by the watchdog layer.
    health: Arc<StreamHealth>,
}

/// RT callback: zero the buffer, let the host mix into it, report full.
unsafe extern "C" fn on_write_data(
    _renderer: *mut OH_AudioRenderer,
    user_data: *mut c_void,
    audio_data: *mut c_void,
    audio_data_size: i32,
) -> i32 {
    // Contract (docs/ffi.md): the backend pre-zeroes the buffer, then the
    // host fills it; `mix_into` must never clear unwritten regions.
    let samples = audio_data_size as usize / std::mem::size_of::<f32>();
    let buf = unsafe { std::slice::from_raw_parts_mut(audio_data as *mut f32, samples) };
    buf.fill(0.0);
    if !user_data.is_null() {
        let state = unsafe { &mut *(user_data as *mut StreamState) };
        (state.pull)(buf);
    }
    AUDIO_DATA_CALLBACK_RESULT_VALID
}

unsafe extern "C" fn on_error(
    _renderer: *mut OH_AudioRenderer,
    user_data: *mut c_void,
    error: i32,
) {
    if !user_data.is_null() {
        let state = unsafe { &*(user_data as *const StreamState) };
        state.failed.store(true, Ordering::Release);
        state.health.note_error(format!("renderer error {error}"));
        // Error callback thread is not the RT thread; one line is allowed and
        // is the only way a field report can name the OHAudio failure code.
        eprintln!("hb_audio_ohos: renderer error {error}");
    }
}

fn check(what: &str, result: i32) -> Result<(), String> {
    if result == AUDIOSTREAM_SUCCESS {
        Ok(())
    } else {
        Err(format!("{what} failed with {result}"))
    }
}

/// Build one renderer against `state_ptr` and start it. On any failure the
/// partial objects are torn down here — a created renderer is **released
/// before** the builder is destroyed and before the caller can drop the
/// state it points at, so no registered callback can outlive them — and only
/// the error text is returned.
fn build_and_start_renderer(
    state_ptr: *mut c_void,
) -> Result<(*mut OH_AudioStreamBuilder, *mut OH_AudioRenderer), String> {
    let mut builder: *mut OH_AudioStreamBuilder = std::ptr::null_mut();
    let mut renderer: *mut OH_AudioRenderer = std::ptr::null_mut();
    let setup = (|| -> Result<(), String> {
        let r = unsafe { OH_AudioStreamBuilder_Create(&mut builder, AUDIOSTREAM_TYPE_RENDERER) };
        check("create builder", r)?;
        let r =
            unsafe { OH_AudioStreamBuilder_SetSamplingRate(builder, HB_FORMAT.sample_rate as i32) };
        check("set sample rate", r)?;
        let r =
            unsafe { OH_AudioStreamBuilder_SetChannelCount(builder, HB_FORMAT.channels as i32) };
        check("set channel count", r)?;
        let r = unsafe { OH_AudioStreamBuilder_SetSampleFormat(builder, AUDIOSTREAM_SAMPLE_F32LE) };
        check("set sample format", r)?;
        let r =
            unsafe { OH_AudioStreamBuilder_SetLatencyMode(builder, AUDIOSTREAM_LATENCY_MODE_FAST) };
        check("set latency mode", r)?;
        // Media usage: keeps the stream alive under the media policy and on
        // the media volume curve (vs. ringtone/voice-call routing).
        let r = unsafe { OH_AudioStreamBuilder_SetRendererInfo(builder, AUDIOSTREAM_USAGE_MUSIC) };
        check("set renderer usage", r)?;
        let r = unsafe {
            OH_AudioStreamBuilder_SetRendererWriteDataCallback(
                builder,
                Some(on_write_data),
                state_ptr,
            )
        };
        check("set write callback", r)?;
        let r = unsafe {
            OH_AudioStreamBuilder_SetRendererErrorCallback(builder, Some(on_error), state_ptr)
        };
        check("set error callback", r)?;
        let r = unsafe { OH_AudioStreamBuilder_GenerateRenderer(builder, &mut renderer) };
        check("generate renderer", r)?;
        let r = unsafe { OH_AudioRenderer_Start(renderer) };
        check("start renderer", r)?;
        Ok(())
    })();
    match setup {
        Ok(()) => Ok((builder, renderer)),
        Err(e) => {
            // `GenerateRenderer` may have succeeded even though `Start` (or a
            // later step) failed: a created renderer owns registered
            // callbacks and must be released before the state it points at
            // goes away, exactly like the teardown of a running stream.
            unsafe {
                if !renderer.is_null() {
                    let _ = OH_AudioRenderer_Release(renderer);
                }
                if !builder.is_null() {
                    let _ = OH_AudioStreamBuilder_Destroy(builder);
                }
            }
            Err(e)
        }
    }
}

/// Supervisor: build → renderer → start, then park until stop or renderer
/// death; on death rebuild (self-heal). Runs on its own thread (never RT),
/// so error paths may allocate and log.
///
/// The pull closure lives in `state` for the whole function: a rebuild only
/// recreates builder + renderer, never the closure (it owns the mixer state
/// handed over by hb_bridge, docs/ffi.md thread partition).
pub(crate) fn run(job: PlaybackJob) {
    let PlaybackJob {
        pull,
        stop,
        ready_tx,
        health,
    } = job;
    let mut state: Box<StreamState> = Box::new(StreamState {
        pull,
        failed: std::sync::atomic::AtomicBool::new(false),
        health: Arc::clone(&health),
    });
    // The callbacks receive this raw pointer. `Box` heap storage is stable
    // for the Box's lifetime, and every renderer built below is released
    // before `state` drops (both here and inside `build_and_start_renderer`).
    let state_ptr = (&mut *state) as *mut StreamState as *mut c_void;

    // 首次启动：失败要如实回报（界面据此提示"播放设备不可用"）。之后设备
    // 失效走自愈：重建失败退避重试，**不要退出线程**——退出就意味着会话
    // 还在却永远无声（与 hb_audio_win 采集侧 2026-11-08 现场同一根因）。
    let mut first = true;
    let mut backoff = RESTART_BACKOFF_START;
    loop {
        if stop.load(Ordering::Acquire) {
            return; // nothing references `state` here: any renderer was already released
        }
        match build_and_start_renderer(state_ptr) {
            Err(e) => {
                if first {
                    drop(state);
                    let _ = ready_tx.send(Err(e));
                    return;
                }
                health.note_error(format!("renderer rebuild failed: {e}"));
                if sleep_unless_stopped(&stop, backoff) {
                    return;
                }
                backoff = (backoff * 2).min(RESTART_BACKOFF_MAX);
            }
            Ok((builder, renderer)) => {
                if first {
                    if ready_tx.send(Ok(std::thread::current())).is_err() {
                        // Nobody holds the handle (caller vanished during
                        // setup): tear down instead of parking forever with
                        // a live stream.
                        unsafe {
                            let _ = OH_AudioRenderer_Stop(renderer);
                            let _ = OH_AudioRenderer_Release(renderer);
                            let _ = OH_AudioStreamBuilder_Destroy(builder);
                        }
                        return;
                    }
                    first = false;
                } else {
                    health.note_restart();
                }
                backoff = RESTART_BACKOFF_START;

                // Park loop: `OutputHandle::drop` sets `stop` then unparks;
                // the error callback sets `failed`.
                while !stop.load(Ordering::Acquire) && !state.failed.load(Ordering::Acquire) {
                    std::thread::park_timeout(Duration::from_millis(100));
                }
                let died = state.failed.load(Ordering::Acquire);
                // Teardown happens before any rebuild. After `Release`
                // returns no callback can be in flight (the same guarantee
                // the plain-drop path has always relied on), so clearing
                // `failed` below cannot race a stale callback.
                let released;
                unsafe {
                    let _ = OH_AudioRenderer_Stop(renderer);
                    released = OH_AudioRenderer_Release(renderer);
                    let _ = OH_AudioStreamBuilder_Destroy(builder);
                }
                if !died {
                    return; // user stop
                }
                if released != AUDIOSTREAM_SUCCESS {
                    health.note_error(format!("renderer release failed with {released}"));
                }
                state.failed.store(false, Ordering::Release);
                // 流死亡退避后再重建：退避可被 stop 打断；成功后复位窗口。
                if sleep_unless_stopped(&stop, backoff) {
                    return;
                }
            }
        }
    }
}
