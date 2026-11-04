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

use std::ffi::c_void;
use std::sync::atomic::Ordering;
use std::time::Duration;

use hb_core::types::HB_FORMAT;

use super::PlaybackJob;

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
    /// Set by the error callback; the supervisor polls it.
    failed: std::sync::atomic::AtomicBool,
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

/// Supervisor: build → renderer → start, then park until stop. Runs on its own
/// thread (never RT), so error paths may allocate and log.
pub(crate) fn run(job: PlaybackJob) {
    let mut builder: *mut OH_AudioStreamBuilder = std::ptr::null_mut();
    let mut renderer: *mut OH_AudioRenderer = std::ptr::null_mut();
    let mut state: Box<StreamState> = Box::new(StreamState {
        pull: job.pull,
        failed: std::sync::atomic::AtomicBool::new(false),
    });
    let state_ptr = (&mut *state) as *mut StreamState as *mut c_void;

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

    if let Err(e) = setup {
        if !builder.is_null() {
            unsafe { OH_AudioStreamBuilder_Destroy(builder) };
        }
        // The Box must outlive any callback; the renderer was never started
        // on the failure paths that reach here, so dropping is safe.
        drop(state);
        let _ = job.ready_tx.send(Err(e));
        return;
    }

    // Success: publish the supervisor's Thread so `drop` can unpark us.
    let _ = job.ready_tx.send(Ok(std::thread::current()));

    // Park loop: `OutputHandle::drop` sets `stop` then unparks.
    while !job.stop.load(Ordering::Acquire) {
        if state.failed.load(Ordering::Acquire) {
            break;
        }
        std::thread::park_timeout(Duration::from_millis(100));
    }

    unsafe {
        let _ = OH_AudioRenderer_Stop(renderer);
        let _ = OH_AudioRenderer_Release(renderer);
        let _ = OH_AudioStreamBuilder_Destroy(builder);
    }
    // The renderer is released, so no callback can be in flight: safe to drop
    // the pull closure (which owns ReceiverRt).
    drop(state);
}
